//go:build !ios && !android && !(darwin || linux || windows)

package core

import (
	"context"
	"encoding/json"
	"errors"
)

// 其余平台暂无 Python 运行时：PY 源可安装、列出，打开时报明确
// 错误。iOS/Android 已内嵌 CPython（module_py_runtime_ios.go /
// module_py_runtime_android.go），桌面用系统 Python 子进程
// （module_py_runtime_desktop.go）。
func pyRuntimeCall(_ context.Context, _ string, _ []byte, _ pyCallRequest) (json.RawMessage, error) {
	return nil, errors.New(pyRuntimeUnavailableMessage)
}
