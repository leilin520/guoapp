//go:build android

package core

// Android 内嵌 CPython 运行时：Chaquopy 预编译 CPython 3.11.17
// （target-3.11.17-0，Maven Central；3.12+ 已无 armeabi-v7a，
// 三 ABI 统一 3.11 与 iOS 3.13 并存，PY 源兼容性无碍）。
// scripts/build_android.py 在 CI 下载支持包并嵌入 APK：
//
//   - jniLibs/<abi>/libpython3.11.so + libssl/libcrypto/libsqlite3
//     _python.so + lib-dynload 扩展模块 .so（扩展模块打包时加
//     lib 前缀如 lib_ssl.cpython-311.so——Android 安装器只解压
//     lib/<abi>/lib<name>.so 形态条目到 nativeLibraryDir，原名
//     _ssl.cpython-311.so 不落盘，import ssl 必失败，这正是
//     1.0.9 真机「Python 引导失败」的根因；useLegacyPackaging
//     已开，解压后可直接 dlopen）；首用时在标准库 lib-dynload
//     里建去前缀符号链接指向 nativeLibraryDir，PYTHONPATH 带上
//     lib-dynload 供 import；nativeLibraryDir 里找不到扩展时
//     （旧包/未解压）兜底从 APK 的 lib/<abi>/ 条目解压到
//     lib-dynload（Chaquopy 本身也是数据目录加载扩展模块）；
//   - assets/python/stdlib.zip 纯 Python 标准库，首个 PY 调用时
//     解压到 <数据目录>/python-runtime/3.11.17-0/lib/python3.11
//     （版本目录 + 完成标记，升级换目录、旧版清理）。
//
// Go 侧 dlopen + dlsym 调 C API，不静态链接——运行时缺失/损坏
// 只影响 PY 源，不拖垮本体。接入方式与 iOS 版一致
// （module_py_runtime_ios.go）：PYTHONHOME 指向解压目录，
// PYTHONPATH 带标准库与 nativeLibraryDir（扩展模块在那里），
// Py_Initialize 后跑引导（pyBootstrapCore），再
// PyEval_SaveThread 释放 GIL，后续调用串行互斥 +
// PyGILState_Ensure/Release 成对取锁，多源靠 key 注册表隔离。
//
// 超时无法强杀（无子进程可杀），卡死的源会占住互斥、阻塞后续
// PY 调用，调用方先拿到超时错误，重启应用恢复。

/*
#define _GNU_SOURCE 1
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <dlfcn.h>
#include <unistd.h>
#include <limits.h>

typedef struct PyObject PyObject;
typedef void (*yingguo_py_void_fn)(void);
typedef int (*yingguo_py_int_fn)(void);
typedef int (*yingguo_py_run_fn)(const char *);
typedef PyObject *(*yingguo_py_import_fn)(const char *);
typedef PyObject *(*yingguo_py_module_dict_fn)(PyObject *);
typedef PyObject *(*yingguo_py_dict_get_fn)(PyObject *, const char *);
typedef int (*yingguo_py_dict_set_fn)(PyObject *, const char *, PyObject *);
typedef const char *(*yingguo_py_unicode_utf8_fn)(PyObject *);
typedef PyObject *(*yingguo_py_unicode_from_fn)(const char *);
typedef int (*yingguo_py_gil_ensure_fn)(void);
typedef void (*yingguo_py_gil_release_fn)(int);
typedef void (*yingguo_py_set_program_fn)(const wchar_t *);
typedef void *(*yingguo_py_save_thread_fn)(void);
typedef wchar_t *(*yingguo_py_decode_locale_fn)(const char *, size_t *);
typedef void (*yingguo_py_decref_fn)(PyObject *);

static char yingguo_py_error[2048];
static int yingguo_py_ready = 0;
static wchar_t *yingguo_py_program = NULL;

static yingguo_py_void_fn py_initialize_fn = NULL;
static yingguo_py_int_fn py_is_initialized_fn = NULL;
static yingguo_py_run_fn py_run_simple_string_fn = NULL;
static yingguo_py_import_fn py_import_add_module_fn = NULL;
static yingguo_py_module_dict_fn py_module_get_dict_fn = NULL;
static yingguo_py_dict_get_fn py_dict_get_item_string_fn = NULL;
static yingguo_py_dict_set_fn py_dict_set_item_string_fn = NULL;
static yingguo_py_unicode_utf8_fn py_unicode_as_utf8_fn = NULL;
static yingguo_py_unicode_from_fn py_unicode_from_string_fn = NULL;
static yingguo_py_gil_ensure_fn py_gil_state_ensure_fn = NULL;
static yingguo_py_gil_release_fn py_gil_state_release_fn = NULL;
static yingguo_py_void_fn py_err_clear_fn = NULL;
static yingguo_py_set_program_fn py_set_program_name_fn = NULL;
static yingguo_py_save_thread_fn py_eval_save_thread_fn = NULL;
static yingguo_py_decode_locale_fn py_decode_locale_fn = NULL;
static yingguo_py_decref_fn py_decref_fn = NULL;

static const char *yingguo_py_last_error(void) {
	return yingguo_py_error;
}

// 本库（libduanju_core.so）所在目录即 nativeLibraryDir，
// libpython 与扩展模块 .so 都解压在同一目录。失败返回空串。
static const char *yingguo_py_native_lib_dir(void) {
	static char dir[PATH_MAX];
	if (dir[0]) return dir;
	Dl_info info;
	if (dladdr((void *)yingguo_py_native_lib_dir, &info) &&
	    info.dli_fname) {
		strncpy(dir, info.dli_fname, sizeof(dir) - 1);
		dir[sizeof(dir) - 1] = '\0';
		char *slash = strrchr(dir, '/');
		if (slash && slash != dir) {
			*slash = '\0';
			return dir;
		}
	}
	dir[0] = '\0';
	return dir;
}

static PyObject *yingguo_py_main_dict(void) {
	PyObject *main_module = py_import_add_module_fn("__main__");
	if (!main_module) return NULL;
	return py_module_get_dict_fn(main_module);
}

// 调用方须持有 GIL；返回值 strdup，调用方 free。
static char *yingguo_py_read_global(const char *name) {
	PyObject *dict = yingguo_py_main_dict();
	if (!dict) {
		py_err_clear_fn();
		return NULL;
	}
	PyObject *value = py_dict_get_item_string_fn(dict, name);
	if (!value) {
		py_err_clear_fn();
		return NULL;
	}
	const char *utf8 = py_unicode_as_utf8_fn(value);
	if (!utf8) {
		py_err_clear_fn();
		return NULL;
	}
	return strdup(utf8);
}

static int yingguo_py_android_init(const char *bootstrap,
				   const char *python_home,
				   const char *python_path,
				   const char *native_lib_dir,
				   const char *home_dir,
				   const char *tmp_dir) {
	if (yingguo_py_ready) return 0;
	char python_binary[PATH_MAX];
	python_binary[0] = '\0';
	if (native_lib_dir && native_lib_dir[0]) {
		snprintf(python_binary, sizeof(python_binary),
			"%s/libpython3.11.so", native_lib_dir);
	}
	// OpenSSL/SQLite 依赖先按全路径预载（RTLD_GLOBAL），扩展
	// 模块的 DT_NEEDED（libssl_python.so 等）随后能直接命中，
	// 不依赖 linker 默认搜索路径。预载失败不致命，import 时
	// 会报具体的库名。
	if (native_lib_dir && native_lib_dir[0]) {
		const char *deps[] = {
			"libcrypto_python.so",
			"libssl_python.so",
			"libsqlite3_python.so",
		};
		for (size_t i = 0; i < sizeof(deps) / sizeof(deps[0]); i++) {
			char path[PATH_MAX];
			snprintf(path, sizeof(path), "%s/%s",
				native_lib_dir, deps[i]);
			dlopen(path, RTLD_NOW | RTLD_GLOBAL);
		}
	}
	void *handle = NULL;
	if (python_binary[0] && access(python_binary, F_OK) == 0) {
		handle = dlopen(python_binary, RTLD_NOW | RTLD_GLOBAL);
	}
	if (!handle) {
		// 兜底：按 soname 走 linker 搜索（nativeLibraryDir
		// 在应用命名空间搜索路径内时可命中）。
		handle = dlopen("libpython3.11.so", RTLD_NOW | RTLD_GLOBAL);
	}
	if (!handle) {
		const char *reason = dlerror();
		snprintf(yingguo_py_error, sizeof(yingguo_py_error),
			"Python 运行时未打包进应用或加载失败"
			"（libpython3.11.so）：%s。"
			"请用含 Python 的 CI 包重新编译",
			reason ? reason : "未知错误");
		return -1;
	}
#define YINGGUO_PY_LOAD(symbol, type, target) do { \
		target = (type)dlsym(handle, symbol); \
		if (!target) { \
			snprintf(yingguo_py_error, sizeof(yingguo_py_error), \
				"Python 运行时符号不完整：%s", symbol); \
			return -1; \
		} \
	} while (0)
	YINGGUO_PY_LOAD("Py_Initialize", yingguo_py_void_fn, py_initialize_fn);
	YINGGUO_PY_LOAD("Py_IsInitialized", yingguo_py_int_fn, py_is_initialized_fn);
	YINGGUO_PY_LOAD("PyRun_SimpleString", yingguo_py_run_fn, py_run_simple_string_fn);
	YINGGUO_PY_LOAD("PyImport_AddModule", yingguo_py_import_fn, py_import_add_module_fn);
	YINGGUO_PY_LOAD("PyModule_GetDict", yingguo_py_module_dict_fn, py_module_get_dict_fn);
	YINGGUO_PY_LOAD("PyDict_GetItemString", yingguo_py_dict_get_fn, py_dict_get_item_string_fn);
	YINGGUO_PY_LOAD("PyDict_SetItemString", yingguo_py_dict_set_fn, py_dict_set_item_string_fn);
	YINGGUO_PY_LOAD("PyUnicode_AsUTF8", yingguo_py_unicode_utf8_fn, py_unicode_as_utf8_fn);
	YINGGUO_PY_LOAD("PyUnicode_FromString", yingguo_py_unicode_from_fn, py_unicode_from_string_fn);
	YINGGUO_PY_LOAD("PyGILState_Ensure", yingguo_py_gil_ensure_fn, py_gil_state_ensure_fn);
	YINGGUO_PY_LOAD("PyGILState_Release", yingguo_py_gil_release_fn, py_gil_state_release_fn);
	YINGGUO_PY_LOAD("PyErr_Clear", yingguo_py_void_fn, py_err_clear_fn);
	YINGGUO_PY_LOAD("Py_SetProgramName", yingguo_py_set_program_fn, py_set_program_name_fn);
	YINGGUO_PY_LOAD("PyEval_SaveThread", yingguo_py_save_thread_fn, py_eval_save_thread_fn);
	YINGGUO_PY_LOAD("Py_DecodeLocale", yingguo_py_decode_locale_fn, py_decode_locale_fn);
	YINGGUO_PY_LOAD("Py_DecRef", yingguo_py_decref_fn, py_decref_fn);
#undef YINGGUO_PY_LOAD

	setenv("PYTHONHOME", python_home, 1);
	setenv("PYTHONPATH", python_path, 1);
	setenv("PYTHONDONTWRITEBYTECODE", "1", 1);
	setenv("PYTHONNOUSERSITE", "1", 1);
	setenv("PYTHONUTF8", "1", 1);
	if (home_dir && home_dir[0]) setenv("HOME", home_dir, 1);
	if (tmp_dir && tmp_dir[0]) setenv("TMPDIR", tmp_dir, 1);
	// Chaquopy 的 OpenSSL 无默认配置文件，显式指空避免告警；
	// 系统 CA 目录供开校验的源用（垫片默认关校验）。
	setenv("OPENSSL_CONF", "/dev/null", 1);
	if (access("/system/etc/security/cacerts", F_OK) == 0) {
		setenv("SSL_CERT_DIR", "/system/etc/security/cacerts", 1);
	}

	// 首次初始化时当前线程持有 GIL；重试（引导曾失败）时解释器
	// 已初始化、GIL 已释放，须先 Ensure。结束时对应释放。
	int gil_state = -1;
	if (!py_is_initialized_fn()) {
		if (!yingguo_py_program && python_binary[0]) {
			yingguo_py_program =
				py_decode_locale_fn(python_binary, NULL);
		}
		if (yingguo_py_program) {
			py_set_program_name_fn(yingguo_py_program);
		}
		py_initialize_fn();
		if (!py_is_initialized_fn()) {
			snprintf(yingguo_py_error, sizeof(yingguo_py_error),
				"Python 解释器初始化失败");
			return -1;
		}
	} else {
		gil_state = py_gil_state_ensure_fn();
	}
	int rc = py_run_simple_string_fn(bootstrap);
	if (rc != 0) {
		char *detail = yingguo_py_read_global("__yingguo_boot_error");
		py_err_clear_fn();
		snprintf(yingguo_py_error, sizeof(yingguo_py_error),
			"Python 引导失败%s%s",
			detail && detail[0] ? "：" : "",
			detail ? detail : "");
		free(detail);
		if (gil_state >= 0) {
			py_gil_state_release_fn(gil_state);
		} else {
			py_eval_save_thread_fn();
		}
		return -1;
	}
	if (gil_state >= 0) {
		py_gil_state_release_fn(gil_state);
	} else {
		py_eval_save_thread_fn();
	}
	yingguo_py_ready = 1;
	return 0;
}

// 返回 strdup 的响应 JSON，调用方 free；失败返回 NULL 并置错误。
static char *yingguo_py_call(const char *request) {
	int gil_state = py_gil_state_ensure_fn();
	PyObject *dict = yingguo_py_main_dict();
	if (!dict) {
		py_err_clear_fn();
		snprintf(yingguo_py_error, sizeof(yingguo_py_error),
			"Python 主模块不可用");
		py_gil_state_release_fn(gil_state);
		return NULL;
	}
	PyObject *request_object = py_unicode_from_string_fn(request);
	if (!request_object) {
		py_err_clear_fn();
		snprintf(yingguo_py_error, sizeof(yingguo_py_error),
			"PY 请求编码失败");
		py_gil_state_release_fn(gil_state);
		return NULL;
	}
	py_dict_set_item_string_fn(dict, "__yingguo_request", request_object);
	py_decref_fn(request_object);
	int rc = py_run_simple_string_fn(
		"__yingguo_response = _handle_json(__yingguo_request)");
	if (rc != 0) {
		// _handle_json 已捕获普通 Exception；走到这里的是
		// SystemExit 等 BaseException 或引导未就绪。
		py_err_clear_fn();
		snprintf(yingguo_py_error, sizeof(yingguo_py_error),
			"PY 源执行被中断（SystemExit 或致命异常）");
		py_gil_state_release_fn(gil_state);
		return NULL;
	}
	char *response = yingguo_py_read_global("__yingguo_response");
	py_gil_state_release_fn(gil_state);
	if (!response) {
		snprintf(yingguo_py_error, sizeof(yingguo_py_error),
			"PY 源无返回");
	}
	return response;
}
*/
import "C"

import (
	"archive/zip"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"
	"time"
	"unsafe"
)

// pyAndroidSupportVersion 与 scripts/build_android.py 的
// PYTHON_SUPPORT_VERSION 同步：标准库解压目录按它分版本。
const pyAndroidSupportVersion = "3.11.17-0"

const pyAndroidCallTimeout = 55 * time.Second

var (
	pyAndroidMu      sync.Mutex
	pyAndroidReady   bool
	pyAndroidInitErr error
)

func pyRuntimeCall(ctx context.Context, moduleID string, code []byte, request pyCallRequest) (json.RawMessage, error) {
	payload := map[string]any{
		"key":    pyRuntimeKey(moduleID, code, request.Extend),
		"code":   request.Code,
		"extend": request.Extend,
		"method": request.Method,
		"args":   request.Args,
	}
	encoded, err := json.Marshal(payload)
	if err != nil {
		return nil, err
	}
	type outcome struct {
		raw json.RawMessage
		err error
	}
	done := make(chan outcome, 1)
	go func() {
		// 后台 goroutine：panic 隔离成错误，不能带崩进程。
		defer func() {
			if recover() != nil {
				done <- outcome{err: errors.New("PY 源执行失败，请重试或换一条线路")}
			}
		}()
		raw, err := pyAndroidCall(string(encoded), request.Method)
		done <- outcome{raw: raw, err: err}
	}()
	timer := time.NewTimer(pyAndroidCallTimeout)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-timer.C:
		return nil, fmt.Errorf("PY 源执行超时（%s，%d 秒）；内嵌解释器无法强杀，卡死的源会阻塞后续 PY 调用，重启应用可恢复",
			request.Method, int(pyAndroidCallTimeout.Seconds()))
	case result := <-done:
		return result.raw, result.err
	}
}

// pyAndroidCall 串行执行一次分发（单解释器 + GIL，源间靠 key 隔离）。
func pyAndroidCall(requestJSON, method string) (json.RawMessage, error) {
	pyAndroidMu.Lock()
	defer pyAndroidMu.Unlock()
	if !pyAndroidReady {
		if pyAndroidInitErr != nil {
			return nil, pyAndroidInitErr
		}
		if err := pyAndroidInit(); err != nil {
			// 标准库解压类错误（磁盘/IO）不缓存，下次调用重试；
			// 解释器初始化失败在 pyAndroidInit 内缓存。
			return nil, err
		}
		pyAndroidReady = true
	}
	cRequest := C.CString(requestJSON)
	cResponse := C.yingguo_py_call(cRequest)
	C.free(unsafe.Pointer(cRequest))
	if cResponse == nil {
		return nil, errors.New(C.GoString(C.yingguo_py_last_error()))
	}
	responseText := C.GoString(cResponse)
	C.free(unsafe.Pointer(cResponse))
	if len(responseText) > ProviderMaxBodyBytes {
		return nil, errors.New("PY 源返回的数据过大")
	}
	var response struct {
		OK     bool            `json:"ok"`
		Result json.RawMessage `json:"result"`
		Error  string          `json:"error"`
	}
	if err := json.Unmarshal([]byte(responseText), &response); err != nil {
		return nil, fmt.Errorf("PY 运行时响应不是有效 JSON：%w", err)
	}
	if !response.OK {
		return nil, errors.New(pyFriendlyError(method, response.Error))
	}
	if len(response.Result) == 0 {
		response.Result = json.RawMessage("{}")
	}
	return response.Result, nil
}

func pyAndroidInit() error {
	nativeLibDir := C.GoString(C.yingguo_py_native_lib_dir())
	home, err := pyAndroidEnsureStdlib()
	if err != nil {
		return err
	}
	stdlibDir := filepath.Join(home, "lib", "python3.11")
	// 扩展模块以 lib 前缀名解压在 nativeLibraryDir，Python
	// import 按原名（_ssl.cpython-311.so）找文件：先在标准库
	// lib-dynload 建去前缀符号链接（找不到则从 APK 兜底解压）。
	dynloadDir := pyAndroidLinkDynload(home, nativeLibDir)
	pythonPath := stdlibDir + ":" + dynloadDir
	if nativeLibDir != "" {
		pythonPath += ":" + nativeLibDir
	}
	homeDir := filepath.Join(home, "home")
	tmpDir := filepath.Join(home, "tmp")
	_ = os.MkdirAll(homeDir, 0o700)
	_ = os.MkdirAll(tmpDir, 0o700)
	cBootstrap := C.CString(pyEmbeddedBootstrapScript())
	cHome := C.CString(home)
	cPath := C.CString(pythonPath)
	cNativeLibDir := C.CString(nativeLibDir)
	cHomeDir := C.CString(homeDir)
	cTmpDir := C.CString(tmpDir)
	rc := C.yingguo_py_android_init(cBootstrap, cHome, cPath,
		cNativeLibDir, cHomeDir, cTmpDir)
	for _, ptr := range []*C.char{cBootstrap, cHome, cPath,
		cNativeLibDir, cHomeDir, cTmpDir} {
		C.free(unsafe.Pointer(ptr))
	}
	if rc != 0 {
		pyAndroidInitErr = errors.New(C.GoString(C.yingguo_py_last_error()))
		return pyAndroidInitErr
	}
	return nil
}

// pyAndroidLinkDynload 让扩展模块能被 import 找到，返回
// lib-dynload 目录。打包时扩展模块加了 lib 前缀才会被安装器
// 解压到 nativeLibraryDir（见文件头注释），这里在标准库
// lib-dynload 里建去前缀符号链接指向它们；nativeLibraryDir
// 里一个扩展都没有时（旧包原名打包未解压、或 extractNativeLibs
// 被关），从 APK 的 lib/<abi>/ 条目把扩展解压成真文件兜底。
// 失败不致命：引导 import ssl 时会报具体模块名。
func pyAndroidLinkDynload(home, nativeLibDir string) string {
	dynloadDir := filepath.Join(home, "lib", "python3.11", "lib-dynload")
	_ = os.MkdirAll(dynloadDir, 0o700)
	linked := 0
	if nativeLibDir != "" {
		if entries, err := os.ReadDir(nativeLibDir); err == nil {
			for _, entry := range entries {
				name := entry.Name()
				if entry.IsDir() || !strings.HasSuffix(name, ".cpython-311.so") {
					continue
				}
				linkName := strings.TrimPrefix(name, "lib")
				if linkName == name || linkName == ".cpython-311.so" {
					continue
				}
				target := filepath.Join(nativeLibDir, name)
				link := filepath.Join(dynloadDir, linkName)
				if current, err := os.Readlink(link); err == nil && current == target {
					linked++
					continue
				}
				_ = os.Remove(link)
				if err := os.Symlink(target, link); err == nil {
					linked++
				}
			}
		}
	}
	if linked == 0 {
		pyAndroidExtractDynloadFromAPK(dynloadDir)
	}
	return dynloadDir
}

func pyAndroidExtractDynloadFromAPK(dynloadDir string) {
	abi := map[string]string{
		"arm64": "arm64-v8a",
		"arm":   "armeabi-v7a",
		"amd64": "x86_64",
	}[runtime.GOARCH]
	if abi == "" {
		return
	}
	prefix := "lib/" + abi + "/"
	for _, apk := range pyAndroidAPKCandidates() {
		archive, err := zip.OpenReader(apk)
		if err != nil {
			continue
		}
		extracted := 0
		for _, file := range archive.File {
			if !strings.HasPrefix(file.Name, prefix) ||
				!strings.HasSuffix(file.Name, ".cpython-311.so") {
				continue
			}
			name := strings.TrimPrefix(filepath.Base(file.Name), "lib")
			if name == ".cpython-311.so" || strings.Contains(name, "/") {
				continue
			}
			reader, err := file.Open()
			if err != nil {
				continue
			}
			raw, err := io.ReadAll(reader)
			_ = reader.Close()
			if err != nil {
				continue
			}
			target := filepath.Join(dynloadDir, name)
			_ = os.Remove(target)
			if err := os.WriteFile(target, raw, 0o700); err == nil {
				extracted++
			}
		}
		_ = archive.Close()
		if extracted > 0 {
			return
		}
	}
}

// pyAndroidEnsureStdlib 把 APK assets 里的标准库 zip 解压到数据
// 目录并返回 PYTHONHOME。已解压且标记完整时直接复用；解压先写
// 临时目录再原子改名，中途被杀不会留下半套标准库被误用。
func pyAndroidEnsureStdlib() (string, error) {
	dataDir := pyRuntimeDataDir
	if dataDir == "" {
		dataDir = pyAndroidFallbackDataDir()
	}
	if dataDir == "" {
		return "", errors.New("PY 运行时初始化失败：应用数据目录未知")
	}
	root := filepath.Join(dataDir, "python-runtime", pyAndroidSupportVersion)
	marker := filepath.Join(root, ".complete")
	if _, err := os.Stat(marker); err == nil {
		if _, err := os.Stat(filepath.Join(root, "lib", "python3.11", "os.py")); err == nil {
			return root, nil
		}
	}
	archive, err := pyAndroidStdlibArchive()
	if err != nil {
		return "", err
	}
	parent := filepath.Dir(root)
	if err := os.MkdirAll(parent, 0o700); err != nil {
		return "", fmt.Errorf("PY 标准库解压失败：%w", err)
	}
	staging := fmt.Sprintf("%s.tmp-%d", root, os.Getpid())
	_ = os.RemoveAll(staging)
	stdlibDir := filepath.Join(staging, "lib", "python3.11")
	if err := os.MkdirAll(stdlibDir, 0o700); err != nil {
		return "", fmt.Errorf("PY 标准库解压失败：%w", err)
	}
	for _, file := range archive.File {
		if err := pyAndroidExtractFile(file, stdlibDir); err != nil {
			_ = os.RemoveAll(staging)
			return "", err
		}
	}
	if err := os.WriteFile(filepath.Join(staging, ".complete"),
		[]byte(pyAndroidSupportVersion+"\n"), 0o600); err != nil {
		_ = os.RemoveAll(staging)
		return "", fmt.Errorf("PY 标准库解压失败：%w", err)
	}
	_ = os.RemoveAll(root)
	if err := os.Rename(staging, root); err != nil {
		_ = os.RemoveAll(staging)
		return "", fmt.Errorf("PY 标准库解压失败：%w", err)
	}
	// 清理旧版本解压目录（升级后不再用，占 ~10MB）。
	if entries, err := os.ReadDir(parent); err == nil {
		for _, entry := range entries {
			if entry.IsDir() && entry.Name() != pyAndroidSupportVersion {
				_ = os.RemoveAll(filepath.Join(parent, entry.Name()))
			}
		}
	}
	return root, nil
}

func pyAndroidExtractFile(file *zip.File, destination string) error {
	name := filepath.Clean(file.Name)
	if name == "." || strings.HasPrefix(name, ".."+string(filepath.Separator)) ||
		filepath.IsAbs(name) {
		return fmt.Errorf("PY 标准库包含越界路径：%s", file.Name)
	}
	target := filepath.Join(destination, name)
	if file.FileInfo().IsDir() {
		return os.MkdirAll(target, 0o700)
	}
	if err := os.MkdirAll(filepath.Dir(target), 0o700); err != nil {
		return fmt.Errorf("PY 标准库解压失败：%w", err)
	}
	reader, err := file.Open()
	if err != nil {
		return fmt.Errorf("PY 标准库解压失败：%w", err)
	}
	defer reader.Close()
	writer, err := os.OpenFile(target, os.O_CREATE|os.O_WRONLY|os.O_TRUNC, 0o600)
	if err != nil {
		return fmt.Errorf("PY 标准库解压失败：%w", err)
	}
	if _, err := io.Copy(writer, reader); err != nil {
		_ = writer.Close()
		return fmt.Errorf("PY 标准库解压失败：%w", err)
	}
	return writer.Close()
}

// pyAndroidStdlibArchive 从本应用 APK 的 assets 里读标准库 zip。
// APK 路径从 /proc/self/maps 里映射的 .apk 收集（base.apk 与
// split 都试），找不到再按 nativeLibraryDir 推 ../../base.apk。
func pyAndroidStdlibArchive() (*zip.Reader, error) {
	for _, apk := range pyAndroidAPKCandidates() {
		archive, err := zip.OpenReader(apk)
		if err != nil {
			continue
		}
		for _, file := range archive.File {
			if file.Name != "assets/python/stdlib.zip" {
				continue
			}
			reader, err := file.Open()
			if err != nil {
				_ = archive.Close()
				continue
			}
			raw, err := io.ReadAll(reader)
			_ = reader.Close()
			_ = archive.Close()
			if err != nil {
				continue
			}
			return zip.NewReader(bytes.NewReader(raw), int64(len(raw)))
		}
		_ = archive.Close()
	}
	return nil, errors.New("Python 标准库未打包进应用（assets/python/stdlib.zip 缺失），请用含 Python 的 CI 包重新编译")
}

func pyAndroidAPKCandidates() []string {
	seen := map[string]bool{}
	var candidates []string
	add := func(path string) {
		if path != "" && !seen[path] {
			seen[path] = true
			candidates = append(candidates, path)
		}
	}
	if raw, err := os.ReadFile("/proc/self/maps"); err == nil {
		for _, line := range strings.Split(string(raw), "\n") {
			fields := strings.Fields(line)
			if len(fields) == 0 {
				continue
			}
			path := fields[len(fields)-1]
			if strings.HasSuffix(path, ".apk") {
				add(path)
			}
		}
	}
	if nativeLibDir := C.GoString(C.yingguo_py_native_lib_dir()); nativeLibDir != "" {
		add(filepath.Join(filepath.Dir(filepath.Dir(nativeLibDir)), "base.apk"))
	}
	return candidates
}

// pyAndroidFallbackDataDir 在引擎未注入数据目录时（理论上不会，
// initialize 先于模块调用）从 APK 路径推包名拼 /data/data/<包>/files。
func pyAndroidFallbackDataDir() string {
	for _, apk := range pyAndroidAPKCandidates() {
		// /data/app/~~<hash>/<包名>-<hash>/base.apk
		parts := strings.Split(filepath.ToSlash(apk), "/")
		for _, part := range parts {
			if strings.Contains(part, ".") && strings.Contains(part, "-") {
				pkg := part[:strings.Index(part, "-")]
				if strings.Contains(pkg, ".") {
					return filepath.Join("/data/data", pkg, "files")
				}
			}
		}
	}
	return ""
}
