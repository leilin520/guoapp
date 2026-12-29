//go:build android

package core

// Android JAR 爬虫运行时：Go 核心经 JNI 回调 Kotlin
// JarSpiderBridge（DexClassLoader 加载 spider jar、反射调用
// TVBox Spider 方法）。Go .so 由 Dart FFI 打开、JNI_OnLoad
// 不会被调用，所以由 Kotlin 侧 System.loadLibrary 后主动把
// 回调对象注册进来（nativeRegister），Go 保存 JavaVM 与
// global ref，后续 jarCall 在任意 Go 线程 AttachCurrentThread
// 后调用 handler.jarCall(String) -> String。
//
// Kotlin 侧约定：成功返回 TVBox 方法的 JSON 字符串；失败返回
// 以 jarErrorPrefix 开头的错误说明，这里转成 error。

/*
#define _GNU_SOURCE 1
#include <jni.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static JavaVM *yingguo_jar_vm = NULL;
static jobject yingguo_jar_handler = NULL;
static jmethodID yingguo_jar_method = NULL;
// 保护上面三全局：register 换 handler 与并发 jarCall
// 读 handler 之间必须互斥，否则 call 可能用到已被
// DeleteGlobalRef 的旧 ref。
static pthread_mutex_t yingguo_jar_lock = PTHREAD_MUTEX_INITIALIZER;

// yingguo_jar_register 保存 JavaVM 与回调对象（global ref）。
// 重复注册（Activity 重建）替换旧 handler。
static int yingguo_jar_register(JNIEnv *env, jobject handler) {
	if (env == NULL || handler == NULL) return -1;
	JavaVM *vm = NULL;
	if ((*env)->GetJavaVM(env, &vm) != JNI_OK || vm == NULL) return -2;
	jclass cls = (*env)->GetObjectClass(env, handler);
	if (cls == NULL) return -3;
	jmethodID method = (*env)->GetMethodID(env, cls, "jarCall",
		"(Ljava/lang/String;)Ljava/lang/String;");
	(*env)->DeleteLocalRef(env, cls);
	if (method == NULL) {
		if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
		return -4;
	}
	pthread_mutex_lock(&yingguo_jar_lock);
	// 同一 handler 重复注册（Activity 重建同实例）：跳过
	// 替换，不删旧 ref，避免与在途 call 竞争。
	if (yingguo_jar_handler != NULL &&
		(*env)->IsSameObject(env, yingguo_jar_handler, handler)) {
		yingguo_jar_vm = vm;
		yingguo_jar_method = method;
		pthread_mutex_unlock(&yingguo_jar_lock);
		return 0;
	}
	jobject global = (*env)->NewGlobalRef(env, handler);
	if (global == NULL) {
		pthread_mutex_unlock(&yingguo_jar_lock);
		return -5;
	}
	jobject old = yingguo_jar_handler;
	yingguo_jar_vm = vm;
	yingguo_jar_handler = global;
	yingguo_jar_method = method;
	pthread_mutex_unlock(&yingguo_jar_lock);
	// 锁外删旧 ref：在途 call 已在锁内复制了自己的
	// global ref（见 yingguo_jar_call），删旧不影响它。
	if (old != NULL) {
		(*env)->DeleteGlobalRef(env, old);
	}
	return 0;
}

// yingguo_jar_call 在当前线程调用 handler.jarCall。返回 malloc
// 的 UTF-8 字符串（调用方 free），失败返回 NULL 并把原因写进
// errbuf。
static char *yingguo_jar_call(const char *request, char *errbuf, int errcap) {
	if (errbuf != NULL && errcap > 0) errbuf[0] = '\0';
	pthread_mutex_lock(&yingguo_jar_lock);
	JavaVM *vm = yingguo_jar_vm;
	int registered = vm != NULL && yingguo_jar_handler != NULL &&
		yingguo_jar_method != NULL;
	pthread_mutex_unlock(&yingguo_jar_lock);
	if (!registered) {
		snprintf(errbuf, errcap, "JAR 宿主未注册（JarSpiderBridge 未初始化）");
		return NULL;
	}
	JNIEnv *env = NULL;
	int attached = 0;
	jint status = (*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6);
	if (status == JNI_EDETACHED) {
		if ((*vm)->AttachCurrentThread(vm, &env, NULL) != JNI_OK ||
			env == NULL) {
			snprintf(errbuf, errcap, "JAR 宿主线程附加失败");
			return NULL;
		}
		attached = 1;
	} else if (status != JNI_OK || env == NULL) {
		snprintf(errbuf, errcap, "JAR 宿主 JNI 环境不可用");
		return NULL;
	}
	// 锁内复制 handler 的 global ref 后再调用：register
	// 换人删旧 ref 不影响本次调用。
	pthread_mutex_lock(&yingguo_jar_lock);
	jobject handler = yingguo_jar_handler == NULL
		? NULL
		: (*env)->NewGlobalRef(env, yingguo_jar_handler);
	jmethodID method = yingguo_jar_method;
	pthread_mutex_unlock(&yingguo_jar_lock);
	if (handler == NULL || method == NULL) {
		if (handler != NULL) (*env)->DeleteGlobalRef(env, handler);
		if (attached) (*vm)->DetachCurrentThread(vm);
		snprintf(errbuf, errcap, "JAR 宿主未注册（JarSpiderBridge 未初始化）");
		return NULL;
	}
	char *result = NULL;
	jstring input = (*env)->NewStringUTF(env, request);
	if (input != NULL) {
		jstring output = (jstring)(*env)->CallObjectMethod(env,
			handler, method, input);
		(*env)->DeleteLocalRef(env, input);
		if ((*env)->ExceptionCheck(env)) {
			(*env)->ExceptionClear(env);
			snprintf(errbuf, errcap, "JAR 宿主调用异常");
		} else if (output != NULL) {
			const char *chars = (*env)->GetStringUTFChars(env, output, NULL);
			if (chars != NULL) {
				// 与 Go/Kotlin 两侧 16MB 结果上限对齐（UTF-8
				// 字节略多于字符数，留 1MB 余量）：超限不拷贝。
				if (strlen(chars) > (size_t)(17 << 20)) {
					snprintf(errbuf, errcap, "JAR 爬虫返回过大，已拒绝");
				} else {
					result = strdup(chars);
				}
				(*env)->ReleaseStringUTFChars(env, output, chars);
			}
			(*env)->DeleteLocalRef(env, output);
		}
		if (result == NULL && errbuf[0] == '\0') {
			snprintf(errbuf, errcap, "JAR 宿主无返回");
		}
	} else {
		if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
		snprintf(errbuf, errcap, "JAR 请求字符串创建失败");
	}
	(*env)->DeleteGlobalRef(env, handler);
	if (attached) {
		(*vm)->DetachCurrentThread(vm);
	}
	return result;
}
*/
import "C"

import (
	"errors"
	"strings"
	"unsafe"
)

//export Java_com_guoapp_JarSpiderBridge_nativeRegister
func Java_com_guoapp_JarSpiderBridge_nativeRegister(env *C.JNIEnv, _ C.jclass, handler C.jobject) C.jint {
	return C.jint(C.yingguo_jar_register(env, handler))
}

func jarRuntimeCall(requestJSON string) (string, error) {
	// 本地 HTTP 通道优先（与 .so 份数无关，见
	// module_jar_source.go 的 jarHostEndpoint 说明）；
	// 端点未设置或连接失败时回落 JNI 通道。
	if raw, err := jarHTTPCall(requestJSON); err == nil {
		return raw, nil
	} else if !errors.Is(err, errJarHostNoEndpoint) &&
		!errors.Is(err, errJarHostConnect) {
		// 宿主已应答或可能已执行（爬虫报错、超时、断连），
		// 不再换通道重试，避免同一爬虫方法执行两遍。
		return "", err
	}
	return jarJNIRuntimeCall(requestJSON)
}

func jarJNIRuntimeCall(requestJSON string) (string, error) {
	cRequest := C.CString(requestJSON)
	defer C.free(unsafe.Pointer(cRequest))
	errbuf := make([]byte, 256)
	cResult := C.yingguo_jar_call(cRequest, (*C.char)(unsafe.Pointer(&errbuf[0])), C.int(len(errbuf)))
	if cResult == nil {
		message := strings.TrimRight(string(errbuf), "\x00")
		if message == "" {
			message = "JAR 宿主调用失败"
		}
		return "", errors.New(message)
	}
	defer C.free(unsafe.Pointer(cResult))
	raw := C.GoString(cResult)
	if strings.HasPrefix(raw, jarErrorPrefix) {
		return "", errors.New(strings.TrimSpace(strings.TrimPrefix(raw, jarErrorPrefix)))
	}
	return raw, nil
}
