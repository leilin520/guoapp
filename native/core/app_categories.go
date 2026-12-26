package core

import (
	"context"
	"errors"
	"strings"
)

type Category struct {
	ID   string `json:"id"`
	Name string `json:"name"`
}

func nativeCatalogKey(source, category string) string {
	source = canonicalProviderSource(source)
	if category = strings.TrimSpace(category); category != "" {
		return source + "|" + category
	}
	return source
}

func ValidNativeCategory(source, category string) bool {
	if category == "" {
		return true
	}
	if len(category) > 128 || strings.ContainsAny(category, "|/\\\x00\r\n") {
		return false
	}
	if descriptor, ok := registeredDescriptor(source); ok {
		return descriptor.ValidCategory != nil && descriptor.ValidCategory(category)
	}
	return false
}

func ValidNativeSearchCategory(source, category string) bool {
	if category == "" {
		return true
	}
	if len(category) > 128 || strings.ContainsAny(category, "|/\\\x00\r\n") {
		return false
	}
	if descriptor, ok := registeredDescriptor(source); ok {
		for _, item := range descriptor.SearchCategories {
			if item.ID == category {
				return true
			}
		}
	}
	return false
}

// 分类只用站源本身给的，不合成「全部」：源自带 id 为空的
// 「全部/首页」分类原样保留。旧版缓存会在源分类前合成一个
// {id:"", name:"全部"}，与源自带的长得一样，靠版本标记区分：
// 旧缓存去掉打头的合成项即是源分类，迁移后按新标记存回。
const categoryCacheMark = "|own-categories"

func (engine *nativeEngine) nativeCategories(ctx context.Context, source string, force bool) ([]Category, error) {
	source = canonicalProviderSource(source)
	p, ok := engine.downloader.provider(source)
	if !ok {
		return nil, errors.New("请选择有效站源")
	}
	moduleVersion := providerModuleVersion(p)
	version := moduleVersion + categoryCacheMark
	engine.mu.Lock()
	cached := append([]Category{}, engine.categoryOptions[source]...)
	stored := engine.categoryVersions[source]
	engine.mu.Unlock()
	if !force && len(cached) > 0 {
		if stored == version {
			return cached, nil
		}
		if stored == moduleVersion && cached[0].ID == "" && cached[0].Name == "全部" {
			if migrated := cached[1:]; len(migrated) > 0 {
				engine.rememberCategories(source, version, migrated)
				return migrated, nil
			}
		}
	}
	categories, err := p.Categories(ctx, force)
	if errors.Is(err, ErrCategoriesIncomplete) {
		return categories, nil
	}
	if err != nil {
		return nil, err
	}
	if len(categories) == 0 {
		return nil, errors.New("站源暂未返回内容分类，请稍后重试")
	}
	engine.rememberCategories(source, version, categories)
	return categories, nil
}

func (engine *nativeEngine) rememberCategories(source, version string, categories []Category) {
	engine.mu.Lock()
	if engine.categoryOptions == nil {
		engine.categoryOptions = map[string][]Category{}
	}
	if engine.categoryVersions == nil {
		engine.categoryVersions = map[string]string{}
	}
	engine.categoryOptions[source] = categories
	engine.categoryVersions[source] = version
	if engine.downloader.isIncognito(source) {
		engine.markIncognitoSourceLocked(source)
		engine.mu.Unlock()
		return
	}
	engine.mu.Unlock()
	engine.scheduleCatalogDiskWrite()
}

func providerModuleVersion(p Provider) string {
	if module, ok := p.(*jsProvider); ok {
		return module.module.manifest.Version
	}
	return ""
}
