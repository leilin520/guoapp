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

// 函数式 rule（黄果短剧形态）：var rule + title/host/url/class_name/
// class_url + home/category/detail/play/search 函数，没有一级/二级。
func TestConvertFunctionRuleSource(t *testing.T) {
	source := `var rule = {
  title: "函数站",
  host: "https://func.example.org",
  url: "/fyclass/fypage/",
  class_name: "短剧&漫剧",
  class_url: "duanju&manju",
  getHost: function() { return rule.host; },
  home: function() {
    return { class: [{ type_id: "duanju", type_name: "短剧" }, { type_id: "manju", type_name: "漫剧" }],
      list: [{ vod_id: "1", vod_name: "首页剧", vod_pic: "https://img.example.org/1.jpg" }] };
  },
  category: function(tid, pg) {
    return { page: pg, pagecount: 5, list: [
      { vod_id: tid + "-" + pg, vod_name: "分类剧", vod_pic: "/cover.jpg", vod_remarks: "全2集" }] };
  },
  detail: function(vid) {
    return { code: 1, list: [{ vod_id: vid, vod_name: "分类剧", vod_pic: "/cover.jpg",
      vod_play_from: "函数站", vod_play_url: "第1集$https://func.example.org/video/1/#第2集$https://func.example.org/video/1/ep-2/" }] };
  },
  play: function(flag, id, flags) {
    return { parse: 0, url: "https://media.example.org/" + flag + ".m3u8",
      headers: { "Referer": "https://func.example.org/" } };
  },
  search: function(wd, quick, pg) {
    return { code: 1, list: [{ vod_id: "9", vod_name: wd, vod_pic: "/s.jpg" }] };
  }
};`
	raw, err := convertSourcePackage([]byte(source), "web.js")
	if err != nil {
		t.Fatal(err)
	}
	module, err := unpackModule(raw)
	if err != nil {
		t.Fatal(err)
	}
	if module.manifest.Name != "函数站" || !strings.HasPrefix(module.manifest.ID, "rule-") {
		t.Fatalf("manifest = %+v", module.manifest)
	}
	if len(module.manifest.Capabilities) != 1 || module.manifest.Capabilities[0] != "search" {
		t.Fatalf("capabilities = %v, want [search]", module.manifest.Capabilities)
	}
	p := module.provider(&moduleTestHost{state: map[string][]byte{}})
	ctx := context.Background()
	categories, err := p.Categories(ctx, false)
	if err != nil || len(categories) != 2 || categories[0].ID != "duanju" || categories[1].Name != "漫剧" {
		t.Fatalf("categories = %v, %v", categories, err)
	}
	dramas, more, err := p.CatalogPage(ctx, 1, "manju")
	if err != nil || !more || len(dramas) != 1 || dramas[0].SourceID != "manju-1" {
		t.Fatalf("catalog = %+v, more %v, %v", dramas, more, err)
	}
	if cover := NativeNormalize(dramas[0]).Cover; cover != "https://func.example.org/cover.jpg" {
		t.Fatalf("cover = %q", cover)
	}
	drama, chapters, err := p.Detail(ctx, "manju-1")
	if err != nil || drama.Title != "分类剧" || len(chapters) != 2 {
		t.Fatalf("detail = %+v, %d chapters, %v", drama, len(chapters), err)
	}
	media, err := p.ResolveMedia(ctx, Task{DramaID: dramas[0].ID, Chapter: chapters[1]})
	if err != nil || media.URL != "https://media.example.org/函数站.m3u8" || media.Referer != "https://func.example.org/" {
		t.Fatalf("media = %+v, %v", media, err)
	}
	searcher, ok := providerAs[Searcher](p)
	if !ok {
		t.Fatal("search capability missing")
	}
	found, _, err := searcher.Search(ctx, 1, "关键词")
	if err != nil || len(found) != 1 || found[0].Title != "关键词" {
		t.Fatalf("search = %+v, %v", found, err)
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

// 函数体里的 name: "正片" 是剧集名，不能误抓成源名（myzys.js）；
// 注释头无有效名时回落文件名，与插件版一致。
func TestExtractJSNameIgnoresEpisodeName(t *testing.T) {
	source := "/*\n * Gnoix JS 爬虫源 —— 梦影资源社\n * 站点：https://myzys.cc\n */\n" +
		" * 播放直连：页面里的视频地址本身就是直链。\n */\n" +
		"var HOST = \"https://myzys.cc\";\n" +
		"function detail() { return { eps: [{ name: \"正片\", url: \"https://myzys.cc/1.m3u8\" }] }; }\n" +
		"var spider = { home: function() { return {}; } };"
	if name := extractJSName(source, "myzys.js", convertedKindSpider); name != "myzys" {
		t.Fatalf("name = %q, want myzys", name)
	}
	if !placeholderModuleName.MatchString("正片") {
		t.Fatal("正片 should be treated as placeholder for backfill")
	}
}

// myzys.py：getName 返回 SRC_NAME 常量，源内名优先于文件名，
// 与插件版显示一致（梦影资源社），不被 myzys 文件名盖掉。
func TestPythonSourceNameResolvesGetNameConstant(t *testing.T) {
	source := "# 梦影资源社\nimport base.spider\nSRC_NAME = \"梦影资源社\"\n" +
		"class Spider(base.spider.Spider):\n    def getName(self):\n        return SRC_NAME\n" +
		"    def homeContent(self, filter):\n        return {}\n"
	if name := pythonSourceName([]byte(source), ""); name != "梦影资源社" {
		t.Fatalf("name = %q, want 梦影资源社", name)
	}
	entries, _, err := convertSourcePackagesDetailedFull([]byte(source), "myzys.py", "")
	if err != nil || len(entries) != 1 {
		t.Fatalf("convert = %v, %v", entries, err)
	}
	module, err := unpackModule(entries[0].pkg)
	if err != nil || module.manifest.Name != "梦影资源社" {
		t.Fatalf("converted name = %+v, %v", module, err)
	}
}
