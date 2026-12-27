package core

import (
	"context"
	"strings"
	"testing"
)

type hongguoFakeHost struct {
	Host
	pages map[string]string
}

func (h *hongguoFakeHost) FetchText(ctx context.Context, request TextRequest) (TextResponse, error) {
	for suffix, body := range h.pages {
		if strings.Contains(request.URL, suffix) {
			return TextResponse{Body: body, URL: request.URL}, nil
		}
	}
	return TextResponse{}, context.DeadlineExceeded
}

func TestHongguoCatalogDetailAndSearchFallback(t *testing.T) {
	host := &hongguoFakeHost{pages: map[string]string{
		"/category/real-drama": `<script>window._ROUTER_DATA = {"loaderData":{"category_layout":{},"category_real":{"recommendList":[{"series_id":"s1","series_name":"剧一","series_cover":"https://img.example/1.jpg","series_intro":"简介","episode_cnt":12,"episode_right_text":"全12集"}]}}};</script>`,
		"/detail":              `<script>window._ROUTER_DATA = {"loaderData":{"detail_layout":{},"detail_s1":{"seriesDetail":{"series_id":"s1","series_name":"剧一","series_cover":"https://img.example/1.jpg","series_intro":"简介","episode_cnt":12,"vid_list":["v1","v2"],"episode_right_text":"全12集"}}}};</script>`,
		"/api/search/result":   `{"searchList":[{"name":"剧一","video_data":{"series_id":"s1","series_cover":"https://img.example/1.jpg","episode_cnt":12}}]}`,
	}}
	provider := &hongguoProvider{host: host}
	ctx := context.Background()

	categories, err := provider.Categories(ctx, false)
	if err != nil || len(categories) != 4 || categories[0].Name != "真人剧" {
		t.Fatalf("categories = %+v, %v", categories, err)
	}
	items, _, err := provider.CatalogPage(ctx, 1, "human")
	if err != nil || len(items) != 1 || items[0].ID != "hongguo:s1" || items[0].SourceID != "s1" {
		t.Fatalf("catalog = %+v, %v", items, err)
	}
	drama, chapters, err := provider.Detail(ctx, "s1")
	if err != nil || drama.Title != "剧一" || len(chapters) != 2 ||
		chapters[0].ID != "hongguo:s1:v1" || chapters[0].VideoURL != "v1" || !chapters[0].VIP {
		t.Fatalf("detail = %+v %+v, %v", drama, chapters, err)
	}
	found, _, err := provider.Search(ctx, 1, "剧一")
	if err != nil || len(found) != 1 || found[0].SourceID != "s1" {
		t.Fatalf("search = %+v, %v", found, err)
	}
}

func TestHongguoBundledEnableDisableReinstall(t *testing.T) {
	engine := &nativeEngine{
		downloader:     &Downloader{cfg: Config{dataDir: t.TempDir()}},
		cacheDirectory: t.TempDir(),
	}
	d := engine.downloader
	t.Cleanup(func() {
		loadedModules.Lock()
		Unregister(hongguoID)
		delete(loadedModules.ids, hongguoID)
		loadedModules.Unlock()
	})
	ctx := context.Background()

	d.loadModules()
	if !nativeSourceAvailable(hongguoID) {
		t.Fatal("hongguo not registered by default")
	}
	modules, err := engine.modules()
	if err != nil || len(modules) != 1 || modules[0].ID != hongguoID {
		t.Fatalf("modules = %+v, %v", modules, err)
	}
	if _, err := engine.uninstallModule(hongguoID); err != nil {
		t.Fatal(err)
	}
	if nativeSourceAvailable(hongguoID) {
		t.Fatal("hongguo still registered after uninstall")
	}
	d.loadModules()
	if nativeSourceAvailable(hongguoID) {
		t.Fatal("disabled hongguo came back on load")
	}
	info, err := engine.prepareModule(ctx, "", "", hongguoID, true)
	if err != nil || info.Token != hongguoInstallToken {
		t.Fatalf("prepare = %+v, %v", info, err)
	}
	if _, err := engine.installModule(info.Token); err != nil {
		t.Fatal(err)
	}
	if !nativeSourceAvailable(hongguoID) || d.removedBundledModules()[hongguoID] {
		t.Fatal("hongguo not re-enabled after reinstall")
	}
	found := false
	for _, entry := range bundledIndexEntries() {
		if entry.ID == hongguoID && entry.Bundled && entry.Category == "drama" {
			found = true
		}
	}
	if !found {
		t.Fatal("hongguo missing from bundled entries")
	}
}

func TestModuleIndexPathAndUnsupportedKinds(t *testing.T) {
	hash := strings.Repeat("a", 64)
	raw := []byte(`{"format":1,"modules":[
		{"id":"sub","name":"Sub","version":"1.0.0","api":1,"adult":false,"repo":"zhao-zg/guoapp-modules","tag":"v1.0.0","sha256":{"manifest.json":"` + hash + `","main.js":"` + hash + `"},"category":"video","kind":"video","path":"sub"},
		{"id":"comic1","name":"Comic","version":"1.0.0","api":1,"adult":false,"repo":"zhao-zg/guoapp-modules","tag":"v1.0.0","sha256":{"manifest.json":"` + hash + `","main.js":"` + hash + `"},"category":"comic","kind":"comic","path":"comic1"},
		{"id":"gallery1","name":"Gallery","version":"1.0.0","api":1,"adult":true,"repo":"zhao-zg/guoapp-modules","tag":"v1.0.0","sha256":{"manifest.json":"` + hash + `","main.js":"` + hash + `"},"category":"gallery","kind":"comic","path":"gallery1"},
		{"id":"novel1","name":"Novel","version":"1.0.0","api":1,"adult":false,"repo":"zhao-zg/guoapp-modules","tag":"v1.0.0","sha256":{"manifest.json":"` + hash + `","main.js":"` + hash + `"},"category":"novel","kind":"novel","path":"novel1"},
		{"id":"evil","name":"Evil","version":"1.0.0","api":1,"adult":false,"repo":"zhao-zg/guoapp-modules","tag":"v1.0.0","sha256":{"manifest.json":"` + hash + `","main.js":"` + hash + `"},"path":"../evil"}
	]}`)
	entries, err := parseModuleIndex(raw)
	if err != nil || len(entries) != 4 || entries[0].Path != "sub" || entries[0].Unsupported ||
		entries[1].ID != "comic1" || entries[1].Unsupported ||
		entries[2].ID != "gallery1" || entries[2].Unsupported ||
		entries[3].ID != "novel1" || !entries[3].Unsupported {
		t.Fatalf("entries = %+v, %v", entries, err)
	}
}
