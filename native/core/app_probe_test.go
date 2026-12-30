package core

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestProbeMediaDirectAndHLS(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		switch request.URL.Path {
		case "/movie.mp4":
			writer.Header().Set("Content-Type", "video/mp4")
			_, _ = writer.Write([]byte(strings.Repeat("\x00\x00\x00\x18ftypmp42", 4096)))
		case "/index.m3u8":
			writer.Header().Set("Content-Type", "application/vnd.apple.mpegurl")
			_, _ = writer.Write([]byte("#EXTM3U\n#EXTINF:4,\nseg1.ts\n#EXT-X-ENDLIST\n"))
		case "/seg1.ts":
			writer.Header().Set("Content-Type", "video/mp2t")
			_, _ = writer.Write([]byte(strings.Repeat("\x47", 65536)))
		case "/page.html":
			writer.Header().Set("Content-Type", "text/html")
			_, _ = writer.Write([]byte("<html>not media</html>"))
		default:
			http.NotFound(writer, request)
		}
	}))
	defer server.Close()
	engine := &nativeEngine{downloader: &Downloader{client: server.Client()}}

	for _, path := range []string{"/movie.mp4", "/index.m3u8"} {
		_, speed, err := engine.probeMedia(
			context.Background(), "test",
			ProviderMedia{URL: server.URL + path},
		)
		if err != nil || speed <= 0 {
			t.Fatalf("probe %s: speed=%d err=%v", path, speed, err)
		}
	}
	if _, _, err := engine.probeMedia(
		context.Background(), "test",
		ProviderMedia{URL: server.URL + "/page.html"},
	); err == nil {
		t.Fatal("probe html page: want error")
	}
	if _, _, err := engine.probeMedia(
		context.Background(), "test",
		ProviderMedia{URL: server.URL + "/missing.mp4"},
	); err == nil {
		t.Fatal("probe 404: want error")
	}
}

func TestSanitizePlayLines(t *testing.T) {
	chapter := Chapter{ID: "1"}
	if lines := sanitizePlayLines([]PlayLine{{Name: "only", Chapters: []Chapter{chapter}}}); lines != nil {
		t.Fatalf("single line = %v, want nil", lines)
	}
	lines := sanitizePlayLines([]PlayLine{
		{Name: " A ", Chapters: []Chapter{chapter}},
		{Name: "empty"},
		{Chapters: []Chapter{chapter}},
	})
	if len(lines) != 2 || lines[0].Name != "A" || lines[1].Name != "播放源2" {
		t.Fatalf("lines = %+v", lines)
	}
}

func TestSelectPlaybackRouteByIndex(t *testing.T) {
	engine := &nativeEngine{downloader: &Downloader{client: http.DefaultClient}}
	choice := nativePlaybackChoices(ProviderMedia{
		Name: "线路A",
		URL:  "https://media.example/a.m3u8",
		Variants: []ProviderMedia{
			{Name: "线路B", URL: "https://media.example/b.m3u8"},
		},
	}, 0)
	plan, err := engine.nativeOpenPlayback(context.Background(), choice)
	if err != nil {
		t.Fatal(err)
	}
	defer engine.nativeReleasePlayback(plan.Session)
	if plan.RouteName != "线路A" || len(plan.Routes) != 2 || plan.Routes[1] != "线路B" {
		t.Fatalf("plan routes = %q %v", plan.RouteName, plan.Routes)
	}
	next, err := engine.nativeSelectPlayback(context.Background(), plan.Session, 1)
	if err != nil {
		t.Fatal(err)
	}
	defer engine.nativeReleasePlayback(next.Session)
	if next.RouteIndex != 1 || next.RouteName != "线路B" {
		t.Fatalf("selected = %d %q", next.RouteIndex, next.RouteName)
	}
	if _, err := engine.nativeSelectPlayback(context.Background(), next.Session, 5); err == nil {
		t.Fatal("select out of range: want error")
	}
}

func TestReadProbeBodyEarlyStop(t *testing.T) {
	media := strings.Repeat("\x47", nativeProbeLimit)
	// 已耗时超过早停门槛的慢线路：采到 128KB 即停。
	body, err := readProbeBody(
		strings.NewReader(media), "video/mp2t",
		time.Now().Add(-time.Second),
	)
	if err != nil || len(body) != nativeProbeEarlyStopBytes {
		t.Fatalf("media early stop: len=%d err=%v", len(body), err)
	}
	// 播放列表必须读全，不早停。
	playlist := "#EXTM3U\n" + strings.Repeat("#EXTINF:4,\nseg.ts\n", 20000)
	body, err = readProbeBody(
		strings.NewReader(playlist), "application/vnd.apple.mpegurl",
		time.Now().Add(-time.Second),
	)
	if err != nil || len(body) != min(len(playlist), nativeProbeLimit) {
		t.Fatalf("playlist full read: len=%d err=%v", len(body), err)
	}
	// 快线路（未到耗时门槛）读满上限，口径不变。
	body, err = readProbeBody(
		strings.NewReader(media), "video/mp2t", time.Now(),
	)
	if err != nil || len(body) != nativeProbeLimit {
		t.Fatalf("fast media full read: len=%d err=%v", len(body), err)
	}
}
