package core

import "testing"

func TestNativeContentKindByCategory(t *testing.T) {
	cases := map[string]string{
		"影视": "video", "点播": "video", "图文": "gallery",
		"阅读": "text", "电台": "audio", "写真": "gallery",
		"漫画": "comic", "漫剧": "video", "动漫": "video",
	}
	for category, want := range cases {
		got := nativeContentKind(Drama{CategoryName: category})
		if got != want {
			t.Fatalf("%s: got %s want %s", category, got, want)
		}
	}
	if got := nativeContentKind(Drama{ContentKind: "manga"}); got != "comic" {
		t.Fatalf("explicit manga: %s", got)
	}
	// 分类先于徽标：影视/动漫带改编徽标仍是视频。
	for _, drama := range []Drama{
		{CategoryName: "影视", Badge: "小说改编"},
		{CategoryName: "动漫", Badge: "漫画改编"},
		{CategoryName: "电影", Badge: "写真"},
	} {
		if got := nativeContentKind(drama); got != "video" {
			t.Fatalf("%+v: got %s want video", drama, got)
		}
	}
	if explicitContentKind("video") != "video" || explicitContentKind("") != "" {
		t.Fatal("explicitContentKind must distinguish explicit video from absent")
	}
}

func TestNativeImageList(t *testing.T) {
	images := nativeImageList([]any{
		"https://img.example.invalid/a.jpg",
		"//img.example.invalid/b.jpg",
		"https://img.example.invalid/a.jpg",
		"not-a-url",
	})
	if len(images) != 2 {
		t.Fatalf("images=%v", images)
	}
}
