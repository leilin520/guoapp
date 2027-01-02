package core

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/url"
	"sync"
	"sync/atomic"
	"time"
)

const dnsAlternateSubnet = "8.8.8.0/24"

type dnsCacheEntry struct {
	addresses []string
	expires   time.Time
}

type dnsResolver struct {
	client       *http.Client
	mu           sync.Mutex
	cache        map[string]dnsCacheEntry
	inFlight     map[string]chan struct{}
	endpoints    []string
	preferredIdx atomic.Int32
	// generation 切网时递增：旧 generation 的在途查询
	// 被取消、结果不入缓存，调用方自动按新网络重查。
	generation atomic.Uint64
	genMu      sync.Mutex
	genCtx     context.Context
	genCancel  context.CancelFunc
}

func newDNSResolver(transport *http.Transport) *dnsResolver {
	lookupTransport := transport.Clone()
	lookupTransport.TLSClientConfig = nil
	lookupTransport.ResponseHeaderTimeout = 4 * time.Second
	genCtx, genCancel := context.WithCancel(context.Background())
	return &dnsResolver{
		client: &http.Client{Transport: lookupTransport, Timeout: 4 * time.Second},
		cache:  map[string]dnsCacheEntry{}, inFlight: map[string]chan struct{}{},
		genCtx: genCtx, genCancel: genCancel,
		endpoints: []string{
			"https://dns.alidns.com/resolve",
			"https://223.5.5.5/resolve",
			"https://dns.google/resolve",
			"https://8.8.8.8/resolve",
		},
	}
}

// reset 切网时调用：递增 generation 并取消在途 DoH
// 查询，清空缓存与在途登记。旧查询的等待者靠各自
// 持有的 channel 被唤醒后按新 generation 重查。
func (resolver *dnsResolver) reset() {
	if resolver == nil {
		return
	}
	resolver.generation.Add(1)
	resolver.genMu.Lock()
	if resolver.genCancel != nil {
		resolver.genCancel()
	}
	resolver.genCtx, resolver.genCancel = context.WithCancel(context.Background())
	resolver.genMu.Unlock()
	if resolver.client != nil {
		resolver.client.CloseIdleConnections()
	}
	resolver.mu.Lock()
	resolver.cache = map[string]dnsCacheEntry{}
	resolver.inFlight = map[string]chan struct{}{}
	resolver.mu.Unlock()
}

// generationContext 把查询上下文绑到当前 generation：
// reset 取消 generation 上下文时在途查询随之取消。
func (resolver *dnsResolver) generationContext(ctx context.Context) (context.Context, context.CancelFunc) {
	resolver.genMu.Lock()
	genCtx := resolver.genCtx
	resolver.genMu.Unlock()
	if genCtx == nil {
		return context.WithCancel(ctx)
	}
	derived, cancel := context.WithCancel(ctx)
	stop := context.AfterFunc(genCtx, cancel)
	return derived, func() {
		stop()
		cancel()
	}
}

func (resolver *dnsResolver) lookupEntry(ctx context.Context, host, subnet string) (dnsCacheEntry, error) {
	cacheKey := host + "|" + subnet
	for {
		generation := resolver.generation.Load()
		resolver.mu.Lock()
		if entry, found := resolver.cache[cacheKey]; found && time.Now().Before(entry.expires) {
			resolver.mu.Unlock()
			return entry, nil
		}
		if pending := resolver.inFlight[cacheKey]; pending != nil {
			resolver.mu.Unlock()
			select {
			case <-pending:
				continue
			case <-ctx.Done():
				return dnsCacheEntry{}, ctx.Err()
			}
		}
		own := make(chan struct{})
		resolver.inFlight[cacheKey] = own
		resolver.mu.Unlock()

		queryCtx, cancel := resolver.generationContext(ctx)
		entry, err := resolver.query(queryCtx, host, subnet)
		cancel()

		resolver.mu.Lock()
		if resolver.inFlight[cacheKey] == own {
			delete(resolver.inFlight, cacheKey)
		}
		close(own)
		if err == nil && resolver.generation.Load() == generation {
			resolver.cache[cacheKey] = entry
		}
		resolver.mu.Unlock()
		if resolver.generation.Load() != generation && ctx.Err() == nil {
			continue // 切网作废了这次查询，按新网络重查
		}
		return entry, err
	}
}

func (resolver *dnsResolver) queryEndpoint(ctx context.Context, endpoint, host, subnet string, recordType int) (dnsCacheEntry, error) {
	lookupURL, err := url.Parse(endpoint)
	if err != nil {
		return dnsCacheEntry{}, err
	}
	query := lookupURL.Query()
	query.Set("name", host)
	if recordType == 28 {
		query.Set("type", "AAAA")
	} else {
		query.Set("type", "A")
	}
	if subnet != "" {
		query.Set("edns_client_subnet", subnet)
	}
	lookupURL.RawQuery = query.Encode()
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, lookupURL.String(), nil)
	if err != nil {
		return dnsCacheEntry{}, err
	}
	request.Header.Set("Accept", "application/dns-json")
	response, err := resolver.client.Do(request)
	if err != nil {
		return dnsCacheEntry{}, PublicError(err)
	}
	var payload struct {
		Status int `json:"Status"`
		Answer []struct {
			Type int    `json:"type"`
			TTL  int    `json:"TTL"`
			Data string `json:"data"`
		} `json:"Answer"`
	}
	err = json.NewDecoder(io.LimitReader(response.Body, 65536)).Decode(&payload)
	response.Body.Close()
	if response.StatusCode != http.StatusOK || err != nil || payload.Status != 0 {
		return dnsCacheEntry{}, errors.New("DoH 服务没有返回有效 DNS 记录")
	}
	entry := dnsCacheEntry{}
	ttl := 300
	var addressErr error
	for _, answer := range payload.Answer {
		if answer.Type != recordType {
			continue
		}
		address := net.ParseIP(answer.Data)
		if recordType == 28 {
			if address == nil || address.To4() != nil {
				addressErr = errors.New("DoH 返回无效 IPv6 地址")
				break
			}
		} else if address == nil || address.To4() == nil {
			addressErr = errors.New("DoH 返回无效 IPv4 地址")
			break
		}
		entry.addresses = append(entry.addresses, address.String())
		if answer.TTL < ttl {
			ttl = answer.TTL
		}
	}
	if addressErr == nil {
		addressErr = validateCDNAddresses(entry.addresses)
	}
	if addressErr != nil {
		if recordType == 28 {
			return dnsCacheEntry{}, fmt.Errorf("DoH 未返回可用公网 IPv6 地址：%w", addressErr)
		}
		return dnsCacheEntry{}, fmt.Errorf("DoH 未返回可用公网 IPv4 地址：%w", addressErr)
	}
	if ttl < 1 {
		ttl = 1
	}
	entry.expires = time.Now().Add(time.Duration(ttl) * time.Second)
	return entry, nil
}

// dnsFamilyGrace 是 A/AAAA 一族先成功后等另一族的
// 宽限：等到就交错合并，等不到先用已成功的一族，
// 避免 IPv6 不通的网络把每次查询拖到超时。
var dnsFamilyGrace = 200 * time.Millisecond

// query 同时查 A 与 AAAA 并交错合并地址。任一族失败
// 不影响另一族；两族都失败返回 A 的错误（保持既有
// 错误文案）。
func (resolver *dnsResolver) query(ctx context.Context, host, subnet string) (dnsCacheEntry, error) {
	type familyResult struct {
		entry dnsCacheEntry
		err   error
		v6    bool
	}
	results := make(chan familyResult, 2)
	go func() {
		entry, err := resolver.queryFamily(ctx, host, subnet, 1)
		results <- familyResult{entry, err, false}
	}()
	go func() {
		entry, err := resolver.queryFamily(ctx, host, subnet, 28)
		results <- familyResult{entry, err, true}
	}()
	var v4, v6 familyResult
	var haveV4, haveV6 bool
	collect := func(result familyResult) {
		if result.v6 {
			v6, haveV6 = result, true
		} else {
			v4, haveV4 = result, true
		}
	}
	select {
	case first := <-results:
		collect(first)
	case <-ctx.Done():
		return dnsCacheEntry{}, ctx.Err()
	}
	if (haveV4 && v4.err == nil) || (haveV6 && v6.err == nil) {
		timer := time.NewTimer(dnsFamilyGrace)
		select {
		case second := <-results:
			collect(second)
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			return dnsCacheEntry{}, ctx.Err()
		}
		timer.Stop()
	} else {
		select {
		case second := <-results:
			collect(second)
		case <-ctx.Done():
			return dnsCacheEntry{}, ctx.Err()
		}
	}
	if haveV4 && v4.err == nil && haveV6 && v6.err == nil {
		expires := v4.entry.expires
		if v6.entry.expires.Before(expires) {
			expires = v6.entry.expires
		}
		return dnsCacheEntry{
			addresses: interleaveAddresses(v4.entry.addresses, v6.entry.addresses),
			expires:   expires,
		}, nil
	}
	if haveV4 && v4.err == nil {
		return v4.entry, nil
	}
	if haveV6 && v6.err == nil {
		return v6.entry, nil
	}
	if haveV4 {
		return dnsCacheEntry{}, v4.err
	}
	return dnsCacheEntry{}, v6.err
}

func (resolver *dnsResolver) queryFamily(ctx context.Context, host, subnet string, recordType int) (dnsCacheEntry, error) {
	endpoints := resolver.endpoints
	count := len(endpoints)
	if count == 0 {
		if recordType == 28 {
			return dnsCacheEntry{}, errors.New("DoH 未返回公网 IPv6 地址")
		}
		return dnsCacheEntry{}, errors.New("DoH 未返回公网 IPv4 地址")
	}
	if count == 1 {
		return resolver.queryEndpoint(ctx, endpoints[0], host, subnet, recordType)
	}
	startIdx := int(resolver.preferredIdx.Load())
	if startIdx < 0 || startIdx >= count {
		startIdx = 0
	}
	type dohOutcome struct {
		idx   int
		entry dnsCacheEntry
		err   error
	}
	raceCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	results := make(chan dohOutcome, count)
	launch := func(idx int) {
		endpoint := endpoints[idx]
		go func() {
			entry, err := resolver.queryEndpoint(raceCtx, endpoint, host, subnet, recordType)
			results <- dohOutcome{idx: idx, entry: entry, err: err}
		}()
	}
	launched := 0
	completed := 0
	lastErr := errors.New("DoH 未返回公网 IPv4 地址")
	if recordType == 28 {
		lastErr = errors.New("DoH 未返回公网 IPv6 地址")
	}
	launch(startIdx)
	launched = 1
	timer := time.NewTimer(350 * time.Millisecond)
	defer timer.Stop()
	for completed < count {
		if launched < count {
			select {
			case out := <-results:
				completed++
				if out.err == nil {
					resolver.preferredIdx.Store(int32(out.idx))
					return out.entry, nil
				}
				lastErr = out.err
				if completed == launched {
					launch((startIdx + launched) % count)
					launched++
					if !timer.Stop() {
						select {
						case <-timer.C:
						default:
						}
					}
					timer.Reset(350 * time.Millisecond)
				}
			case <-timer.C:
				launch((startIdx + launched) % count)
				launched++
				if launched < count {
					timer.Reset(350 * time.Millisecond)
				}
			case <-ctx.Done():
				return dnsCacheEntry{}, ctx.Err()
			}
		} else {
			select {
			case out := <-results:
				completed++
				if out.err == nil {
					resolver.preferredIdx.Store(int32(out.idx))
					return out.entry, nil
				}
				lastErr = out.err
			case <-ctx.Done():
				return dnsCacheEntry{}, ctx.Err()
			}
		}
	}
	return dnsCacheEntry{}, lastErr
}
