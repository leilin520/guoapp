package core

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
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
		"JAR站", "XBPQ", "https://example.net/spider.jar", "", "{}", "XBPQKey", -1, 1)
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
		!strings.Contains(string(code), "XBPQ") ||
		!strings.Contains(string(code), "XBPQKey") {
		t.Fatal("generated JS missing jarCall wiring")
	}
	// filterable=1 的站点也不下传筛选开关：本层不展示筛选，
	// Amns 系 homeContent(true) 拉筛选接口空响应会整源失败，
	// 且须与 Go 预取/home 快捷键的 false 参数一致才命中缓存。
	if !strings.Contains(string(code), `jarCall("homeContent", [false]`) ||
		!strings.Contains(string(code), `"categoryContent", [tid, String(page), false, {}]`) {
		t.Fatal("generated JS must pass filter=false to home/category")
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
			{"key":"c","name":"丙站","type":1,"api":"https://cms.example.net/api.php/provide/vod/"},
			{"key":"a2","name":"甲站二","type":3,"api":"csp_Foo","ext":"token"}
		]
	}`
	entries, _, err := convertSourcePackagesDetailedFull(
		[]byte(config), "https://config.example.net/index.json", "")
	if err != nil {
		t.Fatal(err)
	}
	// 同 jar/同类/同 ext 不同 key 是两个站，不得去重吞掉。
	if len(entries) != 4 {
		t.Fatalf("entries = %d, want 4", len(entries))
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

	if entries[3].pkg == nil {
		t.Fatalf("same class/ext different key dropped: %q", entries[3].skipped)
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


// jarFakeHost 是可计数的假宿主：homeContent 带一个分类，
// 其余方法返回空列表；block 非空时 categoryContent 等它关闭。
type jarFakeHost struct {
	mu     sync.Mutex
	counts map[string]int
	home   string
	block  chan struct{}
}

func (fake *jarFakeHost) call(payload string) (string, error) {
	var request jarCallRequest
	if err := json.Unmarshal([]byte(payload), &request); err != nil {
		return "", err
	}
	fake.mu.Lock()
	fake.counts[request.Method]++
	block := fake.block
	home := fake.home
	fake.mu.Unlock()
	if request.Method == "categoryContent" && block != nil {
		<-block
	}
	switch request.Method {
	case "homeContent":
		if home != "" {
			return home, nil
		}
		return `{"class":[{"type_id":"1","type_name":"电影"}],"list":[]}`, nil
	case "searchContent":
		return `{"list":[{"vod_id":"` + strings.Repeat("x", jarMaxResultBytes) + `"}]}`, nil
	default:
		return `{"list":[]}`, nil
	}
}

func (fake *jarFakeHost) count(method string) int {
	fake.mu.Lock()
	defer fake.mu.Unlock()
	return fake.counts[method]
}

func installJarFake(t *testing.T, fake *jarFakeHost) {
	t.Helper()
	originalSupported := jarRuntimeSupported
	originalFn := jarRuntimeCallFn
	jarRuntimeSupported = true
	jarRuntimeCallFn = fake.call
	jarCacheState.Lock()
	jarCacheState.entries = map[string]jarCacheEntry{}
	jarCacheState.flights = map[string]*jarFlight{}
	jarCacheState.bytes = 0
	jarCacheState.Unlock()
	t.Cleanup(func() {
		jarRuntimeSupported = originalSupported
		jarRuntimeCallFn = originalFn
	})
}

func jarTestCall(t *testing.T, moduleID, method, args string) string {
	t.Helper()
	raw, err := jarHostCall(context.Background(), moduleID,
		`{"jar":"https://example.net/s.jar","className":"Foo","method":"`+
			method+`","args":`+args+`}`)
	if err != nil {
		t.Fatalf("%s: %v", method, err)
	}
	return raw
}

// home 缓存 + 首分类预取：打开源后 categoryContent 已被后台
// 预取，用户 catalogPage 命中缓存不再执行爬虫；home 重复
// 调用也命中 Go 层缓存（跨 JS 实例）。
func TestJarHomeCacheAndPrefetch(t *testing.T) {
	fake := &jarFakeHost{counts: map[string]int{}}
	installJarFake(t, fake)
	jarTestCall(t, "jar-cache", "homeContent", `[false]`)
	deadline := time.Now().Add(5 * time.Second)
	for fake.count("categoryContent") == 0 && time.Now().Before(deadline) {
		time.Sleep(5 * time.Millisecond)
	}
	if fake.count("categoryContent") != 1 {
		t.Fatalf("prefetch category count = %d, want 1", fake.count("categoryContent"))
	}
	// 等预取落缓存后用户调用应命中，不再执行。
	deadline = time.Now().Add(5 * time.Second)
	for {
		jarTestCall(t, "jar-cache", "categoryContent", `["1","1",false,{}]`)
		if fake.count("categoryContent") == 1 || time.Now().After(deadline) {
			break
		}
		time.Sleep(5 * time.Millisecond)
	}
	if fake.count("categoryContent") != 1 {
		t.Fatalf("category executed %d times, want 1 (prefetch+cache)", fake.count("categoryContent"))
	}
	jarTestCall(t, "jar-cache", "homeContent", `[false]`)
	if fake.count("homeContent") != 1 {
		t.Fatalf("home executed %d times, want 1 (cache)", fake.count("homeContent"))
	}
	// 第 2 页不缓存，每次执行。
	jarTestCall(t, "jar-cache", "categoryContent", `["1","2",false,{}]`)
	jarTestCall(t, "jar-cache", "categoryContent", `["1","2",false,{}]`)
	if fake.count("categoryContent") != 3 {
		t.Fatalf("page2 category count = %d, want 3", fake.count("categoryContent"))
	}
}

// 同键并发单飞：4 路 categoryContent 第 1 页只执行一次。
func TestJarSingleflight(t *testing.T) {
	fake := &jarFakeHost{counts: map[string]int{}, block: make(chan struct{})}
	installJarFake(t, fake)
	var group sync.WaitGroup
	for range 4 {
		group.Add(1)
		go func() {
			defer group.Done()
			_, _ = jarHostCall(context.Background(), "jar-flight",
				`{"jar":"https://example.net/s.jar","className":"Foo","method":"categoryContent","args":["1","1",false,{}]}`)
		}()
	}
	time.Sleep(100 * time.Millisecond)
	close(fake.block)
	group.Wait()
	if fake.count("categoryContent") != 1 {
		t.Fatalf("singleflight executed %d times, want 1", fake.count("categoryContent"))
	}
}

// fresh 刷新绕过 home 缓存并失效该模块分类缓存；
// 超大结果被拒（防内存尖峰）。
func TestJarFreshInvalidatesAndOversize(t *testing.T) {
	fake := &jarFakeHost{counts: map[string]int{}, home: `{"class":[],"list":[]}`}
	installJarFake(t, fake)
	jarTestCall(t, "jar-fresh", "homeContent", `[false]`)
	jarTestCall(t, "jar-fresh", "categoryContent", `["1","1",false,{}]`)
	jarTestCall(t, "jar-fresh", "categoryContent", `["1","1",false,{}]`)
	if fake.count("categoryContent") != 1 {
		t.Fatalf("category count = %d, want 1 (cache)", fake.count("categoryContent"))
	}
	if _, err := jarHostCall(context.Background(), "jar-fresh",
		`{"jar":"https://example.net/s.jar","className":"Foo","method":"homeContent","args":[false],"fresh":true}`); err != nil {
		t.Fatal(err)
	}
	if fake.count("homeContent") != 2 {
		t.Fatalf("fresh home count = %d, want 2", fake.count("homeContent"))
	}
	jarTestCall(t, "jar-fresh", "categoryContent", `["1","1",false,{}]`)
	if fake.count("categoryContent") != 2 {
		t.Fatalf("category after fresh = %d, want 2 (invalidated)", fake.count("categoryContent"))
	}
	if _, err := jarHostCall(context.Background(), "jar-fresh",
		`{"jar":"https://example.net/s.jar","className":"Foo","method":"searchContent","args":["x",false,"1"]}`); err == nil ||
		!strings.Contains(err.Error(), "过大") {
		t.Fatalf("oversize err = %v", err)
	}
}
