package core

import (
	"context"
	"strings"
	"testing"
)

func TestComicModuleManifestAndPages(t *testing.T) {
	directory := writeTestModule(t, `{
		"id":"comictest","name":"漫画测试","runtime":"js","api":1,"adult":false,
		"hosts":["img.example.invalid"],"capabilities":["search","comic","library"],
		"comic":true,"image":true,"coverAspect":"portrait"
	}`, `
module.exports = {
  categories() { return [{ id: "all", name: "全部" }]; },
  catalogPage() { return { items: [], hasMore: false }; },
  detail(sourceId) {
    return {
      drama: { id: host.dramaId(sourceId), source: host.source, sourceId: sourceId, title: "测试漫画" },
      chapters: [{ id: host.chapterId(sourceId, "1"), source: host.source, title: "第1话", currentEpisode: 1, pageUrl: "https://img.example.invalid/c/1" }]
    };
  },
  comicPages(task) {
    if (!task.chapter || task.chapter.pageUrl.indexOf("/c/1") < 0) throw new Error("chapter missing");
    return { pages: [
      { url: "https://img.example.invalid/1.jpg", referer: "https://img.example.invalid/" },
      { url: "https://img.example.invalid/2.jpg", bands: 10 },
      { url: "javascript:alert(1)" },
      "https://img.example.invalid/3.jpg",
      { url: "https://img.example.invalid/4.jpg", bands: 999 }
    ] };
  },
  resolveMedia() { throw new Error("漫画模块不支援播放"); }
};`)
	module, err := readModule(directory)
	if err != nil {
		t.Fatal(err)
	}
	descriptor := module.descriptor()
	if !descriptor.Comic || !descriptor.Image {
		t.Fatalf("descriptor comic/image = %v/%v", descriptor.Comic, descriptor.Image)
	}
	p := module.provider(&moduleTestHost{})
	comic, ok := providerAs[ComicProvider](p)
	if !ok {
		t.Fatal("declared comic capability is missing")
	}
	_, chapters, err := p.Detail(context.Background(), "book1")
	if err != nil || len(chapters) != 1 {
		t.Fatalf("detail chapters = %v, %v", chapters, err)
	}
	pages, err := comic.ComicPages(context.Background(), Task{
		DramaID: "comictest:book1", Chapter: chapters[0], Index: 1,
	})
	if err != nil || len(pages) != 4 ||
		!strings.HasSuffix(pages[0].URL, "/1.jpg") || pages[0].Referer == "" ||
		pages[1].Bands != 10 || !strings.HasSuffix(pages[2].URL, "/3.jpg") ||
		pages[3].Bands != 0 {
		t.Fatalf("pages = %+v, %v", pages, err)
	}
}

// 混合源（影视+图文/漫画）只声明 comic 能力供图集取页、
// 不带 comic/image 标记：descriptor 不能置 Comic，否则
// 影视/电台整源被送进漫画详情（One 2.0.6 回归）。
func TestMixedModuleComicCapabilityIsNotPureComic(t *testing.T) {
	directory := writeTestModule(t, `{
		"id":"mixedtest","name":"混合测试","runtime":"js","api":1,"adult":false,
		"hosts":["img.example.invalid"],"capabilities":["search","comic"]
	}`, `
module.exports = {
  categories() { return [{ id: "all", name: "影视" }]; },
  catalogPage() { return { items: [], hasMore: false }; },
  detail(sourceId) {
    return {
      drama: { id: host.dramaId(sourceId), source: host.source, sourceId: sourceId, title: "测试影视", contentKind: "video" },
      chapters: [{ id: host.chapterId(sourceId, "1"), source: host.source, title: "播放", currentEpisode: 1 }]
    };
  },
  comicPages() { return { pages: [{ url: "https://img.example.invalid/1.jpg" }] }; },
  resolveMedia() { throw new Error("unused"); }
};`)
	module, err := readModule(directory)
	if err != nil {
		t.Fatal(err)
	}
	if module.descriptor().Comic {
		t.Fatal("mixed module with only comic capability must not be pure comic")
	}
	if _, ok := providerAs[ComicProvider](module.provider(&moduleTestHost{})); !ok {
		t.Fatal("declared comic capability is missing")
	}
}
