package core

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

const testSpiderSource = `// 示例影视 - JS 爬虫源
var HOST = "https://www.example-site.com";
var PIC = "https://img.example-site.com";
var LOCAL = "http://127.0.0.1:9978/proxy";
var spider = {
  home: function() {
    return { class: [{ type_id: "1", type_name: "电影" }], list: [] };
  },
  category: function(tid, pg) { return { page: pg, pagecount: 1, list: [] }; },
  detail: function(vid) {
    return { vod_id: vid, vod_name: "示例", vod_play_from: "默认", vod_play_url: "第1集$/play/1.html" };
  },
  play: function(playUrl) { return { url: "https://media.example-site.com/1.m3u8" }; },
  search: function(wd, pg) { return { page: pg, pagecount: 1, list: [] }; }
};`

func TestConvertSpiderSource(t *testing.T) {
	raw, err := convertSourcePackage([]byte(testSpiderSource), "example.js")
	if err != nil {
		t.Fatal(err)
	}
	module, err := unpackModule(raw)
	if err != nil {
		t.Fatal(err)
	}
	manifest := module.manifest
	if manifest.Name != "示例影视" {
		t.Fatalf("name = %q", manifest.Name)
	}
	if manifest.API != 2 || manifest.DynamicHosts == nil || manifest.DynamicHosts.Mode != dynamicHostModeScript {
		t.Fatalf("manifest api/dynamicHosts = %+v", manifest)
	}
	if manifest.DynamicHosts.httpsOnly() {
		t.Fatal("converted module should allow http dynamic hosts")
	}
	hosts := strings.Join(manifest.Hosts, ",")
	if !strings.Contains(hosts, "www.example-site.com") || !strings.Contains(hosts, "*.example-site.com") {
		t.Fatalf("hosts = %v", manifest.Hosts)
	}
	if strings.Contains(hosts, "127.0.0.1") {
		t.Fatalf("private host leaked into manifest: %v", manifest.Hosts)
	}
	if len(manifest.Capabilities) != 1 || manifest.Capabilities[0] != "search" {
		t.Fatalf("capabilities = %v", manifest.Capabilities)
	}
	_, code, err := modulePackageFiles(raw)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(code), "var spider") || !strings.Contains(string(code), "catalogPage") {
		t.Fatal("converted main.js does not embed source and adapter")
	}
	again, err := convertSourcePackage([]byte(testSpiderSource), "example.js")
	if err != nil {
		t.Fatal(err)
	}
	againModule, err := unpackModule(again)
	if err != nil {
		t.Fatal(err)
	}
	if againModule.manifest.ID != manifest.ID {
		t.Fatalf("id not deterministic: %q vs %q", againModule.manifest.ID, manifest.ID)
	}
}

func TestConvertRuleSource(t *testing.T) {
	source := `var rule = {
  title: "规则站",
  host: "https://rule.example.org",
  url: "/vodtype/fyclass-fypage.html",
  searchUrl: "/vodsearch/**-fypage.html",
  searchable: 1,
  class_name: "电影&剧集",
  class_url: "1&2",
  "一级": "js: VODS = [];",
  "二级": "js: VOD = { vod_name: 'x', vod_play_from: '默认', vod_play_url: '第1集$/play/1.html' };",
  "搜索": "js: VODS = [];",
  lazy: "js: input = { parse: 0, url: 'https://media.example.org/x.m3u8' };"
};`
	raw, err := convertSourcePackage([]byte(source), "rule.js")
	if err != nil {
		t.Fatal(err)
	}
	module, err := unpackModule(raw)
	if err != nil {
		t.Fatal(err)
	}
	if module.manifest.Name != "规则站" || !strings.HasPrefix(module.manifest.ID, "rule-") {
		t.Fatalf("manifest = %+v", module.manifest)
	}
}

func TestConvertClassicRuleRejected(t *testing.T) {
	source := `var rule = {
  title: "经典站",
  host: "https://classic.example.org",
  url: "/list/fyclass-fypage.html",
  class_name: "电影",
  class_url: "1",
  "一级": ".item;a&&Text;img&&src;.note;a&&href",
  "二级": { title: "h1&&Text", tabs: ".tab", lists: ".list a" },
  searchable: 0
};`
	if _, err := convertSourcePackage([]byte(source), "classic.js"); err == nil ||
		!strings.Contains(err.Error(), "经典 DRpy 选择器规则暂不支持") {
		t.Fatalf("classic rule error = %v", err)
	}
}

func TestConvertCMSSources(t *testing.T) {
	cases := []struct {
		name   string
		raw    string
		origin string
	}{
		{"json config", `{"name":"采集站","api":"https://api.example.net/api.php/provide/vod/"}`, "cms.json"},
		{"bare url", "https://api.example.net/api.php/provide/vod/", "cms.txt"},
		{"named line", "采集站,https://api.example.net/api.php/provide/vod/", "cms.txt"},
		{"root url", "https://api.example.net", "cms.txt"},
	}
	for _, testCase := range cases {
		t.Run(testCase.name, func(t *testing.T) {
			raw, err := convertSourcePackage([]byte(testCase.raw), testCase.origin)
			if err != nil {
				t.Fatal(err)
			}
			module, err := unpackModule(raw)
			if err != nil {
				t.Fatal(err)
			}
			if len(module.manifest.Hosts) != 1 || module.manifest.Hosts[0] != "api.example.net" {
				t.Fatalf("hosts = %v", module.manifest.Hosts)
			}
			_, code, err := modulePackageFiles(raw)
			if err != nil {
				t.Fatal(err)
			}
			if !strings.Contains(string(code), "api.example.net/api.php/provide/vod/") {
				t.Fatal("converted main.js does not embed cms api")
			}
		})
	}
}

func TestConvertTVBoxSubscription(t *testing.T) {
	subscription := `{
  // 订阅注释与尾随逗号应被容忍
  "sites": [
    {"key": "js1", "name": "JS站", "type": 3, "api": "https://example.net/spider.js"},
    {"key": "cms1", "name": "🎬采集一", "type": 1, "api": "https://one.example.net/api.php/provide/vod/", "ext": "电影$1#剧集$2"},
    {"key": "cms2", "name": "采集二", "type": 0, "api": "https://two.example.net/api.php/provide/vod/"},
    {"key": "cms2dup", "name": "采集二重复", "type": 1, "api": "https://two.example.net/api.php/provide/vod/"},
  ],
}`
	packages, err := convertSourcePackages([]byte(subscription), "https://example.net/sub.json")
	if err != nil {
		t.Fatal(err)
	}
	// 两个 CMS 站点各一个模块（重复接口去重），JS 站不转换。
	if len(packages) != 2 {
		t.Fatalf("packages = %d, want 2", len(packages))
	}
	names := []string{}
	for index, raw := range packages {
		module, err := unpackModule(raw)
		if err != nil {
			t.Fatal(err)
		}
		names = append(names, module.manifest.Name)
		if !strings.Contains(module.manifest.Description, "全部安装") {
			t.Fatalf("description does not note batch install: %q", module.manifest.Description)
		}
		_, code, err := modulePackageFiles(raw)
		if err != nil {
			t.Fatal(err)
		}
		host := []string{"one.example.net", "two.example.net"}[index]
		if !strings.Contains(string(code), host) {
			t.Fatalf("package %d does not embed %s", index, host)
		}
		if index == 0 && !strings.Contains(string(code), `"电影"`) {
			t.Fatal("converted module should embed ext categories")
		}
		// XML（type 0）与 JSON（type 1）共用同一适配层。
		if !strings.Contains(string(code), "__cmsParseXML") {
			t.Fatal("converted module missing cms xml parser")
		}
	}
	if names[0] != "采集一" || names[1] != "采集二" {
		t.Fatalf("names = %v", names)
	}
}

func TestPrepareCMSSubscriptionBatch(t *testing.T) {
	engine := &nativeEngine{downloader: &Downloader{cfg: Config{dataDir: t.TempDir()}}, cacheDirectory: t.TempDir()}
	file := filepath.Join(t.TempDir(), "sub.json")
	subscription := `{"sites":[` +
		`{"key":"a","name":"采集甲","type":1,"api":"https://a.example.net/api.php/provide/vod/"},` +
		`{"key":"b","name":"采集乙","type":0,"api":"https://b.example.net/api.php/provide/vod/"}]}`
	if err := os.WriteFile(file, []byte(subscription), 0o600); err != nil {
		t.Fatal(err)
	}
	info, err := engine.prepareModule(context.Background(), file, "", "", false)
	if err != nil {
		t.Fatal(err)
	}
	if len(info.Batch) != 2 {
		t.Fatalf("batch = %+v", info.Batch)
	}
	for _, entry := range info.Batch {
		if entry.Token == "" {
			t.Fatalf("batch entry missing token: %+v", entry)
		}
		t.Cleanup(func() { _, _ = engine.uninstallModule(entry.ID) })
		result, err := engine.installModule(entry.Token)
		if err != nil || result["source"] != entry.ID || !nativeSourceAvailable(entry.ID) {
			t.Fatalf("install %s = %v, %v", entry.ID, result, err)
		}
	}
}

func TestConvertPythonAndRejectsUnknown(t *testing.T) {
	python := "from base.spider import Spider\n\nclass Spider(Spider):\n    def homeContent(self, filter):\n        return {}\n"
	converted, err := convertSourcePackage([]byte(python), "spider.py")
	if err != nil {
		t.Fatalf("python convert error = %v", err)
	}
	if _, err := unpackModule(converted); err != nil {
		t.Fatalf("python module invalid: %v", err)
	}
	if _, err := convertSourcePackage([]byte("hello world"), "note.txt"); err == nil ||
		!strings.Contains(err.Error(), "无法识别的源格式") {
		t.Fatalf("unknown error = %v", err)
	}
}

func TestPrepareAndInstallConvertedSpider(t *testing.T) {
	engine := &nativeEngine{downloader: &Downloader{cfg: Config{dataDir: t.TempDir()}}, cacheDirectory: t.TempDir()}
	file := filepath.Join(t.TempDir(), "example.js")
	if err := os.WriteFile(file, []byte(testSpiderSource), 0o600); err != nil {
		t.Fatal(err)
	}
	info, err := engine.prepareModule(context.Background(), file, "", "", false)
	if err != nil {
		t.Fatal(err)
	}
	if info.Name != "示例影视" || info.Token == "" || info.DynamicHosts == nil {
		t.Fatalf("prepare = %+v", info)
	}
	t.Cleanup(func() {
		_, _ = engine.uninstallModule(info.ID)
	})
	result, err := engine.installModule(info.Token)
	if err != nil || result["source"] != info.ID || !nativeSourceAvailable(info.ID) {
		t.Fatalf("install = %v, %v", result, err)
	}
	if _, err := os.Stat(filepath.Join(engine.downloader.moduleRoot(), info.ID, moduleEntry)); err != nil {
		t.Fatal(err)
	}
}
