package core

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"os/exec"
	"reflect"
	"strings"
	"testing"

	"github.com/dop251/goja"
)

const pyTestSource = `# -*- coding: utf-8 -*-
import json
try:
    from base.spider import Spider
except Exception:
    class Spider(object):
        pass

class Spider(Spider):
    def getName(self):
        return "测试PY源"
    def init(self, extend=""):
        self.extend = extend
        self.calls = 0
    def homeContent(self, filter=False):
        return {"class": [{"type_id": "mo|vie", "type_name": "电影"}],
                "list": [{"vod_id": "1", "vod_name": "首页片",
                          "vod_pic": "https://img.example.net/a.jpg",
                          "vod_remarks": "更新至第2集"}]}
    def homeVideoContent(self):
        return {"list": []}
    def categoryContent(self, tid, pg, filter=False, extend=None):
        self.calls += 1
        return {"page": int(pg), "pagecount": 2,
                "list": [{"vod_id": tid + "-" + str(pg),
                          "vod_name": "分类片" + str(self.calls),
                          "vod_pic": "https://img.example.net/b.jpg"}]}
    def detailContent(self, ids):
        return {"list": [{"vod_id": ids[0], "vod_name": "详情片",
                          "vod_pic": "https://img.example.net/c.jpg",
                          "vod_content": "简介",
                          "vod_play_from": "线路A$$$线路B",
                          "vod_play_url": "第1集$ep1#第2集$ep2$$$正片$https://cdn.example.net/x"}]}
    def searchContent(self, key, quick, pg="1"):
        return {"pagecount": 1,
                "list": [{"vod_id": "s1", "vod_name": key + "结果"}]}
    def playerContent(self, flag, id, vipFlags=None):
        return {"parse": 0, "url": "https://cdn.example.net/" + id + ".m3u8",
                "header": {"Referer": "https://www.example.net/",
                           "User-Agent": "TestUA"}}
`

func TestConvertPythonSource(t *testing.T) {
	manifest, code, ok, err := convertPythonSource([]byte(pyTestSource))
	if !ok || err != nil {
		t.Fatalf("convert ok=%v err=%v", ok, err)
	}
	module, err := parseModule(manifest, code)
	if err != nil {
		t.Fatalf("generated module does not parse: %v", err)
	}
	if module.manifest.Name != "测试PY源" {
		t.Fatalf("name = %q", module.manifest.Name)
	}
	if !strings.HasPrefix(module.manifest.ID, "py") || len(module.manifest.ID) != 14 {
		t.Fatalf("id = %q", module.manifest.ID)
	}
	if !module.capabilities[reflect.TypeFor[Searcher]()] {
		t.Fatal("search capability missing")
	}
	// 同一份代码重复转换 id 稳定（重装覆盖同一模块）。
	manifest2, _, ok2, err2 := convertPythonSource([]byte(pyTestSource))
	if !ok2 || err2 != nil || string(manifest2) != string(manifest) {
		t.Fatal("conversion is not deterministic")
	}
	if !strings.Contains(string(code), "PY 运行时未内置") {
		t.Fatal("generated JS lacks unavailable message")
	}
}

func TestConvertPythonSourceRejectsNonPython(t *testing.T) {
	for _, raw := range []string{
		`{"id":"cms","api":"https://example.net/api.php"}`,
		"module.exports = { categories() { return []; } };",
		"PK\x03\x04zip-bytes",
		"print('hello')\n",
		"",
	} {
		if _, _, ok, err := convertPythonSource([]byte(raw)); ok || err != nil {
			t.Fatalf("raw %q: ok=%v err=%v, want not-py", raw, ok, err)
		}
	}
	// import 了 base.spider 却没有 Spider 类：是 PY 源但报错。
	_, _, ok, err := convertPythonSource([]byte(
		"from base.spider import Spider\n\ndef helper():\n    pass\n"))
	if !ok || err == nil {
		t.Fatalf("broken py source: ok=%v err=%v", ok, err)
	}
}

func TestPythonSourceNameFallback(t *testing.T) {
	source := "from base.spider import Spider\nclass Spider(Spider):\n    def homeContent(self, filter=False):\n        return {}\n"
	manifest, _, ok, err := convertPythonSource([]byte(source))
	if !ok || err != nil {
		t.Fatalf("ok=%v err=%v", ok, err)
	}
	var parsed ModuleManifest
	if err := json.Unmarshal(manifest, &parsed); err != nil {
		t.Fatal(err)
	}
	if parsed.Name == "" || strings.HasPrefix(parsed.Name, "Python 源 ") {
		t.Fatalf("fallback name = %q", parsed.Name)
	}
}

// host.pyCall 已接线：有 Python 运行时时入口真跑；没有时
// 报明确的运行时错误而不是静默空结果。
func TestPythonModulePlaceholderError(t *testing.T) {
	manifest, code, ok, err := convertPythonSource([]byte(pyTestSource))
	if !ok || err != nil {
		t.Fatalf("ok=%v err=%v", ok, err)
	}
	module, err := parseModule(manifest, code)
	if err != nil {
		t.Fatal(err)
	}
	p := module.provider(&moduleTestHost{state: map[string][]byte{}})
	categories, err := p.Categories(context.Background(), false)
	if _, lookErr := exec.LookPath("python3"); lookErr == nil {
		if err != nil || len(categories) != 1 || categories[0].Name != "电影" {
			t.Fatalf("categories = %v err = %v", categories, err)
		}
		return
	}
	if err == nil || !strings.Contains(err.Error(), "Python") {
		t.Fatalf("categories err = %v", err)
	}
}

// 用假 host.pyCall 验证生成 JS 的 TVBox -> guo 字段映射。
func TestPythonModuleJSMapping(t *testing.T) {
	_, code, ok, err := convertPythonSource([]byte(pyTestSource))
	if !ok || err != nil {
		t.Fatalf("ok=%v err=%v", ok, err)
	}
	vm := goja.New()
	host := vm.NewObject()
	_ = host.Set("source", "pytest")
	_ = host.Set("dramaId", func(sourceID string) string {
		return ProviderDramaID("pytest", sourceID)
	})
	_ = host.Set("chapterId", func(sourceID, key string) string {
		return ProviderChapterID("pytest", sourceID, key)
	})
	_ = host.Set("utf8Encode", func(text string) goja.Value {
		array, _ := vm.New(vm.Get("Uint8Array"),
			vm.ToValue(vm.NewArrayBuffer([]byte(text))))
		return array
	})
	_ = host.Set("utf8Decode", func(data goja.Value) string {
		var raw []byte
		_ = vm.ExportTo(data, &raw)
		return string(raw)
	})
	_ = host.Set("base64Encode", func(data goja.Value) string {
		var raw []byte
		_ = vm.ExportTo(data, &raw)
		return base64.StdEncoding.EncodeToString(raw)
	})
	_ = host.Set("base64Decode", func(text string) goja.Value {
		raw, _ := base64.StdEncoding.DecodeString(text)
		array, _ := vm.New(vm.Get("Uint8Array"),
			vm.ToValue(vm.NewArrayBuffer(raw)))
		return array
	})
	_ = host.Set("pyCall", func(request string) (string, error) {
		var parsed pyCallRequest
		if err := json.Unmarshal([]byte(request), &parsed); err != nil {
			return "", err
		}
		// 直接走真实桌面运行时（无 python3 时跳过本测试）。
		return pyHostCall(context.Background(), "pytest", request)
	})
	if _, err := exec.LookPath("python3"); err != nil {
		t.Skip("no python3 on this machine")
	}
	moduleObj, exports := vm.NewObject(), vm.NewObject()
	_ = moduleObj.Set("exports", exports)
	wrapper, err := vm.RunString(
		"(function(module, exports, host) {" + string(code) + "\n})")
	if err != nil {
		t.Fatal(err)
	}
	load, _ := goja.AssertFunction(wrapper)
	if _, err := load(goja.Undefined(), moduleObj, exports, host); err != nil {
		t.Fatal(err)
	}
	exports = moduleObj.Get("exports").ToObject(vm)
	call := func(name string, args ...any) goja.Value {
		fn, _ := goja.AssertFunction(exports.Get(name))
		values := make([]goja.Value, len(args))
		for i, arg := range args {
			values[i] = vm.ToValue(arg)
		}
		result, err := fn(exports, values...)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		return result
	}

	categories := call("categories").Export().([]any)
	if len(categories) != 1 || categories[0].(map[string]any)["id"] != "mo%7Cvie" {
		t.Fatalf("categories = %v", categories)
	}
	page := call("catalogPage", 1, "mo%7Cvie").Export().(map[string]any)
	items := page["items"].([]any)
	if len(items) != 1 || items[0].(map[string]any)["id"] != "pytest:mo|vie-1" || page["hasMore"] != true {
		t.Fatalf("catalogPage = %v", page)
	}
	detail := call("detail", "42").Export().(map[string]any)
	chapters := detail["chapters"].([]any)
	if len(chapters) != 2 || chapters[0].(map[string]any)["title"] != "第1集" {
		t.Fatalf("detail chapters = %v", chapters)
	}
	lines := detail["lines"].([]any)
	if len(lines) != 2 ||
		lines[0].(map[string]any)["name"] != "线路A" ||
		lines[1].(map[string]any)["name"] != "线路B" ||
		len(lines[1].(map[string]any)["chapters"].([]any)) != 1 {
		t.Fatalf("detail lines = %v", lines)
	}
	media := call("resolveMedia", map[string]any{
		"chapter": map[string]any{"id": chapters[1].(map[string]any)["id"]},
	}).Export().(map[string]any)
	if media["url"] != "https://cdn.example.net/ep2.m3u8" ||
		media["name"] != "线路A" ||
		media["referer"] != "https://www.example.net/" {
		t.Fatalf("resolveMedia = %v", media)
	}
	search := call("search", 1, "关键词").Export().(map[string]any)
	if found := search["items"].([]any); len(found) != 1 ||
		found[0].(map[string]any)["title"] != "关键词结果" {
		t.Fatalf("search = %v", search)
	}
}

// 桌面子进程运行时：状态保留（calls 递增）、垫片可用、源异常
// 不杀进程。无 python3 的机器跳过。
func TestPythonDesktopRuntime(t *testing.T) {
	if _, err := exec.LookPath("python3"); err != nil {
		t.Skip("no python3 on this machine")
	}
	request := func(method string, args string) string {
		payload, _ := json.Marshal(map[string]any{
			"code":   base64.StdEncoding.EncodeToString([]byte(pyTestSource)),
			"extend": "",
			"method": method,
			"args":   json.RawMessage(args),
		})
		return string(payload)
	}
	raw, err := pyHostCall(context.Background(), "pyruntime-test",
		request("categoryContent", `["movie","1",false,{}]`))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(raw, "分类片1") {
		t.Fatalf("first call = %s", raw)
	}
	raw, err = pyHostCall(context.Background(), "pyruntime-test",
		request("categoryContent", `["movie","1",false,{}]`))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(raw, "分类片2") {
		t.Fatalf("state not preserved across calls: %s", raw)
	}
	if _, err := pyHostCall(context.Background(), "pyruntime-test",
		request("playerContent", `["线路A","ep9",[]]`)); err != nil {
		t.Fatal(err)
	}
}
