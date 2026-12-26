package core

import (
	"context"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestConvertTVBoxSitesDetailedClassification(t *testing.T) {
	subscription := `{"sites":[
		{"key":"cms","name":"采集站","type":1,"api":"https://cms.example.net/api.php/provide/vod/"},
		{"key":"js","name":"JS站","type":3,"api":"https://example.net/spider.js","ext":{"host":"https://js.example.net"}},
		{"key":"py","name":"PY站","type":3,"api":"https://example.net/spider.py","ext":"token123"},
		{"key":"drpy","name":"规则站","type":3,"api":"https://example.net/drpy2.min.js","ext":"https://example.net/rules/rule.js"},
		{"key":"jar","name":"JAR站","type":3,"api":"csp_XBPQ","ext":"{}"},
		{"key":"t4","name":"T4站","type":4,"api":"https://example.net/t4"},
		{"key":"local","name":"本地站","type":3,"api":"http://127.0.0.1:9978/proxy?do=py"},
		{"key":"auto","name":"无扩展名站","type":3,"api":"https://example.net/spider"},
		{"key":"dup","name":"JS站重复","type":3,"api":"https://example.net/spider.js","ext":{"host":"https://js.example.net"}}
	]}`
	entries, err := convertSourcePackagesDetailed([]byte(subscription), "https://example.net/sub.json", "")
	if err != nil {
		t.Fatal(err)
	}
	// 重复 JS 站合并，其余 8 个站点各一条且顺序不变。
	if len(entries) != 8 {
		t.Fatalf("entries = %d, want 8: %+v", len(entries), entries)
	}
	if entries[0].pkg == nil {
		t.Fatal("CMS site should produce a package directly")
	}
	remoteKinds := []string{}
	for _, entry := range entries[1:4] {
		if entry.remote == nil {
			t.Fatalf("expected remote site, got %+v", entry)
		}
		remoteKinds = append(remoteKinds, entry.remote.kind+":"+entry.remote.name)
	}
	if strings.Join(remoteKinds, ",") != "js:JS站,py:PY站,js:规则站" {
		t.Fatalf("remote sites = %v", remoteKinds)
	}
	// drpy 的 ext 规则文件是下载目标，ext 参数本身不再透传。
	if entries[3].remote.address != "https://example.net/rules/rule.js" || entries[3].remote.ext != "" {
		t.Fatalf("drpy remote = %+v", entries[3].remote)
	}
	// JS 对象 ext 序列化透传，PY 字符串 ext 原样透传。
	if !strings.Contains(entries[1].remote.ext, "js.example.net") || entries[2].remote.ext != "token123" {
		t.Fatalf("ext passthrough js=%q py=%q", entries[1].remote.ext, entries[2].remote.ext)
	}
	skipped := []string{}
	for _, entry := range entries[4:7] {
		skipped = append(skipped, entry.skipped)
	}
	joined := strings.Join(skipped, "\n")
	for _, want := range []string{"JAR站（JAR）", "spider jar", "T4站（T4）", "本地站", "本地或内网"} {
		if !strings.Contains(joined, want) {
			t.Fatalf("skipped reasons missing %q:\n%s", want, joined)
		}
	}
	if entries[7].remote == nil || entries[7].remote.kind != "auto" {
		t.Fatalf("extensionless type3 should be auto remote: %+v", entries[7])
	}
}

// rewriteTransport 把测试域名请求转到本地 httptest 服务（订阅里
// 的站点地址不能是 127.0.0.1，会被本地代理防护拦下）。
type rewriteTransport struct{ target *url.URL }

func (transport rewriteTransport) RoundTrip(request *http.Request) (*http.Response, error) {
	clone := request.Clone(request.Context())
	clone.URL.Scheme = transport.target.Scheme
	clone.URL.Host = transport.target.Host
	return http.DefaultTransport.RoundTrip(clone)
}

func TestPrepareSubscriptionWithJSAndPYSites(t *testing.T) {
	ruleSource := `var rule = {
  title: "规则站",
  host: "https://rule.example.org",
  searchUrl: "/vodsearch/**-fypage.html",
  searchable: 1,
  class_name: "电影",
  class_url: "1",
  "一级": "js: VODS = [];",
  "二级": "js: VOD = { vod_name: 'x', vod_play_from: '默认', vod_play_url: '第1集$/play/1.html' };",
  "搜索": "js: VODS = [];",
  lazy: "js: input = { parse: 0, url: 'https://media.example.org/x.m3u8' };"
};`
	pythonSource := "from base.spider import Spider\n\nclass Spider(Spider):\n    def homeContent(self, filter):\n        return {}\n"
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		switch request.URL.Path {
		case "/spider.js":
			_, _ = writer.Write([]byte(testSpiderSource))
		case "/rule.js":
			_, _ = writer.Write([]byte(ruleSource))
		case "/spider.py":
			_, _ = writer.Write([]byte(pythonSource))
		default:
			http.NotFound(writer, request)
		}
	}))
	t.Cleanup(server.Close)
	target, _ := url.Parse(server.URL)

	engine := &nativeEngine{
		downloader: &Downloader{
			cfg:    Config{dataDir: t.TempDir()},
			client: &http.Client{Transport: rewriteTransport{target: target}},
		},
		cacheDirectory: t.TempDir(),
	}
	subscription := `{"sites":[
		{"key":"cms","name":"采集站","type":1,"api":"https://cms.example.net/api.php/provide/vod/"},
		{"key":"js","name":"订阅JS站","type":3,"api":"https://sources.example.net/spider.js"},
		{"key":"py","name":"订阅PY站","type":3,"api":"https://sources.example.net/spider.py","ext":"py-token"},
		{"key":"drpy","name":"订阅规则站","type":3,"api":"https://sources.example.net/drpy2.min.js","ext":"https://sources.example.net/rule.js"},
		{"key":"jar","name":"JAR站","type":3,"api":"csp_XBPQ"},
		{"key":"bad","name":"坏JS站","type":3,"api":"https://sources.example.net/missing.js"}
	]}`
	file := filepath.Join(t.TempDir(), "sub.json")
	if err := os.WriteFile(file, []byte(subscription), 0o600); err != nil {
		t.Fatal(err)
	}
	info, err := engine.prepareModule(context.Background(), file, "", "", false)
	if err != nil {
		t.Fatal(err)
	}
	names := []string{}
	for _, entry := range info.Batch {
		names = append(names, entry.Name)
		if entry.Token == "" {
			t.Fatalf("batch entry %s missing token", entry.Name)
		}
	}
	if strings.Join(names, ",") != "采集站,订阅JS站,订阅PY站,订阅规则站" {
		t.Fatalf("batch names = %v", names)
	}
	skipped := strings.Join(info.BatchSkipped, "\n")
	for _, want := range []string{"JAR站（JAR）", "坏JS站（JS）", "下载源文件失败"} {
		if !strings.Contains(skipped, want) {
			t.Fatalf("batchSkipped missing %q:\n%s", want, skipped)
		}
	}
	// JS/PY 站点可真正安装。
	for _, entry := range info.Batch[1:3] {
		t.Cleanup(func() { _, _ = engine.uninstallModule(entry.ID) })
		result, err := engine.installModule(entry.Token)
		if err != nil || result["source"] != entry.ID || !nativeSourceAvailable(entry.ID) {
			t.Fatalf("install %s = %v, %v", entry.Name, result, err)
		}
	}
}

func TestConvertSingleTVBoxSiteObject(t *testing.T) {
	entries, err := convertSourcePackagesDetailed(
		[]byte(`{"name":"单JS站","type":3,"api":"https://example.net/one.js"}`), "", "")
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 1 || entries[0].remote == nil || entries[0].remote.kind != "js" || entries[0].remote.name != "单JS站" {
		t.Fatalf("entries = %+v", entries)
	}
}
