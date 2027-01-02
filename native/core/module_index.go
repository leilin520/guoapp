package core

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"strings"
	"time"
)

const (
	moduleIndexFormat  = 1
	moduleIndexBytes   = 1 << 20
	moduleFetchTimeout = 10 * time.Second
)

var (
	// 在线仓库主索引 zhao-zg/index（带 path 子目录与
	// category/kind 分类字段）；旧 guoapp-modules/index
	// 停更但有主索引没有的模块，两份合并去重，任一
	// 拉不到不影响另一份（与映果插件版一致）。
	moduleIndexAddresses       = moduleIndexMirrors("zhao-zg/index")
	moduleLegacyIndexAddresses = moduleIndexMirrors("guoapp-modules/index")
	moduleFileAddresses        = []string{
		"https://raw.githubusercontent.com/%s/%s/%s",
		"https://cdn.jsdelivr.net/gh/%s@%s/%s",
		"https://fastly.jsdelivr.net/gh/%s@%s/%s",
		"https://testingcf.jsdelivr.net/gh/%s@%s/%s",
		"https://gh-proxy.org/https://raw.githubusercontent.com/%s/%s/%s",
		"https://gh-proxy.com/https://raw.githubusercontent.com/%s/%s/%s",
		"https://edgeone.gh-proxy.org/https://raw.githubusercontent.com/%s/%s/%s",
		"https://ghfast.top/https://raw.githubusercontent.com/%s/%s/%s",
	}
	moduleIndexRepo = regexp.MustCompile(`^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$`)
	moduleIndexTag  = regexp.MustCompile(`^v\d+\.\d+\.\d+$`)
	moduleIndexHash = regexp.MustCompile(`^[0-9a-f]{64}$`)
)

func moduleIndexMirrors(repo string) []string {
	return []string{
		"https://raw.githubusercontent.com/" + repo + "/main/index.json",
		"https://cdn.jsdelivr.net/gh/" + repo + "@main/index.json",
		"https://fastly.jsdelivr.net/gh/" + repo + "@main/index.json",
		"https://testingcf.jsdelivr.net/gh/" + repo + "@main/index.json",
		"https://gh-proxy.org/https://raw.githubusercontent.com/" + repo + "/main/index.json",
		"https://gh-proxy.com/https://raw.githubusercontent.com/" + repo + "/main/index.json",
		"https://edgeone.gh-proxy.org/https://raw.githubusercontent.com/" + repo + "/main/index.json",
		"https://ghfast.top/https://raw.githubusercontent.com/" + repo + "/main/index.json",
	}
}

type moduleIndexEntry struct {
	ID          string            `json:"id"`
	Name        string            `json:"name"`
	Version     string            `json:"version"`
	Description string            `json:"description"`
	API         int               `json:"api"`
	Adult       bool              `json:"adult"`
	Repo        string            `json:"repo"`
	Tag         string            `json:"tag"`
	SHA256      map[string]string `json:"sha256"`
	Bundled     bool              `json:"bundled,omitempty"`
	// Path 是多模块合集仓里的子目录：安装时
	// manifest.json/main.js 在 repo/tag/path/ 下。
	Path string `json:"path,omitempty"`
	// Category 新索引分类：video/drama/comic/live/
	// novel/anime/gallery/service/audio；旧索引为空。
	Category string `json:"category,omitempty"`
	// Kind 内容类型：video/comic/novel/mixed；空按 video。
	Kind string `json:"kind,omitempty"`
	// Unsupported 表示本应用读不了（小说等非视频非漫画
	// kind，或接口版本超出支持范围），列表里展示但
	// 不可安装。漫画/图集同为 kind=comic（category
	// 区分 comic/gallery），已支持安装与阅读。
	// 由 parseModuleIndex 计算，不读索引值。
	Unsupported bool `json:"unsupported,omitempty"`
}

var moduleIndexPath = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9._/-]*$`)

// usable 表示条目本身合法、可在在线仓库列表展示；
// 不支持的 kind/api 仍展示但标记 Unsupported。
func (entry moduleIndexEntry) usable() bool {
	return entry.API >= 1 && moduleIDPattern.MatchString(entry.ID) && strings.TrimSpace(entry.Name) != "" &&
		moduleIndexRepo.MatchString(entry.Repo) && moduleIndexTag.MatchString(entry.Tag) &&
		moduleIndexHash.MatchString(entry.SHA256[moduleManifest]) && moduleIndexHash.MatchString(entry.SHA256[moduleEntry]) &&
		(entry.Path == "" || (moduleIndexPath.MatchString(entry.Path) && !strings.Contains(entry.Path, "..")))
}

func (entry moduleIndexEntry) unsupported() bool {
	if entry.API < moduleMinAPIVersion || entry.API > moduleAPIVersion {
		return true
	}
	switch strings.ToLower(strings.TrimSpace(entry.Kind)) {
	case "", "video", "mixed", "comic", "gallery", "image", "manga":
		return false
	default:
		return true
	}
}

func prefersIndexEntry(candidate, existing moduleIndexEntry) bool {
	if candidate.API != existing.API {
		return candidate.API > existing.API
	}
	return newerModuleVersion(candidate.Version, existing.Version)
}

func parseModuleIndex(raw []byte) ([]moduleIndexEntry, error) {
	var index struct {
		Format  int                `json:"format"`
		Modules []moduleIndexEntry `json:"modules"`
	}
	if err := json.Unmarshal(raw, &index); err != nil {
		return nil, errors.New("模块仓库索引格式无效，请检查订阅地址")
	}
	if index.Format == 0 {
		// 能解析成 JSON 但没有 format 字段，多半是订阅
		// 地址指到了别的内容，不是索引版本问题。
		return nil, errors.New("模块仓库索引格式无效，请检查订阅地址")
	}
	if index.Format != moduleIndexFormat {
		return nil, fmt.Errorf("索引格式为第 %d 版，请更新应用", index.Format)
	}
	entries := []moduleIndexEntry{}
	positions := map[string]int{}
	for _, entry := range index.Modules {
		if !entry.usable() {
			continue
		}
		entry.Unsupported = entry.unsupported()
		if pos, exists := positions[entry.ID]; exists {
			if prefersIndexEntry(entry, entries[pos]) {
				entries[pos] = entry
			}
			continue
		}
		positions[entry.ID] = len(entries)
		entries = append(entries, entry)
	}
	return entries, nil
}

// moduleIndex 拉主索引与旧索引合并去重（主索引优先，
// / 同 id 取接口/版本较新者）；任一失败不影响另一份，
// / 两份都失败才报错。mirror 是主索引命中的镜像序号，
// / 供文件下载优先走同一镜像。
func (engine *nativeEngine) moduleIndex(ctx context.Context) ([]moduleIndexEntry, int, error) {
	type indexResult struct {
		entries []moduleIndexEntry
		mirror  int
		err     error
	}
	primaryCh := make(chan indexResult, 1)
	legacyCh := make(chan indexResult, 1)
	go func() {
		entries, mirror, err := engine.fetchModuleIndex(ctx, moduleIndexAddresses)
		primaryCh <- indexResult{entries, mirror, err}
	}()
	go func() {
		entries, mirror, err := engine.fetchModuleIndex(ctx, moduleLegacyIndexAddresses)
		legacyCh <- indexResult{entries, mirror, err}
	}()
	primaryOut, legacyOut := <-primaryCh, <-legacyCh
	primary, mirror, primaryErr := primaryOut.entries, primaryOut.mirror, primaryOut.err
	legacy, legacyErr := legacyOut.entries, legacyOut.err
	if primaryErr != nil && legacyErr != nil {
		return nil, 0, primaryErr
	}
	merged := append([]moduleIndexEntry{}, primary...)
	positions := map[string]int{}
	for index, entry := range merged {
		positions[entry.ID] = index
	}
	for _, entry := range legacy {
		if pos, exists := positions[entry.ID]; exists {
			if prefersIndexEntry(entry, merged[pos]) {
				merged[pos] = entry
			}
			continue
		}
		positions[entry.ID] = len(merged)
		merged = append(merged, entry)
	}
	return merged, mirror, nil
}

func (engine *nativeEngine) fetchModuleIndex(ctx context.Context, addresses []string) ([]moduleIndexEntry, int, error) {
	count := len(addresses)
	if count == 0 {
		return nil, 0, errors.New("读取模块索引失败：无可用镜像")
	}
	type mirrorResult struct {
		mirror  int
		entries []moduleIndexEntry
		err     error
	}
	raceCtx, cancel := context.WithCancel(ctx)
	defer cancel()
	results := make(chan mirrorResult, count)
	launch := func(idx int) {
		address := addresses[idx]
		go func() {
			raw, err := engine.fetchModuleResource(raceCtx, address, moduleIndexBytes)
			if err == nil {
				var entries []moduleIndexEntry
				if entries, err = parseModuleIndex(raw); err == nil {
					results <- mirrorResult{mirror: idx, entries: entries}
					return
				}
			}
			results <- mirrorResult{mirror: idx, err: err}
		}()
	}
	failures := make([]string, count)
	launched, completed := 0, 0
	launch(0)
	launched = 1
	timer := time.NewTimer(250 * time.Millisecond)
	defer timer.Stop()
	for completed < count {
		if launched < count {
			select {
			case out := <-results:
				completed++
				if out.err == nil {
					return out.entries, out.mirror, nil
				}
				failures[out.mirror] = out.err.Error()
				if completed == launched {
					launch(launched)
					launched++
					if !timer.Stop() {
						select {
						case <-timer.C:
						default:
						}
					}
					timer.Reset(250 * time.Millisecond)
				}
			case <-timer.C:
				launch(launched)
				launched++
				if launched < count {
					timer.Reset(250 * time.Millisecond)
				}
			case <-ctx.Done():
				return nil, 0, ctx.Err()
			}
		} else {
			select {
			case out := <-results:
				completed++
				if out.err == nil {
					return out.entries, out.mirror, nil
				}
				failures[out.mirror] = out.err.Error()
			case <-ctx.Done():
				return nil, 0, ctx.Err()
			}
		}
	}
	nonEmpty := failures[:0]
	for _, f := range failures {
		if f != "" {
			nonEmpty = append(nonEmpty, f)
		}
	}
	return nil, 0, fmt.Errorf("读取模块索引失败：%s", strings.Join(nonEmpty, "；"))
}

func (engine *nativeEngine) moduleStore(ctx context.Context) (map[string]any, error) {
	entries, _, err := engine.moduleIndex(ctx)
	bundled := bundledIndexEntries()
	if err != nil && len(bundled) == 0 {
		return nil, err
	}
	items := append(bundled, entries...)
	result := map[string]any{"items": items}
	if err != nil {
		result["warning"] = err.Error()
	}
	return result, nil
}

func (engine *nativeEngine) indexedModulePackage(ctx context.Context, id string, bundled bool) ([]byte, error) {
	if bundled {
		modules, _ := readBundledModules()
		if modules[id].raw == nil {
			return nil, fmt.Errorf("安装包没有内置 %s", id)
		}
		return zipModuleFiles(modules[id].raw, modules[id].code)
	}
	entries, mirror, err := engine.moduleIndex(ctx)
	if err != nil {
		return nil, err
	}
	for _, entry := range entries {
		if entry.ID != id {
			continue
		}
		if entry.Unsupported {
			return nil, fmt.Errorf("%s 是%s模块，本应用不支持安装", entry.Name, moduleCategoryTitle(entry))
		}
		manifest, err := engine.fetchIndexedFile(ctx, entry, mirror, moduleManifest, moduleManifestBytes)
		if err != nil {
			return nil, err
		}
		code, err := engine.fetchIndexedFile(ctx, entry, mirror, moduleEntry, moduleEntryBytes)
		if err != nil {
			return nil, err
		}
		return zipModuleFiles(manifest, code)
	}
	return nil, fmt.Errorf("模块索引里没有 %s", id)
}

func (engine *nativeEngine) fetchIndexedFile(ctx context.Context, entry moduleIndexEntry, mirror int, name string, limit int) ([]byte, error) {
	var failures []string
	for offset := range moduleFileAddresses {
		pattern := moduleFileAddresses[(mirror+offset)%len(moduleFileAddresses)]
		file := name
		if entry.Path != "" {
			file = entry.Path + "/" + name
		}
		data, err := engine.fetchModuleResource(ctx, fmt.Sprintf(pattern, entry.Repo, entry.Tag, file), limit)
		if err == nil {
			sum := sha256.Sum256(data)
			if hex.EncodeToString(sum[:]) == entry.SHA256[name] {
				return data, nil
			}
			err = errors.New("文件校验不符")
		}
		failures = append(failures, err.Error())
	}
	return nil, fmt.Errorf("下载 %s 的 %s 失败：%s", entry.Name, name, strings.Join(failures, "；"))
}

func (engine *nativeEngine) fetchModuleResource(ctx context.Context, address string, limit int) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, moduleFetchTimeout)
	defer cancel()
	return engine.fetchLimited(ctx, address, limit)
}

func moduleCategoryTitle(entry moduleIndexEntry) string {
	switch entry.Category {
	case "video":
		return "影视"
	case "drama":
		return "短剧"
	case "comic":
		return "漫画"
	case "live":
		return "直播"
	case "novel":
		return "小说"
	case "anime":
		return "动漫"
	case "gallery":
		return "图集"
	case "service":
		return "服务"
	case "audio":
		return "音频"
	case "":
		return "影视"
	default:
		return "其他"
	}
}

func zipModuleFiles(manifest, code []byte) ([]byte, error) {
	var buffer bytes.Buffer
	archive := zip.NewWriter(&buffer)
	for _, file := range []struct {
		name string
		data []byte
	}{{moduleManifest, manifest}, {moduleEntry, code}} {
		writer, err := archive.Create(file.name)
		if err != nil {
			return nil, err
		}
		if _, err := writer.Write(file.data); err != nil {
			return nil, err
		}
	}
	if err := archive.Close(); err != nil {
		return nil, err
	}
	return buffer.Bytes(), nil
}
