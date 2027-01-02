package core

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"
)

func TestInterleaveAddresses(t *testing.T) {
	got := interleaveAddresses(
		[]string{"1.1.1.1", "2.2.2.2", "3.3.3.3"},
		[]string{"2606:4700:4700::1111", "2606:4700:4700::1001"},
	)
	want := []string{"1.1.1.1", "2606:4700:4700::1111", "2.2.2.2", "2606:4700:4700::1001", "3.3.3.3"}
	if strings.Join(got, ",") != strings.Join(want, ",") {
		t.Fatalf("interleave = %v, want %v", got, want)
	}
	if got := interleaveAddresses(nil, []string{"2606:4700:4700::1111"}); len(got) != 1 {
		t.Fatalf("v6-only interleave = %v", got)
	}
}

func TestIsSafeFallbackRequest(t *testing.T) {
	get, _ := http.NewRequest(http.MethodGet, "https://example.com/", nil)
	head, _ := http.NewRequest(http.MethodHead, "https://example.com/", nil)
	post, _ := http.NewRequest(http.MethodPost, "https://example.com/", bytes.NewReader([]byte("{}")))
	getBody, _ := http.NewRequest(http.MethodGet, "https://example.com/", bytes.NewReader([]byte("x")))
	if !isSafeFallbackRequest(get) || !isSafeFallbackRequest(head) {
		t.Fatal("GET/HEAD without body should be safe")
	}
	if isSafeFallbackRequest(post) || isSafeFallbackRequest(getBody) {
		t.Fatal("requests with body should not be safe")
	}
}

// 安全请求：系统 DNS 先失败、备用 IP 也连不上，全部
// 失败后用原始域名重试成功。
func TestCDNTransportSafeRequestRetriesOriginalHost(t *testing.T) {
	const targetHost = "log.snssdk.com"
	const badIP = "117.33.188.1"

	server, pool := newTLSServerForHost(t, targetHost, http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		_, _ = writer.Write([]byte("original-ok"))
	}))
	_, serverPort, _ := net.SplitHostPort(server.Listener.Addr().String())

	var hostDials atomic.Int32
	base := newCoreTransport(nil, false)
	base.TLSClientConfig.RootCAs = pool
	base.DialContext = func(ctx context.Context, network, address string) (net.Conn, error) {
		host, _, _ := net.SplitHostPort(address)
		switch host {
		case targetHost:
			if hostDials.Add(1) == 1 {
				return nil, &net.DNSError{Err: "temporary failure", Name: targetHost, IsTemporary: true}
			}
			return (&net.Dialer{}).DialContext(ctx, network, server.Listener.Addr().String())
		case badIP:
			return nil, &net.OpError{Op: "dial", Net: "tcp",
				Addr: &net.TCPAddr{IP: net.ParseIP(badIP), Port: 443},
				Err:  errors.New("refused")}
		default:
			return nil, errors.New("unexpected dial target: " + address)
		}
	}

	resolver := newDNSResolver(base)
	resolver.endpoints = nil
	seedResolverCache(resolver, targetHost, "", badIP)
	seedResolverCache(resolver, targetHost, dnsAlternateSubnet, badIP)
	cdn := newCDNTransport(base, resolver)

	request, err := http.NewRequestWithContext(context.Background(), http.MethodGet,
		"https://"+net.JoinHostPort(targetHost, serverPort)+"/ping", nil)
	if err != nil {
		t.Fatal(err)
	}
	response, err := cdn.RoundTrip(request)
	if err != nil {
		t.Fatalf("RoundTrip failed: %v", err)
	}
	defer response.Body.Close()
	body, _ := io.ReadAll(response.Body)
	if string(body) != "original-ok" {
		t.Fatalf("body = %q, want original-ok", body)
	}
	if got := hostDials.Load(); got != 2 {
		t.Fatalf("original host dialed %d times, want 2 (initial + retry)", got)
	}
}

// 非安全请求在备用地址已连上后失败：不再换下一个
// 地址重放，防重复提交。
func TestCDNTransportResolvedDoesNotReplayPOSTAfterGotConn(t *testing.T) {
	const targetHost = "log.snssdk.com"
	const badIP = "117.33.188.1"
	const goodIP = "117.33.188.99"

	var goodHits atomic.Int32
	goodServer, pool := newTLSServerForHost(t, targetHost, http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		goodHits.Add(1)
		_, _ = writer.Write([]byte("good"))
	}))
	_, goodPort, _ := net.SplitHostPort(goodServer.Listener.Addr().String())

	hijackServer, _ := newTLSServerForHost(t, targetHost, http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		if hijacker, ok := writer.(http.Hijacker); ok {
			if conn, _, err := hijacker.Hijack(); err == nil {
				_ = conn.Close()
			}
		}
	}))

	base := newCoreTransport(nil, false)
	base.TLSClientConfig.RootCAs = pool
	base.DialContext = func(ctx context.Context, network, address string) (net.Conn, error) {
		host, _, _ := net.SplitHostPort(address)
		switch host {
		case badIP:
			return (&net.Dialer{}).DialContext(ctx, network, hijackServer.Listener.Addr().String())
		case goodIP:
			return (&net.Dialer{}).DialContext(ctx, network, goodServer.Listener.Addr().String())
		default:
			return nil, errors.New("unexpected dial target: " + address)
		}
	}

	resolver := newDNSResolver(base)
	resolver.endpoints = nil
	seedResolverCache(resolver, targetHost, "", badIP, goodIP)
	cdn := newCDNTransport(base, resolver)

	request, err := http.NewRequestWithContext(context.Background(), http.MethodPost,
		"https://"+net.JoinHostPort(targetHost, goodPort)+"/register", bytes.NewReader([]byte("once")))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := cdn.roundTripResolved(request, nil, request.URL.Host,
		[]string{"", dnsAlternateSubnet}, map[string]bool{}, errors.New("initial failed")); err == nil {
		t.Fatal("expected error after hijacked connection")
	}
	if got := goodHits.Load(); got != 0 {
		t.Fatalf("POST replayed to next address %d times after GotConn", got)
	}
}

// A/AAAA 同时查询并交错合并；切网 reset 作废在途查询，
// 旧 generation 结果不入缓存，自动重查成功。
func TestDNSResolverAAAAInterleaveAndGenerationReset(t *testing.T) {
	var calls atomic.Int32
	blockFirst := atomic.Bool{}
	blockFirst.Store(true)
	dohServer := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		calls.Add(1)
		if blockFirst.Load() {
			<-request.Context().Done()
			return
		}
		writer.Header().Set("Content-Type", "application/dns-json")
		if request.URL.Query().Get("type") == "AAAA" {
			_, _ = writer.Write([]byte(`{"Status":0,"Answer":[{"type":28,"TTL":60,"data":"2606:4700:4700::1111"}]}`))
			return
		}
		_, _ = writer.Write([]byte(`{"Status":0,"Answer":[{"type":1,"TTL":60,"data":"117.33.188.99"},{"type":1,"TTL":60,"data":"117.33.188.100"}]}`))
	}))
	defer dohServer.Close()

	base := newCoreTransport(nil, false)
	base.DialContext = (&net.Dialer{}).DialContext
	resolver := newDNSResolver(base)
	resolver.endpoints = []string{dohServer.URL + "/resolve"}
	generationBefore := resolver.generation.Load()

	type lookupResult struct {
		entry dnsCacheEntry
		err   error
	}
	done := make(chan lookupResult, 1)
	go func() {
		entry, err := resolver.lookupEntry(context.Background(), "log.snssdk.com", "")
		done <- lookupResult{entry, err}
	}()

	// 等 A/AAAA 两族查询都在途后模拟切网。
	deadline := time.Now().Add(5 * time.Second)
	for calls.Load() < 2 && time.Now().Before(deadline) {
		time.Sleep(10 * time.Millisecond)
	}
	if calls.Load() < 2 {
		t.Fatal("A/AAAA queries did not start")
	}
	blockFirst.Store(false)
	resolver.reset()
	if resolver.generation.Load() != generationBefore+1 {
		t.Fatal("reset should bump DNS generation")
	}

	select {
	case result := <-done:
		if result.err != nil {
			t.Fatalf("lookupEntry after reset failed: %v", result.err)
		}
		want := []string{"117.33.188.99", "2606:4700:4700::1111", "117.33.188.100"}
		if strings.Join(result.entry.addresses, ",") != strings.Join(want, ",") {
			t.Fatalf("addresses = %v, want interleaved %v", result.entry.addresses, want)
		}
	case <-time.After(10 * time.Second):
		t.Fatal("lookupEntry did not finish after reset")
	}

	resolver.mu.Lock()
	cached := resolver.cache["log.snssdk.com|"]
	resolver.mu.Unlock()
	if len(cached.addresses) != 3 {
		t.Fatalf("new generation result should be cached, got %v", cached.addresses)
	}
}
