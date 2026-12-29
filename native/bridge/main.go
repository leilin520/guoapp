package main

/*
#include <stdlib.h>
*/
import "C"
import (
	"duanjuapp/native/core"
	"runtime"
	"runtime/debug"
)

func init() {
	debug.SetTraceback("all")
	// Mobile only: keep the Go heap bounded so the resident footprint stays
	// small in the background (iOS jetsam pressure affects other apps too).
	if runtime.GOOS == "android" || runtime.GOOS == "ios" {
		debug.SetGCPercent(150)
		debug.SetMemoryLimit(96 << 20)
		if cores := runtime.NumCPU(); cores > 4 {
			runtime.GOMAXPROCS(4)
		}
	}
}

//export DuanjuRequest
func DuanjuRequest(input *C.char) (result *C.char) {
	defer func() {
		if recovered := recover(); recovered != nil {
			core.RecordGoPanic("DuanjuRequest", recovered)
			result = C.CString(`{"ok":false,"error":"本地核心处理失败，请重试"}`)
		}
	}()
	if input == nil {
		return C.CString(`{"ok":false,"error":"请求为空"}`)
	}
	return C.CString(core.NativeRequest(C.GoString(input)))
}

func main() {}
