package core

import (
	"errors"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"time"
)

func nativeTreeSize(root string) int64 {
	var total int64
	_ = filepath.WalkDir(root, func(_ string, entry fs.DirEntry, err error) error {
		if err != nil || entry.IsDir() || entry.Type()&os.ModeSymlink != 0 {
			return nil
		}
		if info, err := entry.Info(); err == nil {
			total += info.Size()
		}
		return nil
	})
	return total
}

func nativeClearDirectory(directory string) []string {
	entries, err := os.ReadDir(directory)
	if err != nil {
		if os.IsNotExist(err) {
			return nil
		}
		return []string{directory + "：" + err.Error()}
	}
	var leftover []string
	for _, entry := range entries {
		path := filepath.Join(directory, entry.Name())
		// 先改名隔离再删：冷启动清缓存超时后删除在后台
		// 继续，用户已开始播放写入的新分片落在原路径，
		// 不会被续删一并删掉。残留的隔离目录直接删。
		target := path
		if !strings.HasPrefix(entry.Name(), ".yingguo-clearing-") {
			staged := filepath.Join(directory,
				".yingguo-clearing-"+strconv.FormatInt(time.Now().UnixNano(), 10)+"-"+entry.Name())
			if err := os.Rename(path, staged); err == nil {
				target = staged
			}
		}
		if err := os.RemoveAll(target); err != nil {
			leftover = append(leftover, path+"："+err.Error())
		}
	}
	return leftover
}

func (cache *nativeCoverCache) clear() {
	cache.scanMu.Lock()
	defer cache.scanMu.Unlock()
	cache.mu.Lock()
	defer cache.mu.Unlock()
	_ = os.RemoveAll(cache.directory)
	cache.entries = map[string]nativeCoverEntry{}
	cache.size = 0
	cache.scanned = true
	cache.dirReady = false
	cache.memory = map[string]nativeMemoryCover{}
	cache.memorySize = 0
}

func (engine *nativeEngine) cacheBytes() int64 {
	return nativeTreeSize(engine.cacheDirectory)
}

// nativeResolvedPath 尽量解析符号链接后再比对目录归属：
// 缓存目录若是软链指向数据/下载目录，字面路径比对看不
// 出来，清缓存会误删源、收藏、历史、下载与设置。
func nativeResolvedPath(path string) string {
	if resolved, err := filepath.EvalSymlinks(path); err == nil {
		return resolved
	}
	return filepath.Clean(path)
}

// nativeCacheHolds 判断 path 是否落在缓存目录内（含相等）；
// path 为空（未初始化）不算落入。
func nativeCacheHolds(cache, path string) bool {
	if path == "" {
		return false
	}
	return nativePathInside(cache, nativeResolvedPath(path))
}

func (engine *nativeEngine) clearCache() error {
	engine.downloads.mu.Lock()
	root := engine.downloads.root
	engine.downloads.mu.Unlock()
	// 只清已知缓存目录本身：空路径/文件系统根一律拒绝；
	// 数据目录（源/收藏/历史/设置）或下载目录落在缓存内
	// （含软链指向）也拒绝，宁可不清也不误删。
	cache := nativeResolvedPath(engine.cacheDirectory)
	if engine.cacheDirectory == "" || !filepath.IsAbs(cache) ||
		cache == filepath.Dir(cache) ||
		nativeCacheHolds(cache, engine.directory) || nativeCacheHolds(cache, root) {
		return errors.New("缓存目录包含应用数据，无法清理")
	}
	engine.mu.Lock()
	engine.cancelPendingCatalogFlush()
	engine.catalogDiskVersion++
	catalogVersion := engine.catalogDiskVersion
	engine.mu.Unlock()
	engine.catalogWriteMu.Lock()
	defer engine.catalogWriteMu.Unlock()
	if catalogVersion > engine.catalogWrittenVersion {
		engine.catalogWrittenVersion = catalogVersion
	}
	if engine.downloader != nil {
		rankings := &engine.downloader.rankings
		rankings.mu.Lock()
		rankings.version++
		rankingVersion := rankings.version
		rankings.mu.Unlock()
		rankings.writeMu.Lock()
		defer rankings.writeMu.Unlock()
		if rankingVersion > rankings.writtenVersion {
			rankings.writtenVersion = rankingVersion
		}
	}
	engine.covers.clear()
	if leftover := nativeClearDirectory(engine.cacheDirectory); len(leftover) > 0 {
		return errors.New("部分缓存正在使用，未能全部清理")
	}
	return nil
}

func (engine *nativeEngine) deleteAllData() ([]string, error) {
	manager := engine.downloads
	engine.mu.Lock()
	defer engine.mu.Unlock()
	engine.cancelPendingCatalogFlush()
	engine.catalogDiskVersion++
	catalogVersion := engine.catalogDiskVersion
	engine.catalogWriteMu.Lock()
	defer engine.catalogWriteMu.Unlock()
	if catalogVersion > engine.catalogWrittenVersion {
		engine.catalogWrittenVersion = catalogVersion
	}
	engine.providerStatesSaved = nil
	if engine.downloader != nil {
		rankings := &engine.downloader.rankings
		rankings.mu.Lock()
		rankings.version++
		rankingVersion := rankings.version
		rankings.mu.Unlock()
		rankings.writeMu.Lock()
		defer rankings.writeMu.Unlock()
		if rankingVersion > rankings.writtenVersion {
			rankings.writtenVersion = rankingVersion
		}
	}
	manager.mu.Lock()
	if manager.moving {
		manager.mu.Unlock()
		return nil, errors.New("下载目录正在处理，请稍后重试")
	}
	if len(manager.converting) > 0 {
		manager.mu.Unlock()
		return nil, errors.New("请等待下载的分集处理完成后再删除")
	}
	manager.moving = true
	for _, cancel := range manager.active {
		cancel()
	}
	root := manager.root
	manager.mu.Unlock()
	manager.workers.Wait()
	if engine.covers != nil {
		engine.covers.clear()
	}
	var leftover []string
	if filepath.IsAbs(root) && filepath.Dir(root) != root {
		if err := os.RemoveAll(root); err != nil {
			leftover = append(leftover, root+"："+err.Error())
		}
	}
	leftover = append(leftover, nativeClearDirectory(engine.cacheDirectory)...)
	leftover = append(leftover, nativeClearDirectory(engine.directory)...)
	return leftover, nil
}
