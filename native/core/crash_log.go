package core

import (
	"fmt"
	"os"
	"path/filepath"
	"runtime/debug"
	"sync"
	"time"
)

// Go 核心 panic 落盘：NativeRequest 等入口 recover 后把
// panic 值与栈追加到 <directory>/logs/crash-go.log，设置→
// 关于→导出崩溃日志时与 Dart/安卓日志合并。fatal error
// （OOM/栈溢出等不可 recover）走 stderr，安卓靠 logcat
// 尾部与 ApplicationExitInfo 补记。
var crashLogState struct {
	sync.Mutex
	directory string
}

func setCrashLogDirectory(directory string) {
	crashLogState.Lock()
	crashLogState.directory = directory
	crashLogState.Unlock()
}

func recordGoPanic(where string, recovered any) {
	if recovered == nil {
		return
	}
	text := fmt.Sprintf("[%s] [Go panic] %s: %v\n%s\n",
		time.Now().Format(time.RFC3339), where, recovered, debug.Stack())
	fmt.Fprint(os.Stderr, text)
	crashLogState.Lock()
	directory := crashLogState.directory
	crashLogState.Unlock()
	if directory == "" {
		return
	}
	path := filepath.Join(directory, "logs", "crash-go.log")
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		return
	}
	if info, err := os.Stat(path); err == nil && info.Size() > 512*1024 {
		_ = os.Remove(path + ".1")
		_ = os.Rename(path, path+".1")
	}
	file, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY|os.O_APPEND, 0600)
	if err != nil {
		return
	}
	_, _ = file.WriteString(text)
	_ = file.Close()
}

// RecordGoPanic 供 bridge 入口 recover 后落盘。
func RecordGoPanic(where string, recovered any) {
	recordGoPanic(where, recovered)
}
