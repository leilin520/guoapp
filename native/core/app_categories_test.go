package core

import (
	"context"
	"reflect"
	"testing"
)

type categoryTestProvider struct {
	descriptor SourceDescriptor
	categories []Category
	calls      *int
}

func (p *categoryTestProvider) Descriptor() SourceDescriptor { return p.descriptor }
func (p *categoryTestProvider) Categories(context.Context, bool) ([]Category, error) {
	*p.calls++
	return p.categories, nil
}
func (p *categoryTestProvider) CatalogPage(context.Context, int, string) ([]Drama, bool, error) {
	return nil, false, nil
}
func (p *categoryTestProvider) Detail(context.Context, string) (Drama, []Chapter, error) {
	return Drama{}, nil, nil
}
func (p *categoryTestProvider) ResolveMedia(context.Context, Task) (ProviderMedia, error) {
	return ProviderMedia{}, nil
}

func categoryTestEngine(t *testing.T, id string, categories []Category, calls *int) *nativeEngine {
	t.Helper()
	descriptor := SourceDescriptor{ID: id}
	Register(descriptor, func(Host) Provider {
		return &categoryTestProvider{descriptor: descriptor, categories: categories, calls: calls}
	})
	t.Cleanup(func() { Unregister(id) })
	engine := &nativeEngine{
		downloader:     &Downloader{},
		cacheDirectory: t.TempDir(),
	}
	t.Cleanup(engine.cancelPendingCatalogFlush)
	return engine
}

func TestNativeCategoriesUseSourceCategoriesOnly(t *testing.T) {
	calls := 0
	want := []Category{{ID: "movie", Name: "电影"}, {ID: "tv", Name: "电视剧"}}
	engine := categoryTestEngine(t, "categorytest-plain", want, &calls)
	for range 2 {
		got, err := engine.nativeCategories(context.Background(), "categorytest-plain", false)
		if err != nil {
			t.Fatal(err)
		}
		if !reflect.DeepEqual(got, want) {
			t.Fatalf("categories = %+v, want %+v (no synthetic 全部)", got, want)
		}
	}
	if calls != 1 {
		t.Fatalf("provider categories called %d times, want 1 (cached)", calls)
	}
}

func TestNativeCategoriesKeepSourceOwnAll(t *testing.T) {
	calls := 0
	want := []Category{{Name: "全部"}, {ID: "movie", Name: "电影"}}
	engine := categoryTestEngine(t, "categorytest-own-all", want, &calls)
	for range 2 {
		got, err := engine.nativeCategories(context.Background(), "categorytest-own-all", false)
		if err != nil {
			t.Fatal(err)
		}
		if !reflect.DeepEqual(got, want) {
			t.Fatalf("categories = %+v, want source-own %+v", got, want)
		}
	}
	if calls != 1 {
		t.Fatalf("provider categories called %d times, want 1 (cached)", calls)
	}
}

func TestNativeCategoriesMigrateLegacyCache(t *testing.T) {
	calls := 0
	engine := categoryTestEngine(t, "categorytest-legacy", []Category{{ID: "tv", Name: "电视剧"}}, &calls)
	// 旧版缓存：合成「全部」打头，后面是源分类（源自带「全部」也在其中）。
	engine.categoryOptions = map[string][]Category{
		"categorytest-legacy": {{Name: "全部"}, {Name: "全部"}, {ID: "movie", Name: "电影"}},
	}
	engine.categoryVersions = map[string]string{"categorytest-legacy": ""}
	want := []Category{{Name: "全部"}, {ID: "movie", Name: "电影"}}
	for range 2 {
		got, err := engine.nativeCategories(context.Background(), "categorytest-legacy", false)
		if err != nil {
			t.Fatal(err)
		}
		if !reflect.DeepEqual(got, want) {
			t.Fatalf("migrated categories = %+v, want %+v", got, want)
		}
	}
	if calls != 0 {
		t.Fatalf("provider categories called %d times, want 0 (migrated cache)", calls)
	}
}
