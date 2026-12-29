//go:build !android

package core

import "errors"

// 非安卓平台没有 Java/ART，JAR 爬虫不可运行。jarHostCall 已
// 先按 jarRuntimeSupported 拦截，这里是兜底（测试里把
// jarRuntimeSupported 打开时也会走到）。
func jarRuntimeCall(_ string) (string, error) {
	return "", errors.New(jarUnavailableMessage)
}
