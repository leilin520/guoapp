package core

import (
	"context"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestParseSpiderJarField(t *testing.T) {
	md5 := "0123456789abcdef0123456789abcdef"
	address, sum := parseSpiderJarField(
		"https://example.net/spider.jar;md5;"+md5, "https://config.example.net/index.json")
	if address != "https://example.net/spider.jar" || sum != md5 {
		t.Fatalf("parse = %q %q", address, sum)
	}
	// 相对地址按配置地址补全；坏 md5 忽略不阻断。
	address, sum = parseSpiderJarField("./spider.jar;md5;abc",
		"https://config.example.net/tvbox/index.json")
	if address != "https://config.example.net/tvbox/spider.jar" || sum != "" {
		t.Fatalf("relative parse = %q %q", address, sum)
	}
	// 本地/内网/非 http 一律拒绝。
	for _, value := range []string{
		"http://127.0.0.1:9978/spider.jar",
		"file:///sdcard/spider.jar",
		"clan://spider.jar",
		"",
	} {
		if address, _ := parseSpiderJarField(value, "https://config.example.net/index.json"); address != "" {
			t.Fatalf("parse %q = %q, want empty", value, address)
		}
	}
}

func TestJarClassName(t *testing.T) {
	if jarClassName("csp_XBPQ") != "XBPQ" {
		t.Fatal("csp_ prefix not stripped")
	}
	if jarClassName("https://example.net/spider.js") != "" {
		t.Fatal("url should not be a class name")
	}
	if jarClassName("com.example.Spider") != "com.example.Spider" {
		t.Fatal("fqcn should pass through")
	}
}

func TestConvertJarSite(t *testing.T) {
	manifest, code, err := convertJarSite(
		"JAR站", "XBPQ", "https://example.net/spider.jar", "", "{}", -1)
	if err != nil {
		t.Fatal(err)
	}
	module, err := parseModule(manifest, code)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasPrefix(module.manifest.ID, "jar") ||
		module.manifest.ConvertedFrom != "tvbox" {
		t.Fatalf("manifest = %+v", module.manifest)
	}
	if !strings.Contains(string(code), "host.jarCall") ||
		!strings.Contains(string(code), "XBPQ") {
		t.Fatal("generated JS missing jarCall wiring")
	}
}

// 安卓分支（jarRuntimeSupported 打开）：配置 spider 给 jar 地址
// 时 csp 站点直接成包；没给地址时标注缺少；站点 jar 字段优先。
func TestConvertTVBoxJarSitesAndroid(t *testing.T) {
	original := jarRuntimeSupported
	jarRuntimeSupported = true
	defer func() { jarRuntimeSupported = original }()

	config := `{
		"spider": "https://example.net/spider.jar;md5;0123456789abcdef0123456789abcdef",
		"sites": [
			{"key":"a","name":"甲站","type":3,"api":"csp_Foo","ext":"token"},
			{"key":"b","name":"乙站","type":3,"api":"csp_Bar","jar":"https://other.example.net/b.jar"},
			{"key":"c","name":"丙站","type":1,"api":"https://cms.example.net/api.php/provide/vod/"}
		]
	}`
	entries, _, err := convertSourcePackagesDetailedFull(
		[]byte(config), "https://config.example.net/index.json", "")
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 3 {
		t.Fatalf("entries = %d, want 3", len(entries))
	}
	for index, wantClass := range []string{"Foo", "Bar"} {
		if entries[index].pkg == nil {
			t.Fatalf("entry %d should be jar package, skipped=%q", index, entries[index].skipped)
		}
		module, err := unpackModule(entries[index].pkg)
		if err != nil {
			t.Fatal(err)
		}
		if module.manifest.ConvertedFrom != "tvbox" ||
			!strings.Contains(module.manifest.Description, "csp_"+wantClass) {
			t.Fatalf("entry %d manifest = %+v", index, module.manifest)
		}
	}
	// TVBox 导入的 CMS 也带 tvbox 标记（TVBOX 分类）。
	cmsModule, err := unpackModule(entries[2].pkg)
	if err != nil {
		t.Fatal(err)
	}
	if cmsModule.manifest.ConvertedFrom != "tvbox" {
		t.Fatalf("cms convertedFrom = %q", cmsModule.manifest.ConvertedFrom)
	}

	// 没给 spider/jar 地址：标注缺少，不成包。
	noJar := `{"sites":[{"key":"a","name":"甲站","type":3,"api":"csp_Foo"}]}`
	entries, err = convertSourcePackagesDetailed(
		[]byte(noJar), "https://config.example.net/index.json", "")
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 1 || entries[0].pkg != nil ||
		!strings.Contains(entries[0].skipped, "缺少可用的 spider jar 地址") {
		t.Fatalf("entries = %+v", entries)
	}
}

func TestJarHostCallValidation(t *testing.T) {
	if _, err := jarHostCall(context.Background(), "jar-test",
		`{"jar":"https://example.net/s.jar","className":"Foo","method":"evil","args":[]}`); err == nil {
		t.Fatal("unknown method should fail")
	}
	if _, err := jarHostCall(context.Background(), "jar-test",
		`{"jar":"http://127.0.0.1/s.jar","className":"Foo","method":"homeContent","args":[false]}`); err == nil {
		t.Fatal("local jar address should fail")
	}
	if !jarRuntimeSupported {
		_, err := jarHostCall(context.Background(), "jar-test",
			`{"jar":"https://example.net/s.jar","className":"Foo","method":"homeContent","args":[false]}`)
		if err == nil || !strings.Contains(err.Error(), "仅安卓版支持") {
			t.Fatalf("non-android jarCall err = %v", err)
		}
	}
}

func TestJarHostHTTPEndpoint(t *testing.T) {
	// 只收回环端点。
	if err := setJarHostEndpoint("http://192.168.1.2:9000", "tok"); err == nil {
		t.Fatal("non-loopback endpoint should fail")
	}
	var gotToken, gotBody string
	server := httptest.NewServer(http.HandlerFunc(
		func(w http.ResponseWriter, r *http.Request) {
			gotToken = r.Header.Get("X-Jar-Token")
			body, _ := io.ReadAll(r.Body)
			gotBody = string(body)
			_, _ = w.Write([]byte(`{"class":[]}`))
		}))
	defer server.Close()
	if err := setJarHostEndpoint(server.URL, "secret"); err != nil {
		t.Fatal(err)
	}
	raw, err := jarHTTPCall(`{"method":"homeContent"}`)
	if err != nil || raw != `{"class":[]}` {
		t.Fatalf("jarHTTPCall = %q, %v", raw, err)
	}
	if gotToken != "secret" || gotBody != `{"method":"homeContent"}` {
		t.Fatalf("token/body = %q %q", gotToken, gotBody)
	}
	// 宿主错误前缀转 error。
	server2 := httptest.NewServer(http.HandlerFunc(
		func(w http.ResponseWriter, r *http.Request) {
			_, _ = w.Write([]byte(jarErrorPrefix + "boom"))
		}))
	defer server2.Close()
	if err := setJarHostEndpoint(server2.URL, "secret"); err != nil {
		t.Fatal(err)
	}
	if _, err := jarHTTPCall(`{}`); err == nil || err.Error() != "boom" {
		t.Fatalf("error prefix err = %v", err)
	}
}
