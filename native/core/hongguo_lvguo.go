//go:build lvguo

package core

/*
#include <stdlib.h>

char *lvguo_init(const char *config_json);
char *lvguo_call(const char *action, const char *params_json);
char *lvguo_start_http(const char *bind_addr, const char *static_dir, const char *caps_json);
void lvguo_media_revive(void);
void lvguo_free(char *ptr);
*/
import "C"

import (
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"runtime"
	"sync"
	"sync/atomic"
	"unsafe"
)

// lvguo-core（GPL-3.0）C ABI 桥：CI 里 scripts/build_lvguo.py
// 编译 Rust 静态库，构建脚本以 -tags lvguo + CGO_LDFLAGS
// 链接进来。初始化只做一次，调用由 hongguoCoreMu 串行化。

var (
	lvguoInitOnce sync.Once
	lvguoInitErr  error
	lvguoReady    atomic.Bool
)

func lvguoCall(dataDir, action string, params map[string]any) (any, error) {
	lvguoInitOnce.Do(func() { lvguoInitErr = lvguoInit(dataDir) })
	if lvguoInitErr != nil {
		return nil, lvguoInitErr
	}
	rawParams, err := json.Marshal(params)
	if err != nil {
		return nil, err
	}
	cAction := C.CString(action)
	defer C.free(unsafe.Pointer(cAction))
	cParams := C.CString(string(rawParams))
	defer C.free(unsafe.Pointer(cParams))
	return lvguoParse(C.lvguo_call(cAction, cParams))
}

func lvguoInit(dataDir string) error {
	directory := filepath.Join(dataDir, "hongguo-core")
	if dataDir == "" {
		cache, err := os.UserCacheDir()
		if err != nil {
			return err
		}
		directory = filepath.Join(cache, "yingguo-hongguo-core")
	}
	if err := os.MkdirAll(directory, 0o700); err != nil {
		return err
	}
	hostKind := runtime.GOOS
	config, _ := json.Marshal(map[string]any{
		"dataDir":    directory,
		"hostKind":   hostKind,
		"updateMode": "disabled",
	})
	cConfig := C.CString(string(config))
	defer C.free(unsafe.Pointer(cConfig))
	if _, err := lvguoParse(C.lvguo_init(cConfig)); err != nil {
		return err
	}
	lvguoReady.Store(true)
	lvguoStartLocalAPI()
	return nil
}

// 启动核心内置 HTTP 服务（只监听 127.0.0.1，优先 8780，
// 被占用回退系统分配），与插件版一致；失败不影响红果
// 本身（走 C ABI 直调）。
func lvguoStartLocalAPI() {
	caps, _ := json.Marshal(map[string]any{"coreUpdate": false})
	cCaps := C.CString(string(caps))
	defer C.free(unsafe.Pointer(cCaps))
	cEmpty := C.CString("")
	defer C.free(unsafe.Pointer(cEmpty))
	for _, bind := range []string{"127.0.0.1:8780", "127.0.0.1:0"} {
		cBind := C.CString(bind)
		_, err := lvguoParse(C.lvguo_start_http(cBind, cEmpty, cCaps))
		C.free(unsafe.Pointer(cBind))
		if err == nil {
			return
		}
	}
}

func hongguoCoreRevive() {
	if lvguoReady.Load() {
		C.lvguo_media_revive()
	}
}

func lvguoParse(pointer *C.char) (any, error) {
	if pointer == nil {
		return nil, errors.New("红果核心返回无效数据")
	}
	defer C.lvguo_free(pointer)
	raw := C.GoString(pointer)
	var root map[string]any
	if json.Unmarshal([]byte(raw), &root) != nil {
		return nil, errors.New("红果核心返回无效数据")
	}
	if ok, _ := root["ok"].(bool); ok {
		return root["data"], nil
	}
	if message, _ := root["error"].(string); message != "" {
		return nil, errors.New(message)
	}
	return nil, errors.New("红果核心错误")
}
