//go:build !lvguo

package core

import "errors"

// 未链接 lvguo-core 的构建（本地 go test、桌面等）：
// 红果分类/搜索/详情走官网 SSR 与公开接口兜底，
// 取流不可用。CI 的 APK/IPA 构建带 lvguo 标签并
// 静态链接 Rust 核心，见 scripts/build_lvguo.py。
var errLvguoUnavailable = errors.New("红果核心未内置到此构建，无法取流")

func lvguoCall(dataDir, action string, params map[string]any) (any, error) {
	return nil, errLvguoUnavailable
}

func hongguoCoreRevive() {}
