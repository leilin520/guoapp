package core

import (
	"encoding/base64"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"
)

// 全量备份的模块本体：已安装模块在 moduleRoot/<id>/ 下只有
// manifest.json + main.js 两个文件（JS/PY/CMS/TVBox/JAR 源
// 导入时都已转换成这一形态），导出时逐个重新打成标准模块
// zip 再 base64 进备份 JSON，恢复时走与手动安装相同的
// 校验/写入/注册路径。内置红果不在 moduleRoot 里，不打包，
// 只保留在备份的模块 id 清单中，恢复后按原流程提示启用。

const (
	// 备份里最多打包的模块数，与 Dart 侧 modulePackages
	// 上限一致（站源可达数百，不要卡在 100）。
	backupModuleMaxCount = 1000
	// 全部模块 zip 的总字节上限：base64 后约 32 MiB，加上
	// 记录与背景图仍在 Dart 侧全量备份 48 MiB 文件上限内。
	backupModulesTotalBytes = 24 << 20
)

type backupModulePackage struct {
	ID      string `json:"id"`
	Name    string `json:"name"`
	Version string `json:"version"`
	Package string `json:"package"`
}

type backupModuleSkipped struct {
	ID    string `json:"id"`
	Error string `json:"error"`
}

// exportModulePackages 打包全部已安装模块。单个模块损坏、
// 超大或总大小超限时记入 skipped 并继续，不让一个坏模块
// 毁掉整份全量备份；调用方须把 skipped 提示给用户。
func (engine *nativeEngine) exportModulePackages() (map[string]any, error) {
	items := []backupModulePackage{}
	skipped := []backupModuleSkipped{}
	entries, err := os.ReadDir(engine.downloader.moduleRoot())
	if errors.Is(err, os.ErrNotExist) {
		return map[string]any{"items": items, "skipped": skipped}, nil
	}
	if err != nil {
		return nil, err
	}
	sort.Slice(entries, func(i, j int) bool { return entries[i].Name() < entries[j].Name() })
	total := 0
	for _, entry := range entries {
		name := entry.Name()
		if strings.HasPrefix(name, ".") {
			continue
		}
		if !entry.IsDir() {
			skipped = append(skipped, backupModuleSkipped{ID: name, Error: "不是模块目录"})
			continue
		}
		if len(items) >= backupModuleMaxCount {
			skipped = append(skipped, backupModuleSkipped{ID: name, Error: fmt.Sprintf("模块超过 %d 个，未打包", backupModuleMaxCount)})
			continue
		}
		pkg, manifest, err := readInstalledModulePackage(filepath.Join(engine.downloader.moduleRoot(), name))
		if err != nil {
			skipped = append(skipped, backupModuleSkipped{ID: name, Error: err.Error()})
			continue
		}
		if len(pkg) > modulePackageBytes {
			skipped = append(skipped, backupModuleSkipped{ID: manifest.ID, Error: fmt.Sprintf("模块包超过 %d MB，未打包", modulePackageBytes>>20)})
			continue
		}
		if total+len(pkg) > backupModulesTotalBytes {
			skipped = append(skipped, backupModuleSkipped{ID: manifest.ID, Error: "全量备份模块总大小超限，未打包"})
			continue
		}
		total += len(pkg)
		items = append(items, backupModulePackage{
			ID:      manifest.ID,
			Name:    manifest.Name,
			Version: manifest.Version,
			Package: base64.StdEncoding.EncodeToString(pkg),
		})
	}
	return map[string]any{"items": items, "skipped": skipped}, nil
}

// readInstalledModulePackage 读取一个已安装模块目录并重新
// 打包。只接受普通文件（拒绝符号链接，避免把模块目录外
// 的文件带进备份），大小上限与安装时一致。
func readInstalledModulePackage(directory string) ([]byte, ModuleManifest, error) {
	read := func(name string, limit int) ([]byte, error) {
		file := filepath.Join(directory, name)
		info, err := os.Lstat(file)
		if err != nil {
			return nil, err
		}
		if !info.Mode().IsRegular() {
			return nil, fmt.Errorf("%s 不是普通文件", name)
		}
		if info.Size() > int64(limit) {
			return nil, fmt.Errorf("%s 超过 %d KB", name, limit>>10)
		}
		return os.ReadFile(file)
	}
	manifestRaw, err := read(moduleManifest, moduleManifestBytes)
	if err != nil {
		return nil, ModuleManifest{}, err
	}
	code, err := read(moduleEntry, moduleEntryBytes)
	if err != nil {
		return nil, ModuleManifest{}, err
	}
	module, err := parseModule(manifestRaw, code)
	if err != nil {
		return nil, ModuleManifest{}, err
	}
	if module.manifest.ID != filepath.Base(directory) {
		return nil, ModuleManifest{}, fmt.Errorf("模块目录 %s 与 manifest 标识 %s 不一致", filepath.Base(directory), module.manifest.ID)
	}
	pkg, err := zipModulePackage(manifestRaw, code)
	if err != nil {
		return nil, ModuleManifest{}, err
	}
	return pkg, module.manifest, nil
}

// installModulePackage 安装全量备份里的一个模块包
// （base64 的标准模块 zip）。校验、冲突检查、落盘与注册
// 全部复用 installModuleBytes，与手动安装完全一致；zip 内
// 路径不落盘（只取 manifest.json/main.js 两项），不存在
// 路径穿越。失败由调用方逐项收集，不中断其余模块。
func (engine *nativeEngine) installModulePackage(encoded, expectedID string) (map[string]any, error) {
	if len(encoded) > base64.StdEncoding.EncodedLen(modulePackageBytes) {
		return nil, fmt.Errorf("模块包超过 %d MB", modulePackageBytes>>20)
	}
	raw, err := base64.StdEncoding.DecodeString(encoded)
	if err != nil {
		return nil, errors.New("模块包编码无效")
	}
	if len(raw) > modulePackageBytes {
		return nil, fmt.Errorf("模块包超过 %d MB", modulePackageBytes>>20)
	}
	return engine.installModuleBytes(raw, expectedID)
}
