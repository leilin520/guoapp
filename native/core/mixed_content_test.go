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
