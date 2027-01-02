package core

// 切网/DNS 回退的等价逻辑汇总：
//   - DoH 同时查 A/AAAA，地址交错排列（v4,v6,v4,v6…），
//     备用地址尝试总数上限 4 次（roundTripResolved）；
//   - 安全请求（无 body 的 GET/HEAD）在备用地址全失败
//     后，用原始域名经系统 DNS 再重试一次；
//   - 非安全请求只要已连上（GotConn）就不再换地址重试，
//     防重复提交；
//   - DNS generation：切网 reset 时作废在途 DoH 查询与
//     缓存，旧 generation 的结果不入缓存、自动重查。
// reset 入口是 Downloader.resetNetwork（见
// network_transport.go），它会调用 resetNetworkFallback。

import "net/http"

// isSafeFallbackRequest 判断请求能否在失败后安全重放：
// GET/HEAD 且无 body。带 body 的请求即使 GetBody 可
// 重放也不算安全（原始域名重试只给安全请求）。
func isSafeFallbackRequest(request *http.Request) bool {
	if request.Method != http.MethodGet && request.Method != http.MethodHead {
		return false
	}
	return request.Body == nil || request.Body == http.NoBody
}

// interleaveAddresses 把 IPv4/IPv6 地址交错合并，
// IPv4 在前（与既有仅 A 记录时的顺序一致），去重。
func interleaveAddresses(v4, v6 []string) []string {
	seen := map[string]bool{}
	addresses := make([]string, 0, len(v4)+len(v6))
	for index := 0; index < len(v4) || index < len(v6); index++ {
		for _, list := range [][]string{v4, v6} {
			if index < len(list) && !seen[list[index]] {
				seen[list[index]] = true
				addresses = append(addresses, list[index])
			}
		}
	}
	return addresses
}

// retryOriginalHost 在备用 DNS 地址全失败后，给安全
// 请求一次原始域名重试机会（走 base transport 的
// 系统 DNS/代理，切网恢复或 DoH 地址不可达时有用）。
// 非安全请求、上下文已取消时不重试；重试也失败则
// 返回备用路径的原始错误，保持既有错误文案语义。
func (transport *cdnTransport) retryOriginalHost(request *http.Request, resolvedErr error) (*http.Response, error) {
	if !isSafeFallbackRequest(request) || request.Context().Err() != nil {
		return nil, resolvedErr
	}
	retry := request.Clone(request.Context())
	retry.Body = nil
	response, err := transport.base.RoundTrip(retry)
	if err != nil {
		if shouldResetOnTransportError(request.Context(), err) {
			transport.base.CloseIdleConnections()
		}
		return nil, resolvedErr
	}
	if response != nil {
		response.Request = request
	}
	return response, nil
}

// findCDNTransport 沿包装链找 cdnTransport（浏览器指纹
// transport 包着它），找不到返回 nil。
func findCDNTransport(roundTripper http.RoundTripper) *cdnTransport {
	switch transport := roundTripper.(type) {
	case *cdnTransport:
		return transport
	case *huangguoBrowserTransport:
		return findCDNTransport(transport.base)
	default:
		return nil
	}
}

// resetNetworkFallback 是切网 reset 的 DNS 入口：作废
// DNS generation（在途 DoH 查询取消、缓存清空）、
// 清掉 CDN 优选路由与钉住的连接。由
// Downloader.resetNetwork 调用；与 client.
// CloseIdleConnections 的链路重复执行也无害。
func (d *Downloader) resetNetworkFallback() {
	if d == nil {
		return
	}
	seen := map[*cdnTransport]bool{}
	reset := func(client *http.Client) {
		if client == nil {
			return
		}
		if cdn := findCDNTransport(client.Transport); cdn != nil && !seen[cdn] {
			seen[cdn] = true
			cdn.CloseIdleConnections()
		}
	}
	reset(d.client)
	d.directMu.Lock()
	direct := d.direct
	d.directMu.Unlock()
	reset(direct)
}
