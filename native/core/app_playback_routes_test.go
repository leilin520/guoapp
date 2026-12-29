package core

import (
	"context"
	"net/http"
	"net/url"
	"testing"
	"time"
)

func TestPlaybackReopensUnreachableLoopback(t *testing.T) {
	ctx := context.Background()
	engine := &nativeEngine{downloader: &Downloader{}}
	stream, err := engine.streamServer()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = stream.server.Close() })

	choice := nativePlaybackChoices(ProviderMedia{
		URL:      "https://media.example/index.m3u8",
		Playlist: "#EXTM3U\n#EXTINF:4,\nsegment.ts\n#EXT-X-ENDLIST",
	}, 0)
	before, err := engine.nativeOpenPlayback(ctx, choice)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { engine.nativeReleasePlayback(before.Session) })
	if err := stream.server.Close(); err != nil {
		t.Fatal(err)
	}

	after, err := engine.nativeOpenPlayback(ctx, choice)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { engine.nativeReleasePlayback(after.Session) })
	oldURL, _ := url.Parse(before.URL)
	newURL, _ := url.Parse(after.URL)
	if oldURL.Host == newURL.Host {
		t.Fatalf("播放继续使用失效端口 %s", oldURL.Host)
	}
	client := &http.Client{Timeout: time.Second}
	response, err := client.Get(after.URL)
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		t.Fatalf("新监听返回 HTTP %d", response.StatusCode)
	}
}

func TestPlaybackChoicesSanitizeUntrustedMedia(t *testing.T) {
	variants := make([]ProviderMedia, 0, 64)
	for i := 0; i < 64; i++ {
		variants = append(variants, ProviderMedia{
			URL:     "https://media.example/v" + string(rune('a'+i%26)) + ".m3u8?i=" + string(rune('0'+i/26)),
			Referer: "https://site.example/\r\nX-Injected: 1",
		})
	}
	choice := nativePlaybackChoices(ProviderMedia{
		URL:      "https://media.example/main.m3u8",
		Referer:  "https://site.example/watch",
		Variants: variants,
	}, 0)
	if len(choice.media) == 0 || len(choice.media) > nativeMaxRouteOptions {
		t.Fatalf("线路数未钳制: %d", len(choice.media))
	}
	if choice.media[0].Referer != "https://site.example/watch" {
		t.Fatalf("正常 Referer 被误伤: %q", choice.media[0].Referer)
	}
	for _, option := range choice.media[1:] {
		if option.Referer != "" {
			t.Fatalf("CRLF Referer 未丢弃: %q", option.Referer)
		}
	}
	bad := nativePlaybackChoices(ProviderMedia{
		URL:      "https://media.example/main.m3u8",
		Playlist: string(make([]byte, nativeMaxPlaylistBytes+1)),
	}, 0)
	if len(bad.media) != 0 {
		t.Fatal("巨型 Playlist 线路未丢弃")
	}
}
