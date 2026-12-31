package core

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"io"
	"net/http"
	"os/exec"
	"strings"
	"testing"
)

func TestParsePyLocalProxyURL(t *testing.T) {
	params, ok := parsePyLocalProxyURL(
		"http://127.0.0.1:9978/proxy?do=py&url=https%3A%2F%2Fidx.example.net%2Fa%2Fb.m3u8")
	if !ok || params["do"] != "py" || params["url"] != "https://idx.example.net/a/b.m3u8" {
		t.Fatalf("fongmi form: ok=%v params=%v", ok, params)
	}
	params, ok = parsePyLocalProxyURL("proxy://do=py&url=https%3A%2F%2Fexample.net%2Fx.m3u8")
	if !ok || params["url"] != "https://example.net/x.m3u8" {
		t.Fatalf("proxy scheme: ok=%v params=%v", ok, params)
	}
	for _, raw := range []string{
		"https://cdn.example.net/a.m3u8",
		"http://127.0.0.1:8780/api/video",     // 红果本地服务
		"http://127.0.0.1:54321/token/a.m3u8", // 流服务
		"http://127.0.0.1:9978/other?do=py",
		"",
	} {
		if _, ok := parsePyLocalProxyURL(raw); ok {
			t.Fatalf("should not be localProxy: %q", raw)
		}
	}
}

const pyLocalProxySource = `# -*- coding: utf-8 -*-
from base.spider import Spider

class Spider(Spider):
    def getName(self):
        return "代理测试源"
    def homeContent(self, filter=False):
        return {"class": [{"type_id": "1", "type_name": "电影"}]}
    def detailContent(self, ids):
        return {"list": [{"vod_id": ids[0], "vod_name": "片",
                          "vod_play_from": "线",
                          "vod_play_url": "正片$https://idx.example.net/v/enc.m3u8"}]}
    def playerContent(self, flag, id, vipFlags=None):
        # 与草莓视频同形态：硬编码 9978 + &url=
        return {"parse": 0,
                "url": "http://127.0.0.1:9978/proxy?do=py&url=" + id,
                "header": {}}
    def localProxy(self, param):
        if param.get("seg"):
            return [200, "video/mp2t", b"\x47\x40\x11\x10" + b"\xff" * 100, None]
        body = ("#EXTM3U\n#EXT-X-VERSION:3\n"
                "#EXT-X-KEY:METHOD=AES-128,URI=\"keys/k.bin\"\n"
                "#EXTINF:6.0,\nseg1.ts\n"
                "#EXTINF:6.0,\nhttp://127.0.0.1:9978/proxy?do=py&seg=2\n"
                "#EXT-X-ENDLIST\n")
        return [200, "application/vnd.apple.mpegurl", body.encode(), None]
`

// 端到端：playerContent 的 9978 地址被改写到本机代理，请求它
// 转调源 localProxy 拿到解密列表，相对分片/密钥按原列表地址
// 解析，列表内的代理分片再改写且能取到二进制分片。
func TestPyLocalProxyEndToEnd(t *testing.T) {
	if _, err := exec.LookPath("python3"); err != nil {
		t.Skip("no python3 on this machine")
	}
	payload, _ := json.Marshal(map[string]any{
		"code":   base64.StdEncoding.EncodeToString([]byte(pyLocalProxySource)),
		"extend": "",
		"method": "playerContent",
		"args":   json.RawMessage(`["线","https://idx.example.net/v/enc.m3u8",[]]`),
	})
	raw, err := pyHostCall(context.Background(), "pylocalproxy-test", string(payload))
	if err != nil {
		t.Fatal(err)
	}
	var result struct {
		URL string `json:"url"`
	}
	if err := json.Unmarshal([]byte(raw), &result); err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(result.URL, "http://127.0.0.1:") ||
		!strings.Contains(result.URL, "/pyproxy/") ||
		!strings.HasSuffix(result.URL, ".m3u8") ||
		strings.Contains(result.URL, ":9978/") {
		t.Fatalf("rewritten url = %q", result.URL)
	}
	response, err := http.Get(result.URL)
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(response.Body)
	_ = response.Body.Close()
	if response.StatusCode != 200 ||
		!strings.Contains(response.Header.Get("Content-Type"), "mpegurl") {
		t.Fatalf("playlist status=%d type=%q", response.StatusCode,
			response.Header.Get("Content-Type"))
	}
	playlist := string(body)
	for _, want := range []string{
		`URI="https://idx.example.net/v/keys/k.bin"`,
		"https://idx.example.net/v/seg1.ts",
		"/pyproxy/",
	} {
		if !strings.Contains(playlist, want) {
			t.Fatalf("playlist missing %q:\n%s", want, playlist)
		}
	}
	if strings.Contains(playlist, "9978") {
		t.Fatalf("playlist still references 9978:\n%s", playlist)
	}
	// 列表内的代理分片：二进制原样返回（base64 通道不损坏）。
	var segmentURL string
	for _, line := range strings.Split(playlist, "\n") {
		if strings.Contains(line, "/pyproxy/") {
			segmentURL = strings.TrimSpace(line)
		}
	}
	if segmentURL == "" {
		t.Fatalf("no rewritten segment in:\n%s", playlist)
	}
	segment, err := http.Get(segmentURL)
	if err != nil {
		t.Fatal(err)
	}
	segmentBody, _ := io.ReadAll(segment.Body)
	_ = segment.Body.Close()
	if segment.StatusCode != 200 || len(segmentBody) != 104 ||
		segmentBody[0] != 0x47 || segmentBody[4] != 0xff {
		t.Fatalf("segment status=%d len=%d head=%v",
			segment.StatusCode, len(segmentBody), segmentBody[:8])
	}
}

// getProxyUrl 垫片返回标准形态，靠它拼地址的源同样被改写。
func TestPyGetProxyURLShim(t *testing.T) {
	if _, err := exec.LookPath("python3"); err != nil {
		t.Skip("no python3 on this machine")
	}
	source := strings.Replace(pyLocalProxySource,
		`"url": "http://127.0.0.1:9978/proxy?do=py&url=" + id,`,
		`"url": self.getProxyUrl() + "&url=" + id,`, 1)
	payload, _ := json.Marshal(map[string]any{
		"code":   base64.StdEncoding.EncodeToString([]byte(source)),
		"extend": "",
		"method": "playerContent",
		"args":   json.RawMessage(`["线","https://idx.example.net/v/enc.m3u8",[]]`),
	})
	raw, err := pyHostCall(context.Background(), "pylocalproxy-shim-test", string(payload))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(raw, "/pyproxy/") {
		t.Fatalf("shim proxy url not rewritten: %s", raw)
	}
}

// 封面走 localProxy 的源（vod_pic 给 9978 代理地址，靠源
// localProxy 解密出图）：列表结果里的封面地址须改写到本机
// 代理且带图片扩展名，请求它能取到图片字节；普通封面不动。
func TestPyLocalProxyCoverRewrite(t *testing.T) {
	if _, err := exec.LookPath("python3"); err != nil {
		t.Skip("no python3 on this machine")
	}
	source := `# -*- coding: utf-8 -*-
from base.spider import Spider

class Spider(Spider):
    def getName(self):
        return "封面代理测试源"
    def categoryContent(self, tid, pg, filter=False, extend=None):
        return {"list": [
            {"vod_id": "1", "vod_name": "片一",
             "vod_pic": self.getProxyUrl() + "&url=https%3A%2F%2Fcdn.example.net%2Fa%2Fcover&v=7"},
            {"vod_id": "2", "vod_name": "片二",
             "vod_pic": "https://cdn.example.net/b/plain.jpg"},
        ]}
    def localProxy(self, param):
        return [200, "image/jpeg", b"\xff\xd8\xff\xe0" + b"\x00" * 64, None]
`
	payload, _ := json.Marshal(map[string]any{
		"code":   base64.StdEncoding.EncodeToString([]byte(source)),
		"extend": "",
		"method": "categoryContent",
		"args":   json.RawMessage(`["1","1",false,{}]`),
	})
	raw, err := pyHostCall(context.Background(), "pylocalproxy-cover-test", string(payload))
	if err != nil {
		t.Fatal(err)
	}
	var result struct {
		List []struct {
			Pic string `json:"vod_pic"`
		} `json:"list"`
	}
	if err := json.Unmarshal([]byte(raw), &result); err != nil {
		t.Fatal(err)
	}
	if len(result.List) != 2 {
		t.Fatalf("list = %s", raw)
	}
	cover := result.List[0].Pic
	if !strings.Contains(cover, "/pyproxy/") || strings.Contains(cover, ":9978/") ||
		!strings.HasSuffix(cover, ".jpg") {
		t.Fatalf("cover not rewritten: %q", cover)
	}
	if result.List[1].Pic != "https://cdn.example.net/b/plain.jpg" {
		t.Fatalf("plain cover changed: %q", result.List[1].Pic)
	}
	response, err := http.Get(cover)
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(response.Body)
	_ = response.Body.Close()
	if response.StatusCode != 200 || len(body) != 68 || body[0] != 0xff || body[1] != 0xd8 {
		t.Fatalf("cover status=%d len=%d", response.StatusCode, len(body))
	}
}
