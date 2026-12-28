package core

import (
	"context"
	"encoding/base64"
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

// TVBox 配置全形态：spider/wallpaper 忽略，sites 分类转换
// （type 0 XML CMS / type 1 JSON CMS / type 3 JS·PY / jar 标注），
// lives 可导入的进 extras、不支持的逐项说明，parses 说明未导入，
// searchable=0 的 CMS 不声明搜索能力，hide 站点标注未导入。
func TestConvertTVBoxConfigExtras(t *testing.T) {
	config := `{
		"spider": "https://example.net/spider.jar;md5;abc",
		"wallpaper": "https://example.net/wall.jpg",
		"sites": [
			{"key":"xml","name":"XML站","type":0,"api":"https://xml.example.net/api.php/provide/vod/at/xml/","searchable":1},
			{"key":"json","name":"JSON站","type":1,"api":"https://json.example.net/api.php/provide/vod/","searchable":0,"quickSearch":0,"filterable":1},
			{"key":"js","name":"JS站","type":3,"api":"https://example.net/a.js","searchable":0,"ext":"token"},
			{"key":"jar","name":"JAR站","type":3,"api":"csp_XBPQ","jar":"https://example.net/x.jar"},
			{"key":"hidden","name":"隐藏站","type":1,"api":"https://hidden.example.net/api.php/provide/vod/","hide":1}
		],
		"lives": [
			{"name":"直播一","type":0,"url":"https://live.example.net/list.txt","epg":"https://epg.example.net/guide.xml","ua":"TestUA/1.0"},
			{"name":"相对直播","type":0,"url":"./live.m3u"},
			{"name":"代理直播","type":0,"url":"proxy://do=live&type=txt&ext=abc"},
			{"name":"本地直播","type":0,"url":"http://127.0.0.1:9978/live.txt"},
			{"name":"隐藏直播","type":0,"url":"https://live.example.net/hide.txt","hide":1}
		],
		"parses": [
			{"name":"解析一","type":0,"url":"https://parse.example.net/?url="},
			{"name":"解析二","type":1,"url":"https://parse2.example.net/"}
		]
	}`
	entries, extras, err := convertSourcePackagesDetailedFull(
		[]byte(config), "https://config.example.net/tvbox/index.json", "")
	if err != nil {
		t.Fatal(err)
	}
	if extras == nil {
		t.Fatal("tvbox config should return extras")
	}
	if len(entries) != 5 {
		t.Fatalf("entries = %d, want 5", len(entries))
	}
	// type 0/1 CMS 直接成包；searchable=0 的 JSON站不声明搜索。
	for index, wantSearch := range []bool{true, false} {
		module, err := unpackModule(entries[index].pkg)
		if err != nil {
			t.Fatal(err)
		}
		hasSearch := false
		for _, capability := range module.manifest.Capabilities {
			if capability == "search" {
				hasSearch = true
			}
		}
		if hasSearch != wantSearch {
			t.Fatalf("entry %d search = %v, want %v (capabilities %v)",
				index, hasSearch, wantSearch, module.manifest.Capabilities)
		}
		if !strings.HasPrefix(module.manifest.ID, "cms-") {
			t.Fatalf("cms module id = %q, want cms- prefix (限制级手动标记按前缀判)", module.manifest.ID)
		}
	}
	if entries[2].remote == nil || entries[2].remote.kind != "js" ||
		entries[2].remote.ext != "token" || entries[2].remote.searchable != 0 {
		t.Fatalf("js remote = %+v", entries[2].remote)
	}
	skipped := entries[3].skipped + "\n" + entries[4].skipped
	for _, want := range []string{"JAR站（JAR）", "spider jar", "隐藏站", "hide"} {
		if !strings.Contains(skipped, want) {
			t.Fatalf("site skipped missing %q:\n%s", want, skipped)
		}
	}
	if len(extras.Lives) != 2 {
		t.Fatalf("lives = %+v, want 2 importable", extras.Lives)
	}
	if extras.Lives[0].URL != "https://live.example.net/list.txt" ||
		extras.Lives[0].EPG != "https://epg.example.net/guide.xml" ||
		extras.Lives[0].UA != "TestUA/1.0" {
		t.Fatalf("live[0] = %+v", extras.Lives[0])
	}
	// 相对直播地址按配置地址补全。
	if extras.Lives[1].URL != "https://config.example.net/tvbox/live.m3u" {
		t.Fatalf("relative live url = %q", extras.Lives[1].URL)
	}
	extraSkipped := strings.Join(extras.Skipped, "\n")
	for _, want := range []string{"代理直播", "proxy", "本地直播", "内网", "隐藏直播", "hide", "parses", "2 个未导入"} {
		if !strings.Contains(extraSkipped, want) {
			t.Fatalf("extras skipped missing %q:\n%s", want, extraSkipped)
		}
	}
	if len(extras.Warehouses) != 0 {
		t.Fatalf("warehouses = %+v, want none", extras.Warehouses)
	}
}

// 多仓配置只返回仓库列表待选择；与 sites 并存时不展开、只说明。
func TestConvertTVBoxWarehouses(t *testing.T) {
	entries, extras, err := convertSourcePackagesDetailedFull([]byte(`{"urls":[
		{"name":"仓一","url":"https://example.net/one.json"},
		{"name":"仓二","url":"./two.json"},
		"https://example.net/three.json",
		{"name":"本地仓","url":"clan://localhost/tvbox.json"}
	]}`), "https://config.example.net/index.json", "")
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 0 || extras == nil || len(extras.Warehouses) != 3 {
		t.Fatalf("entries=%d extras=%+v", len(entries), extras)
	}
	if extras.Warehouses[1].URL != "https://config.example.net/two.json" {
		t.Fatalf("relative warehouse = %q", extras.Warehouses[1].URL)
	}
	if extras.Warehouses[2].Name != "example.net" {
		t.Fatalf("bare warehouse name = %q", extras.Warehouses[2].Name)
	}

	_, extras, err = convertSourcePackagesDetailedFull([]byte(`{
		"sites":[{"key":"a","name":"站","type":1,"api":"https://a.example.net/api.php/provide/vod/"}],
		"urls":[{"name":"仓","url":"https://example.net/one.json"}]
	}`), "https://config.example.net/index.json", "")
	if err != nil {
		t.Fatal(err)
	}
	if len(extras.Warehouses) != 0 ||
		!strings.Contains(strings.Join(extras.Skipped, "\n"), "多仓") {
		t.Fatalf("mixed config extras = %+v", extras)
	}
}

// base64 编码配置与带杂质的 JSON 都能识别。
func TestConvertTVBoxBase64AndNoisyConfig(t *testing.T) {
	plain := `{"sites":[{"key":"a","name":"站","type":1,"api":"https://a.example.net/api.php/provide/vod/"}],"lives":[{"name":"直播","type":0,"url":"https://live.example.net/l.txt"}]}`
	encoded := base64.StdEncoding.EncodeToString([]byte(plain))
	entries, extras, err := convertSourcePackagesDetailedFull([]byte(encoded), "", "")
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 1 || entries[0].pkg == nil || extras == nil || len(extras.Lives) != 1 {
		t.Fatalf("base64 config entries=%+v extras=%+v", entries, extras)
	}

	entries, extras, err = convertSourcePackagesDetailedFull(
		[]byte("配置说明文字\n"+plain+"\n-- 完 --"), "", "")
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 1 || extras == nil || len(extras.Lives) != 1 {
		t.Fatalf("noisy config entries=%+v extras=%+v", entries, extras)
	}
}

// 中文域名（IDN）配置/CMS/直播地址转 punycode，ASCII 不动。
func TestPunycodeAddress(t *testing.T) {
	converted := punycodeAddress("http://tvbox.王二小放牛娃.top")
	if !strings.HasPrefix(converted, "http://tvbox.xn--") ||
		!strings.HasSuffix(converted, ".top") {
		t.Fatalf("punycode = %q", converted)
	}
	if got := punycodeAddress("https://example.net:8443/a.js?x=1"); got != "https://example.net:8443/a.js?x=1" {
		t.Fatalf("ascii address changed: %q", got)
	}
	normalized, _, host, err := normalizeCMSAPI("https://采集.示例站.top/api.php/provide/vod/")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(host, "xn--") || !strings.Contains(normalized, "xn--") {
		t.Fatalf("cms idn normalized=%q host=%q", normalized, host)
	}
}

// 没有可装站源的 TVBox 配置（全 jar + lives）prepare 返回占位
// 信息承载跳过原因与直播源，而不是抛错丢掉 lives。
func TestPrepareTVBoxLivesOnlyConfig(t *testing.T) {
	engine := &nativeEngine{
		downloader:     &Downloader{cfg: Config{dataDir: t.TempDir()}},
		cacheDirectory: t.TempDir(),
	}
	config := `{"sites":[
		{"key":"jar","name":"JAR站","type":3,"api":"csp_XBPQ"}
	],"lives":[
		{"name":"直播","type":0,"url":"https://live.example.net/l.txt"}
	]}`
	file := filepath.Join(t.TempDir(), "tvbox.json")
	if err := os.WriteFile(file, []byte(config), 0o600); err != nil {
		t.Fatal(err)
	}
	info, err := engine.prepareModule(context.Background(), file, "", "", false)
	if err != nil {
		t.Fatal(err)
	}
	if info.Token != "" || len(info.Batch) != 0 {
		t.Fatalf("placeholder should have no token/batch: %+v", info)
	}
	if len(info.BatchLives) != 1 || info.BatchLives[0].URL != "https://live.example.net/l.txt" {
		t.Fatalf("batchLives = %+v", info.BatchLives)
	}
	if !strings.Contains(strings.Join(info.BatchSkipped, "\n"), "JAR站") {
		t.Fatalf("batchSkipped = %v", info.BatchSkipped)
	}
}
