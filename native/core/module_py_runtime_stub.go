//go:build !ios && !(darwin || linux || windows)

package core

import (
	"context"
	"encoding/json"
	"errors"
)

// Android 等平台暂无 Python 运行时：PY 源可安装、列出，打开时
// 报明确错误。iOS 已内嵌 CPython（module_py_runtime_ios.go），
// 桌面用系统 Python 子进程（module_py_runtime_desktop.go）；
// Android 内嵌接入步骤见 docs/py-source.md。
func pyRuntimeCall(_ context.Context, _ string, _ []byte, _ pyCallRequest) (json.RawMessage, error) {
	return nil, errors.New(pyRuntimeUnavailableMessage)
}
