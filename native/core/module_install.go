package core

import (
	"archive/zip"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

const (
	modulePackageBytes  = 8 << 20
	moduleManifestBytes = 64 << 10
	modulePackageFolder = "module-packages"
	modulePackageTTL    = time.Hour
)

var modulePackageToken = regexp.MustCompile(`^[0-9a-f]{32}$`)

type nativeModuleDynamicHosts struct {
	Mode              string   `json:"mode"`
	Sources           []string `json:"sources,omitempty"`
	Max               int      `json:"max"`
	HTTPSOnly         bool     `json:"httpsOnly"`
	IncludeSubdomains bool     `json:"includeSubdomains,omitempty"`
	Active            []string `json:"active,omitempty"`
}

type nativeModuleInfo struct {
	ID           string                    `json:"id"`
	Name         string                    `json:"name"`
	Version      string                    `json:"version"`
	Description  string                    `json:"description"`
	API          int                       `json:"api,omitempty"`
	Hosts        []string                  `json:"hosts"`
	DynamicHosts *nativeModuleDynamicHosts `json:"dynamicHosts,omitempty"`
	Capabilities []string                  `json:"capabilities"`
	Adult        bool                      `json:"adult"`
	ConvertedFrom string                   `json:"convertedFrom,omitempty"`
	Installed    bool                      `json:"installed"`
	Previous     string                    `json:"previous,omitempty"`
	Token        string                    `json:"token,omitempty"`
	Error        string                    `json:"error,omitempty"`
	// Batch 是同一次导入要一起安装的全部模块（含自身），仅
	// MacCMS 订阅等多站点导入时非空；BatchSkipped 是转换/
	// 校验失败被跳过的站点说明，确认弹窗展示。BatchLives 是
	// TVBox 配置 lives 里可导入的直播源（确认后 Dart 侧走
	// iptv 导入），BatchWarehouses 是多仓配置的配置地址
	// （Dart 侧弹窗选择后重新 prepare）。没有可装站源但有
	// lives/多仓/跳过说明时，prepareModule 返回一个无 token
	// 的占位信息承载这三者，而不是只抛错误。
	Batch           []nativeModuleInfo   `json:"batch,omitempty"`
	BatchSkipped    []string             `json:"batchSkipped,omitempty"`
	BatchLives      []convertedLive      `json:"batchLives,omitempty"`
	BatchWarehouses []convertedWarehouse `json:"batchWarehouses,omitempty"`
}

func moduleInfo(manifest ModuleManifest) nativeModuleInfo {
	var dynamic *nativeModuleDynamicHosts
	if cfg := manifest.DynamicHosts; cfg != nil {
		dynamic = &nativeModuleDynamicHosts{
			Mode:              cfg.Mode,
			Sources:           cfg.Sources,
			Max:               cfg.effectiveMax(),
			HTTPSOnly:         cfg.httpsOnly(),
			IncludeSubdomains: cfg.IncludeSubdomains,
		}
	}
	return nativeModuleInfo{
		ID:           manifest.ID,
		Name:         manifest.Name,
		Version:      manifest.Version,
		Description:  manifest.Description,
		API:          manifest.API,
		Hosts:        manifest.Hosts,
		DynamicHosts: dynamic,
		Capabilities: manifest.Capabilities,
		Adult:        *manifest.Adult,
		ConvertedFrom: manifest.ConvertedFrom,
	}
}

func (engine *nativeEngine) activeModuleDynamicHosts(module *jsModule) []string {
	if module == nil || module.manifest.DynamicHosts == nil {
		return nil
	}
	if p, ok := engine.downloader.provider(module.manifest.ID); ok {
		if active, ok := p.(*jsProvider); ok {
			return active.module.dynamicHostsSnapshot()
		}
	}
	return engine.downloader.readStoredDynamicHosts(module)
}

func (engine *nativeEngine) modules() ([]nativeModuleInfo, error) {
	entries, err := os.ReadDir(engine.downloader.moduleRoot())
	if errors.Is(err, os.ErrNotExist) {
		if registeredProviderSource(hongguoID) {
			return []nativeModuleInfo{hongguoModuleInfo()}, nil
		}
		return []nativeModuleInfo{}, nil
	}
	if err != nil {
		return nil, err
	}
	items := []nativeModuleInfo{}
	if registeredProviderSource(hongguoID) {
		items = append(items, hongguoModuleInfo())
	}
	for _, entry := range entries {
		if !entry.IsDir() || strings.HasPrefix(entry.Name(), ".") {
			continue
		}
		module, err := readModuleManifest(filepath.Join(engine.downloader.moduleRoot(), entry.Name()))
		if err != nil {
			items = append(items, nativeModuleInfo{ID: entry.Name(), Name: entry.Name(), Error: err.Error()})
			continue
		}
		backfillPlaceholderModuleName(filepath.Join(engine.downloader.moduleRoot(), entry.Name()), module)
		info := moduleInfo(module.manifest)
		if info.DynamicHosts != nil {
			info.DynamicHosts.Active = engine.activeModuleDynamicHosts(module)
		}
		if !registeredProviderSource(module.manifest.ID) {
			info.Error = "模块未能加载，详见诊断日志"
		}
		items = append(items, info)
	}
	return items, nil
}

func (engine *nativeEngine) prepareModule(ctx context.Context, file, address, indexed string, bundled bool, names ...string) (nativeModuleInfo, error) {
	if indexed == hongguoID && bundled {
		// 内置红果是原生 provider，重新加入只需清停用标记
		// 并重新注册，token 用固定哨兵值。
		info := hongguoModuleInfo()
		info.Token = hongguoInstallToken
		info.Installed = registeredProviderSource(hongguoID)
		return info, nil
	}
	var raw []byte
	var err error
	switch {
	case indexed != "":
		raw, err = engine.indexedModulePackage(ctx, indexed, bundled)
	case address != "":
		raw, err = engine.downloadModulePackage(ctx, address)
	default:
		raw, err = readModulePackage(file)
	}
	if err != nil {
		return nativeModuleInfo{}, err
	}
	packages := [][]byte{raw}
	convertSkipped := []string{}
	var extras *convertedConfigExtras
	if _, err := unpackModule(raw); err != nil && indexed == "" && !bytes.HasPrefix(raw, []byte("PK\x03\x04")) {
		// 非 zip 输入尝试转换安装：JS 爬虫源、DRpy 规则、MacCMS
		// 配置/接口、TVBox 配置 JSON（见 source_convert.go）。
		// 配置里的 CMS 直接转换，JS/PY 站点联网下载源文件后转换，
		// 无法转换的逐条列明原因，lives/多仓随结果返回；
		// 批量准备、一次确认、逐个安装。
		origin := file
		if address != "" {
			origin = address
		}
		manualName := ""
		if len(names) > 0 {
			manualName = names[0]
		}
		entries, configExtras, convertErr := convertSourcePackagesDetailedFull(raw, origin, manualName)
		if convertErr != nil {
			return nativeModuleInfo{}, convertErr
		}
		extras = configExtras
		entries = engine.resolveRemoteConvertedSites(ctx, entries)
		packages = packages[:0]
		for _, entry := range entries {
			switch {
			case entry.pkg != nil:
				packages = append(packages, entry.pkg)
			case entry.skipped != "":
				convertSkipped = append(convertSkipped, entry.skipped)
			}
		}
		if extras != nil {
			convertSkipped = append(convertSkipped, extras.Skipped...)
		}
		if len(convertSkipped) > 100 {
			convertSkipped = append(convertSkipped[:100],
				fmt.Sprintf("…另有 %d 项无法转换或未导入，原因同上类", len(convertSkipped)-100))
		}
	}
	folder := filepath.Join(engine.cacheDirectory, modulePackageFolder)
	if err := os.MkdirAll(folder, 0o700); err != nil {
		return nativeModuleInfo{}, err
	}
	if entries, err := os.ReadDir(folder); err == nil {
		cutoff := time.Now().Add(-modulePackageTTL)
		for _, entry := range entries {
			if info, err := entry.Info(); err == nil && info.ModTime().Before(cutoff) {
				_ = os.Remove(filepath.Join(folder, entry.Name()))
			}
		}
	}
	infos := []nativeModuleInfo{}
	skipped := append([]string{}, convertSkipped...)
	seen := map[string]bool{}
	for _, pkg := range packages {
		info, err := engine.stageModulePackage(folder, pkg, indexed)
		if err != nil {
			if len(packages) == 1 && len(convertSkipped) == 0 {
				return nativeModuleInfo{}, err
			}
			skipped = append(skipped, err.Error())
			continue
		}
		if seen[info.ID] {
			continue
		}
		seen[info.ID] = true
		infos = append(infos, info)
	}
	if len(infos) == 0 {
		if extras != nil {
			// TVBox 配置没有可装站源（全是 jar 站点、只有
			// lives、或多仓待选）：返回占位信息，确认弹窗
			// 逐项展示跳过原因并导入直播源/选择仓库。
			return nativeModuleInfo{
				Name:            "tvbox 配置",
				Description:     "TVBox 配置里没有可直接安装的站源。",
				Hosts:           []string{},
				Capabilities:    []string{},
				BatchSkipped:    skipped,
				BatchLives:      extras.Lives,
				BatchWarehouses: extras.Warehouses,
			}, nil
		}
		return nativeModuleInfo{}, fmt.Errorf("没有可安装的站源：%s", strings.Join(skipped, "；"))
	}
	primary := infos[0]
	if len(infos) > 1 {
		primary.Batch = infos
	}
	if len(skipped) > 0 {
		primary.BatchSkipped = skipped
	}
	if extras != nil {
		primary.BatchLives = extras.Lives
		primary.BatchWarehouses = extras.Warehouses
	}
	return primary, nil
}

// resolveRemoteConvertedSites 下载订阅里 JS/PY 站点的源文件并
// 转换（并发 8、单站 30 秒超时、大小上限同模块包），结果按原
// 顺序回填 entries：成功变 pkg，失败变 skipped 并写明原因。
// 单站失败不影响其他站点；ctx 取消时未完成的站点记为已取消。
func (engine *nativeEngine) resolveRemoteConvertedSites(ctx context.Context, entries []convertedEntry) []convertedEntry {
	remoteCount := 0
	for _, entry := range entries {
		if entry.remote != nil {
			remoteCount++
		}
	}
	if remoteCount == 0 {
		return entries
	}
	semaphore := make(chan struct{}, 8)
	var wait sync.WaitGroup
	for index := range entries {
		site := entries[index].remote
		if site == nil {
			continue
		}
		wait.Add(1)
		go func(index int, site *remoteConvertedSite) {
			defer wait.Done()
			select {
			case semaphore <- struct{}{}:
				defer func() { <-semaphore }()
			case <-ctx.Done():
				entries[index] = convertedEntry{skipped: siteSkipReason(site.name, remoteSiteKindLabel(site.kind), "导入已取消")}
				return
			}
			entries[index] = engine.convertRemoteSite(ctx, site)
		}(index, site)
	}
	wait.Wait()
	return entries
}

func remoteSiteKindLabel(kind string) string {
	switch kind {
	case "js":
		return "JS"
	case "py":
		return "PY"
	default:
		return "JS/PY"
	}
}

// convertRemoteSite 下载单个 JS/PY 源文件并转换成模块包。kind 与
// 内容不符时按内容兜底识别（如 .js 地址实际返回 PY 源）。
func (engine *nativeEngine) convertRemoteSite(ctx context.Context, site *remoteConvertedSite) convertedEntry {
	label := remoteSiteKindLabel(site.kind)
	skip := func(reason string) convertedEntry {
		return convertedEntry{skipped: siteSkipReason(site.name, label, reason)}
	}
	fetchCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	raw, err := engine.fetchLimited(fetchCtx, site.address, modulePackageBytes)
	if err != nil {
		if ctx.Err() != nil {
			return skip("导入已取消")
		}
		return skip("下载源文件失败：" + err.Error())
	}
	text := strings.TrimSpace(strings.TrimPrefix(string(raw), "\ufeff"))
	tryJS := func() ([]byte, error) {
		return convertJSSourceNamedSearchFrom(text, site.address, site.name, site.ext, site.searchable, site.convertedFrom)
	}
	tryPY := func() ([]byte, error) {
		manifest, code, ok, err := convertPythonSourceNamedExtSearchFrom(raw, site.ext, site.name, site.searchable, site.convertedFrom)
		if err != nil {
			return nil, err
		}
		if !ok {
			return nil, errors.New("未找到 class Spider，不是 TVBox Python 源")
		}
		return zipModulePackage(manifest, code)
	}
	var pkg []byte
	switch site.kind {
	case "py":
		pkg, err = tryPY()
		if err != nil && looksLikeJSSource(text) {
			pkg, err = tryJS()
		}
	case "js":
		pkg, err = tryJS()
		if err != nil && isPythonSource(text, site.address) {
			pkg, err = tryPY()
		}
	default: // auto：按内容识别
		switch {
		case isPythonSource(text, site.address):
			pkg, err = tryPY()
		case looksLikeJSSource(text):
			pkg, err = tryJS()
		default:
			return skip("下载到的内容不是 JS 爬虫/DRpy 规则/Python 源，无法转换")
		}
	}
	if err != nil {
		return skip(err.Error())
	}
	return convertedEntry{pkg: pkg}
}

// stageModulePackage 校验单个模块包并暂存到缓存目录，返回带
// 安装 token 的模块信息（确认后 installModule 按 token 安装）。
func (engine *nativeEngine) stageModulePackage(folder string, raw []byte, indexed string) (nativeModuleInfo, error) {
	module, err := unpackModule(raw)
	if err != nil {
		return nativeModuleInfo{}, err
	}
	if indexed != "" && module.manifest.ID != indexed {
		return nativeModuleInfo{}, fmt.Errorf("索引里的 %s 实际是模块 %s", indexed, module.manifest.ID)
	}
	if err := moduleConflict(module.manifest); err != nil {
		return nativeModuleInfo{}, err
	}
	token := make([]byte, 16)
	_, _ = rand.Read(token)
	info := moduleInfo(module.manifest)
	info.Token = hex.EncodeToString(token)
	if err := os.WriteFile(filepath.Join(folder, info.Token+".zip"), raw, 0o600); err != nil {
		return nativeModuleInfo{}, err
	}
	if installed, err := readModuleManifest(filepath.Join(engine.downloader.moduleRoot(), module.manifest.ID)); err == nil {
		info.Installed, info.Previous = true, installed.manifest.Version
	}
	return info, nil
}

const hongguoInstallToken = "hongguo-builtin"

func (engine *nativeEngine) installModule(token string) (map[string]any, error) {
	if token == hongguoInstallToken {
		d := engine.downloader
		loadedModules.Lock()
		defer loadedModules.Unlock()
		if err := d.markBundledRemoved(hongguoID, false); err != nil {
			return nil, err
		}
		d.registerHongguoLocked()
		if !registeredProviderSource(hongguoID) {
			return nil, errors.New("红果短剧未能启用，详见诊断日志")
		}
		return map[string]any{"source": hongguoID, "sources": engine.sourceList()}, nil
	}
	if !modulePackageToken.MatchString(token) {
		return nil, errors.New("安装包已失效，请重新选择")
	}
	staged := filepath.Join(engine.cacheDirectory, modulePackageFolder, token+".zip")
	raw, err := os.ReadFile(staged)
	if err != nil {
		return nil, errors.New("安装包已失效，请重新选择")
	}
	result, err := engine.installModuleBytes(raw, "")
	if err != nil {
		return nil, err
	}
	_ = os.Remove(staged)
	return result, nil
}

// installModuleBytes 校验并安装一个标准模块 zip：手动安装
// （暂存文件）与全量备份恢复（base64 包）共用。只取包内
// manifest.json/main.js 两项写入 moduleRoot/<id>/，zip 内
// 其余路径一律不落盘。expectedID 非空（全量恢复）时包内
// manifest id 必须与备份清单一致，防构造包冒名覆盖别的
// 模块、或两个包内层同 id 静默互相覆盖。
func (engine *nativeEngine) installModuleBytes(raw []byte, expectedID string) (map[string]any, error) {
	manifest, code, err := modulePackageFiles(raw)
	if err != nil {
		return nil, err
	}
	module, err := parseModule(manifest, code)
	if err != nil {
		return nil, err
	}
	if expectedID != "" && module.manifest.ID != expectedID {
		return nil, fmt.Errorf("模块包标识与备份清单不一致（清单 %s，包内 %s），未安装", expectedID, module.manifest.ID)
	}
	d := engine.downloader
	loadedModules.Lock()
	defer loadedModules.Unlock()
	if err := moduleConflict(module.manifest); err != nil {
		return nil, err
	}
	id := module.manifest.ID
	if err := d.writeModuleLocked(id, manifest, code); err != nil {
		return nil, err
	}
	if err := d.markBundledRemoved(id, false); err != nil {
		return nil, err
	}
	d.replaceModuleLocked(module)
	if !registeredProviderSource(id) {
		return nil, errors.New("模块已写入但未能加载，详见诊断日志")
	}
	return map[string]any{"source": id, "sources": engine.sourceList()}, nil
}

func (engine *nativeEngine) uninstallModule(name string) (map[string]any, error) {
	if name == "" || !filepath.IsLocal(name) || filepath.Base(name) != name || strings.HasPrefix(name, ".") {
		return nil, errors.New("模块标识无效")
	}
	d := engine.downloader
	loadedModules.Lock()
	defer loadedModules.Unlock()
	if err := os.RemoveAll(filepath.Join(d.moduleRoot(), name)); err != nil {
		return nil, err
	}
	d.removeModuleDynamicHosts(name)
	if err := d.markBundledRemoved(name, true); err != nil {
		return nil, err
	}
	d.reloadModuleLocked(name)
	return map[string]any{"sources": engine.sourceList()}, nil
}

func (d *Downloader) writeModuleLocked(id string, manifest, code []byte) error {
	root := d.moduleRoot()
	temporary := filepath.Join(root, "."+id+".installing")
	if err := os.RemoveAll(temporary); err != nil {
		return err
	}
	if err := os.MkdirAll(temporary, 0o700); err != nil {
		return err
	}
	defer os.RemoveAll(temporary)
	if err := os.WriteFile(filepath.Join(temporary, moduleManifest), manifest, 0o600); err != nil {
		return err
	}
	if err := os.WriteFile(filepath.Join(temporary, moduleEntry), code, 0o600); err != nil {
		return err
	}
	target := filepath.Join(root, id)
	// 旧目录先挪到 .old 暂存再换新：rename 失败时把旧版
	// 挪回，不出现「报告安装失败、旧版却已被删」。
	retired := filepath.Join(root, "."+id+".old")
	if err := os.RemoveAll(retired); err != nil {
		return err
	}
	hadTarget := false
	if _, err := os.Stat(target); err == nil {
		hadTarget = true
		if err := os.Rename(target, retired); err != nil {
			return err
		}
	}
	if err := os.Rename(temporary, target); err != nil {
		if hadTarget {
			_ = os.Rename(retired, target)
		}
		return err
	}
	_ = os.RemoveAll(retired)
	return nil
}

func (engine *nativeEngine) downloadModulePackage(ctx context.Context, address string) ([]byte, error) {
	parsed, err := url.Parse(strings.TrimSpace(address))
	if err != nil || (parsed.Scheme != "https" && parsed.Scheme != "http") || parsed.Host == "" {
		return nil, errors.New("请填写以 http:// 或 https:// 开头的安装包地址")
	}
	raw, err := engine.fetchLimited(ctx, punycodeAddress(parsed.String()), modulePackageBytes)
	if err != nil {
		return nil, fmt.Errorf("下载安装包失败：%w", err)
	}
	return raw, nil
}

func (engine *nativeEngine) fetchLimited(ctx context.Context, address string, limit int) ([]byte, error) {
	// 中文域名配置地址（如 tvbox.王二小放牛娃.top）先转 punycode，
	// Go 的 http 栈不会自动做 IDNA 转换。
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, punycodeAddress(address), nil)
	if err != nil {
		return nil, err
	}
	client := engine.downloader.client
	if client == nil {
		client = http.DefaultClient
	}
	response, err := client.Do(request)
	if err != nil {
		return nil, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("HTTP %d", response.StatusCode)
	}
	return readLimitedBody(response.Body, limit)
}

func readLimitedBody(reader io.Reader, limit int) ([]byte, error) {
	raw, err := io.ReadAll(io.LimitReader(reader, int64(limit)+1))
	if err != nil {
		return nil, err
	}
	if len(raw) > limit {
		if limit >= 1<<20 {
			return nil, fmt.Errorf("文件超过 %d MB", limit>>20)
		}
		return nil, fmt.Errorf("文件超过 %d KB", limit>>10)
	}
	return raw, nil
}

func readModulePackage(file string) ([]byte, error) {
	handle, err := os.Open(file)
	if err != nil {
		return nil, errors.New("无法读取所选文件")
	}
	defer handle.Close()
	raw, err := io.ReadAll(io.LimitReader(handle, modulePackageBytes+1))
	if err != nil {
		return nil, errors.New("无法读取所选文件")
	}
	if len(raw) > modulePackageBytes {
		return nil, fmt.Errorf("安装包超过 %d MB", modulePackageBytes>>20)
	}
	return raw, nil
}

func unpackModule(raw []byte) (*jsModule, error) {
	manifest, code, err := modulePackageFiles(raw)
	if err != nil {
		return nil, err
	}
	return parseModule(manifest, code)
}

func modulePackageFiles(raw []byte) (manifest, code []byte, err error) {
	archive, err := zip.NewReader(bytes.NewReader(raw), int64(len(raw)))
	if err != nil {
		return nil, nil, errors.New("安装包不是有效的 zip 文件")
	}
	files := map[string]*zip.File{}
	var prefixes []string
	for _, file := range archive.File {
		name := strings.TrimPrefix(strings.ReplaceAll(file.Name, `\`, "/"), "./")
		files[name] = file
		if name == moduleManifest {
			prefixes = append(prefixes, "")
		} else if folder, base := path.Split(name); base == moduleManifest && strings.Count(folder, "/") == 1 {
			prefixes = append(prefixes, folder)
		}
	}
	if len(prefixes) != 1 {
		return nil, nil, fmt.Errorf("安装包根目录或唯一的文件夹里应有 %s 和 %s", moduleManifest, moduleEntry)
	}
	if manifest, err = readPackageFile(files[prefixes[0]+moduleManifest], moduleManifestBytes); err != nil {
		return nil, nil, err
	}
	if code, err = readPackageFile(files[prefixes[0]+moduleEntry], moduleEntryBytes); err != nil {
		return nil, nil, err
	}
	return manifest, code, nil
}

func readPackageFile(file *zip.File, limit int) ([]byte, error) {
	if file == nil {
		return nil, fmt.Errorf("安装包里缺少 %s", moduleEntry)
	}
	if file.UncompressedSize64 > uint64(limit) {
		return nil, fmt.Errorf("%s 超过 %d KB", path.Base(file.Name), limit>>10)
	}
	reader, err := file.Open()
	if err != nil {
		return nil, fmt.Errorf("无法解压 %s", path.Base(file.Name))
	}
	defer reader.Close()
	data, err := io.ReadAll(io.LimitReader(reader, int64(limit)+1))
	if err != nil {
		return nil, fmt.Errorf("无法解压 %s", path.Base(file.Name))
	}
	if len(data) > limit {
		return nil, fmt.Errorf("%s 超过 %d KB", path.Base(file.Name), limit>>10)
	}
	return data, nil
}

// 含剧集/线路名：旧版全文正则误抓 name: "正片" 当源名，已装的
// 这类也要回填（用户长按改名是独立 override，不受影响）。
var placeholderModuleName = regexp.MustCompile(`(?i)^(gnoix js|python 源 [0-9a-f]{6}|js源-[0-9a-f]{4}|转换源|正片|全集|播放|默认线路|线路[一二三四五六七八九十0-9]+)$`)

// backfillPlaceholderModuleName 已装旧源占位名回填：从落盘 main.js
// 内嵌的原源码（JS config.source / PY base64）重新提取真实名，
// 写回 manifest；提取不到保持原样。
func backfillPlaceholderModuleName(directory string, module *jsModule) {
	if module == nil || !placeholderModuleName.MatchString(strings.TrimSpace(module.manifest.Name)) {
		return
	}
	raw, err := os.ReadFile(filepath.Join(directory, moduleEntry))
	if err != nil {
		return
	}
	code := string(raw)
	name := ""
	if start := strings.Index(code, "var __config = "); start >= 0 {
		rest := code[start+len("var __config = "):]
		if end := strings.Index(rest, ";\n"); end > 0 {
			var cfg convertedSourceConfig
			if json.Unmarshal([]byte(rest[:end]), &cfg) == nil && cfg.Source != "" {
				if n := extractJSName(cfg.Source, "", cfg.Kind); n != "" && !placeholderModuleName.MatchString(n) && n != "本地 JS 源" {
					name = n
				}
				if name == "" {
					// 原文件名已丢失（如 myzys.js），用站点域名首段
					// 兜底，与插件版显示的文件名一致。
					host := cfg.BaseURL
					if parsed, err := url.Parse(host); err == nil && parsed.Host != "" {
						host = parsed.Host
					}
					if host == "" && len(cfg.StaticHosts) > 0 {
						host = cfg.StaticHosts[0]
					}
					host = strings.TrimPrefix(strings.ToLower(host), "www.")
					if label := strings.Split(host, ".")[0]; len(label) >= 2 && !isGenericSourceName(label) {
						name = label
					}
				}
			}
		}
	}
	if name == "" {
		if match := regexp.MustCompile(`"([A-Za-z0-9+/=]{200,})"`).FindAllStringSubmatch(code, -1); match != nil {
			var joined strings.Builder
			for _, chunk := range match {
				joined.WriteString(chunk[1])
			}
			if decoded, err := base64.StdEncoding.DecodeString(joined.String()); err == nil {
				if n := pythonSourceName(decoded, ""); n != "" && n != "本地 PY 源" {
					name = n
				}
			}
		}
	}
	if name == "" {
		return
	}
	module.manifest.Name = name
	manifestRaw, err := os.ReadFile(filepath.Join(directory, moduleManifest))
	if err != nil {
		return
	}
	var manifestMap map[string]any
	if json.Unmarshal(manifestRaw, &manifestMap) != nil {
		return
	}
	manifestMap["name"] = name
	if out, err := json.MarshalIndent(manifestMap, "", "  "); err == nil {
		_ = os.WriteFile(filepath.Join(directory, moduleManifest), out, 0o644)
	}
}
