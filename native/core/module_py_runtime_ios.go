//go:build ios

package core

// iOS 内嵌 CPython 运行时：BeeWare Python-Apple-support 3.13 的
// Python.framework + 精简标准库由 scripts/build_ios.py 在 CI
// 打包进 Runner.app（Frameworks/Python.framework 与 python/），
// 这里 dlopen + dlsym 调 C API，不静态链接——运行时缺失/损坏
// 只影响 PY 源，不拖垮本体。接入方式与映果插件
// PythonSource.swift 一致（插件真机已验证）：
//
//   - PYTHONHOME 指向 app 包内 python/（lib/python3.13 在其下）；
//   - Py_SetProgramName 传可执行文件路径的 wchar_t*（经
//     Py_DecodeLocale），sys.executable 由此定位，lib-dynload
//     的 .fwork 扩展模块按 dirname(sys.executable)/Frameworks
//     解析（PEP 730）；
//   - Py_Initialize 后跑引导（pyBootstrapCore），再
//     PyEval_SaveThread 释放初始化线程的 GIL，后续调用在串行
//     队列上 PyGILState_Ensure/Release 成对取锁。
//
// 单解释器 + 全局互斥串行：多源共存靠引导里的 key 注册表隔离
// Spider 实例。超时无法强杀（无子进程可杀），卡死的源会占住
// 互斥、阻塞后续 PY 调用，调用方先拿到超时错误，重启应用恢复。

/*
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <dlfcn.h>
#include <unistd.h>
#include <limits.h>
#include <mach-o/dyld.h>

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

static int yingguo_py_init(const char *bootstrap) {
	if (yingguo_py_ready) return 0;
	char executable[PATH_MAX];
	uint32_t size = sizeof(executable);
	if (_NSGetExecutablePath(executable, &size) != 0) {
		snprintf(yingguo_py_error, sizeof(yingguo_py_error),
			"无法定位应用可执行文件路径，PY 运行时初始化失败");
		return -1;
	}
	char bundle[PATH_MAX];
	strncpy(bundle, executable, sizeof(bundle) - 1);
	bundle[sizeof(bundle) - 1] = '\0';
	char *slash = strrchr(bundle, '/');
	if (!slash) {
		snprintf(yingguo_py_error, sizeof(yingguo_py_error),
			"应用路径异常，PY 运行时初始化失败");
		return -1;
	}
	*slash = '\0';
	char python_binary[PATH_MAX];
	char python_home[PATH_MAX];
	char python_path[PATH_MAX];
	snprintf(python_binary, sizeof(python_binary),
		"%s/Frameworks/Python.framework/Python", bundle);
	snprintf(python_home, sizeof(python_home), "%s/python", bundle);
	snprintf(python_path, sizeof(python_path),
		"%s/python/lib/python3.13", bundle);
	if (access(python_binary, F_OK) != 0 ||
	    access(python_path, F_OK) != 0) {
		snprintf(yingguo_py_error, sizeof(yingguo_py_error),
			"Python 运行时未打包进应用（Frameworks/Python.framework "
			"或 python 标准库缺失），请用含 Python 的 CI 包重新编译");
		return -1;
	}
	void *handle = dlopen(python_binary, RTLD_NOW | RTLD_GLOBAL);
	if (!handle) {
		const char *reason = dlerror();
		snprintf(yingguo_py_error, sizeof(yingguo_py_error),
			"Python 运行时加载失败：%s",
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

	// 首次初始化时当前线程持有 GIL；重试（引导曾失败）时解释器
	// 已初始化、GIL 已释放，须先 Ensure。结束时对应释放。
	int gil_state = -1;
	if (!py_is_initialized_fn()) {
		if (!yingguo_py_program) {
			yingguo_py_program = py_decode_locale_fn(executable, NULL);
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
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"sync"
	"time"
	"unsafe"
)

const pyIOSCallTimeout = 55 * time.Second

var (
	pyIOSMu      sync.Mutex
	pyIOSReady   bool
	pyIOSInitErr error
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
		raw, err := pyIOSCall(string(encoded), request.Method)
		done <- outcome{raw: raw, err: err}
	}()
	timer := time.NewTimer(pyIOSCallTimeout)
	defer timer.Stop()
	select {
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-timer.C:
		return nil, fmt.Errorf("PY 源执行超时（%s，%d 秒）；内嵌解释器无法强杀，卡死的源会阻塞后续 PY 调用，重启应用可恢复",
			request.Method, int(pyIOSCallTimeout.Seconds()))
	case result := <-done:
		return result.raw, result.err
	}
}

// pyIOSCall 串行执行一次分发（单解释器 + GIL，源间靠 key 隔离）。
func pyIOSCall(requestJSON, method string) (json.RawMessage, error) {
	pyIOSMu.Lock()
	defer pyIOSMu.Unlock()
	if !pyIOSReady {
		if pyIOSInitErr != nil {
			return nil, pyIOSInitErr
		}
		cBootstrap := C.CString(pyIOSBootstrapScript())
		rc := C.yingguo_py_init(cBootstrap)
		C.free(unsafe.Pointer(cBootstrap))
		if rc != 0 {
			pyIOSInitErr = errors.New(C.GoString(C.yingguo_py_last_error()))
			return nil, pyIOSInitErr
		}
		pyIOSReady = true
	}
	cRequest := C.CString(requestJSON)
	cResponse := C.yingguo_py_call(cRequest)
	C.free(unsafe.Pointer(cRequest))
	if cResponse == nil {
		return nil, errors.New(C.GoString(C.yingguo_py_last_error()))
	}
	responseText := C.GoString(cResponse)
	C.free(unsafe.Pointer(cResponse))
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

// pyIOSBootstrapScript 把 pyBootstrapCore 以 base64 嵌入引导
// 脚本执行，失败 traceback 写进 __yingguo_boot_error 供 C 读出。
func pyIOSBootstrapScript() string {
	encoded := base64.StdEncoding.EncodeToString([]byte(pyBootstrapCore))
	var chunks strings.Builder
	for len(encoded) > 0 {
		part := encoded[:min(len(encoded), 120)]
		encoded = encoded[len(part):]
		chunks.WriteString(strconv.Quote(part))
		chunks.WriteString("\n")
	}
	return "import base64 as __yingguo_b64, traceback as __yingguo_tb\n" +
		"__yingguo_boot_error = \"\"\n" +
		"__yingguo_request = \"\"\n" +
		"__yingguo_response = \"\"\n" +
		"try:\n" +
		"    exec(compile(__yingguo_b64.b64decode(\n" +
		chunks.String() +
		"    ).decode(\"utf-8\"), \"<yingguo-py-bootstrap>\", \"exec\"), globals())\n" +
		"except BaseException:\n" +
		"    __yingguo_boot_error = __yingguo_tb.format_exc(limit=8)\n" +
		"    raise\n"
}
