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
func DuanjuRequest(input *C.char) *C.char {
	if input == nil {
		return C.CString(`{"ok":false,"error":"请求为空"}`)
	}
	return C.CString(core.NativeRequest(C.GoString(input)))
}

func main() {}
