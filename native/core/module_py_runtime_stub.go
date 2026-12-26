//go:build !(darwin || linux || windows)

package core

import (
	"context"
	"encoding/json"
	"errors"
)

// Android/iOS 等平台首版无 Python 运行时：PY 源可安装、列出，
// 打开时报明确错误。内嵌 CPython 的接入步骤（iOS BeeWare
// Python.xcframework / Android Chaquopy 或 NDK libpython，
// 经 cgo dlopen 或 JNI 回调接回本函数）见 docs/py-source.md。
func pyRuntimeCall(_ context.Context, _ string, _ []byte, _ pyCallRequest) (json.RawMessage, error) {
	return nil, errors.New(pyRuntimeUnavailableMessage)
}
