package core

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

func buildSegments(prefix string, count int, seconds float64) string {
	var builder strings.Builder
	for i := 0; i < count; i++ {
		fmt.Fprintf(&builder, "#EXTINF:%.3f,\n%s_%03d.ts\n", seconds, prefix, i)
	}
	return builder.String()
}

func TestFilterHLSAdsRemovesMidrollDiscontinuityBlock(t *testing.T) {
	raw := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		buildSegments("main_a", 10, 6) +
		"#EXT-X-DISCONTINUITY\n" +
		buildSegments("ad", 3, 4) +
		"#EXT-X-DISCONTINUITY\n" +
		buildSegments("main_b", 10, 6) +
		"#EXT-X-ENDLIST\n"

	filtered := FilterHLSAds(raw, "https://cdn.example/video/index.m3u8")
	if strings.Contains(filtered, "ad_000.ts") || strings.Contains(filtered, "#EXT-X-DISCONTINUITY") {
		t.Fatalf("midroll ad was not stripped:\n%s", filtered)
	}
	if !strings.Contains(filtered, "main_a_009.ts") || !strings.Contains(filtered, "main_b_000.ts") {
		t.Fatalf("main segments were unexpectedly dropped:\n%s", filtered)
	}
	if got := M3u8Duration(filtered); got.Seconds() != 120 {
		t.Fatalf("expected 120s duration after filtering, got %v", got)
	}
}

func TestFilterHLSAdsRemovesForeignPrerollAd(t *testing.T) {
	raw := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		"#EXTINF:5.000,\nhttps://ads.example/promo/01.ts\n" +
		"#EXTINF:5.000,\nhttps://ads.example/promo/02.ts\n" +
		"#EXT-X-DISCONTINUITY\n" +
		buildSegments("main", 20, 6) +
		"#EXT-X-ENDLIST\n"

	filtered := FilterHLSAds(raw, "https://cdn.example/video/index.m3u8")
	// 片头删段后会补 EXT-X-DISCONTINUITY-SEQUENCE，只查独立的
	// DISCONTINUITY 行是否残留。
	if strings.Contains(filtered, "ads.example") || strings.Contains(filtered, "#EXT-X-DISCONTINUITY\n") {
		t.Fatalf("foreign preroll ad was not stripped:\n%s", filtered)
	}
	if !strings.Contains(filtered, "main_000.ts") || !strings.Contains(filtered, "main_019.ts") {
		t.Fatalf("main segments missing:\n%s", filtered)
	}
}

func TestFilterHLSAdsPreservesEncryptionAcrossRemovedAd(t *testing.T) {
	raw := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		"#EXT-X-KEY:METHOD=AES-128,URI=\"main.key\"\n" +
		buildSegments("main_a", 10, 6) +
		"#EXT-X-DISCONTINUITY\n" +
		"#EXT-X-KEY:METHOD=NONE\n" +
		buildSegments("ad", 2, 5) +
		"#EXT-X-DISCONTINUITY\n" +
		"#EXT-X-KEY:METHOD=AES-128,URI=\"main.key\"\n" +
		buildSegments("main_b", 10, 6) +
		"#EXT-X-ENDLIST\n"

	filtered := FilterHLSAds(raw, "https://cdn.example/video/index.m3u8")
	if strings.Contains(filtered, "ad_000.ts") || strings.Contains(filtered, "METHOD=NONE") {
		t.Fatalf("ad or ad key leaked:\n%s", filtered)
	}
	if !strings.Contains(filtered, "#EXT-X-KEY:METHOD=AES-128,URI=\"main.key\"") {
		t.Fatalf("main encryption key missing:\n%s", filtered)
	}
}

func TestFilterHLSAdsRestoresInheritedKeyWhenAdCarriesKeyTag(t *testing.T) {
	raw := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		"#EXT-X-KEY:METHOD=AES-128,URI=\"k1.key\"\n" +
		buildSegments("main_a", 10, 6) +
		"#EXT-X-DISCONTINUITY\n" +
		"#EXT-X-KEY:METHOD=AES-128,URI=\"k2.key\"\n" +
		buildSegments("ad", 2, 5) +
		"#EXT-X-DISCONTINUITY\n" +
		buildSegments("main_b", 10, 6) +
		"#EXT-X-ENDLIST\n"

	filtered := FilterHLSAds(raw, "https://cdn.example/video/index.m3u8")
	if strings.Contains(filtered, "ad_000.ts") {
		t.Fatalf("ad was not stripped:\n%s", filtered)
	}
	k2Pos := strings.Index(filtered, "k2.key")
	mainBPos := strings.Index(filtered, "main_b_000.ts")
	if k2Pos < 0 || k2Pos > mainBPos {
		t.Fatalf("inherited key for main_b was lost:\n%s", filtered)
	}
}

func TestFilterHLSAdsKeepsNormalEqualLengthBlocksAndLiveStreams(t *testing.T) {
	equalBlocks := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		buildSegments("p1", 3, 5) +
		"#EXT-X-DISCONTINUITY\n" +
		buildSegments("p2", 3, 5) +
		"#EXT-X-DISCONTINUITY\n" +
		buildSegments("p3", 3, 5) +
		"#EXT-X-ENDLIST\n"
	if got := FilterHLSAds(equalBlocks, "https://cdn.example/video/index.m3u8"); got != equalBlocks {
		t.Fatalf("equal-length legitimate blocks should not be modified:\n%s", got)
	}

	live := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		buildSegments("main_a", 10, 6) +
		"#EXT-X-DISCONTINUITY\n" +
		buildSegments("ad", 2, 4) +
		"#EXT-X-DISCONTINUITY\n" +
		buildSegments("main_b", 10, 6)
	if got := FilterHLSAds(live, "https://cdn.example/live/index.m3u8"); got != live {
		t.Fatalf("live playlist without ENDLIST should not be modified")
	}

	sameOriginOutro := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		buildSegments("main", 20, 6) +
		"#EXT-X-DISCONTINUITY\n" +
		buildSegments("outro", 2, 5) +
		"#EXT-X-ENDLIST\n"
	if got := FilterHLSAds(sameOriginOutro, "https://cdn.example/video/index.m3u8"); got != sameOriginOutro {
		t.Fatalf("same-origin outro block should not be removed:\n%s", got)
	}
}

func TestStreamAndDownloadRespectFilterHLSAdsSetting(t *testing.T) {
	raw := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		buildSegments("main_a", 10, 6) +
		"#EXT-X-DISCONTINUITY\n" +
		buildSegments("ad", 2, 5) +
		"#EXT-X-DISCONTINUITY\n" +
		buildSegments("main_b", 10, 6) +
		"#EXT-X-ENDLIST\n"

	dir := t.TempDir()
	legacy := `{"proxyMode":"auto","proxyUrl":"","catalogConcurrency":3,"downloadConcurrency":2,"downloadBySource":false}`
	if err := os.WriteFile(filepath.Join(dir, "resource-settings.json"), []byte(legacy), 0600); err != nil {
		t.Fatal(err)
	}
	engine, err := newNativeEngine(dir, filepath.Join(dir, "cache"), filepath.Join(dir, "downloads"))
	if err != nil {
		t.Fatal(err)
	}
	if !engine.resourceSettings().FilterHLSAds {
		t.Fatal("legacy resource-settings.json without filterHlsAds should default to true")
	}

	media := ProviderMedia{URL: "https://cdn.example/video/index.m3u8", Playlist: raw}
	bundleFiltered, err := engine.downloads.downloadBundle(context.Background(), media, 0)
	if err != nil {
		t.Fatal(err)
	}
	if len(bundleFiltered.assets) != 20 {
		t.Fatalf("expected 20 main assets when filtering is enabled, got %d", len(bundleFiltered.assets))
	}

	stream, err := engine.streamServer()
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = stream.server.Close() })
	entryURL, token := stream.nativeOpen("test", media)
	t.Cleanup(func() { stream.nativeRelease(token) })
	client := &http.Client{Timeout: 2 * time.Second}
	fetchPlaylist := func() string {
		t.Helper()
		resp, err := client.Get(entryURL)
		if err != nil {
			t.Fatal(err)
		}
		defer resp.Body.Close()
		body, err := io.ReadAll(resp.Body)
		if err != nil {
			t.Fatal(err)
		}
		return string(body)
	}

	if got := fetchPlaylist(); strings.Contains(got, "#EXT-X-DISCONTINUITY") || strings.Count(got, "#EXTINF:") != 20 {
		t.Fatalf("stream proxy should strip ad segments when enabled:\n%s", got)
	}

	updated := engine.resourceSettings()
	updated.FilterHLSAds = false
	if _, err := engine.saveResourceSettings(updated); err != nil {
		t.Fatal(err)
	}
	if got := fetchPlaylist(); !strings.Contains(got, "#EXT-X-DISCONTINUITY") || strings.Count(got, "#EXTINF:") != 22 {
		t.Fatalf("stream proxy should keep all segments when filtering is disabled:\n%s", got)
	}

	bundleUnfiltered, err := engine.downloads.downloadBundle(context.Background(), media, 0)
	if err != nil {
		t.Fatal(err)
	}
	if len(bundleUnfiltered.assets) != 22 {
		t.Fatalf("expected 22 assets when filtering is disabled, got %d", len(bundleUnfiltered.assets))
	}
}

func TestFilterHLSAdsRemovesLongForeignPrerollAndFixesImplicitIV(t *testing.T) {
	// 40s 异源片头广告（旧阈值下会被当正片）+ AES-128 隐式 IV。
	raw := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		"#EXT-X-MEDIA-SEQUENCE:100\n" +
		buildSegments("https://ads.example/promo/ad", 8, 5) +
		"#EXT-X-DISCONTINUITY\n" +
		"#EXT-X-KEY:METHOD=AES-128,URI=\"main.key\"\n" +
		buildSegments("main", 40, 6) +
		"#EXT-X-ENDLIST\n"
	filtered := FilterHLSAds(raw, "https://cdn.example/video/index.m3u8")
	if strings.Contains(filtered, "ads.example") {
		t.Fatalf("long foreign preroll ad was not stripped:\n%s", filtered)
	}
	// 首个保留段原序号 108，KEY 必须带显式 IV=0x6c；显式 IV
	// 对后续段生效，第二段必须重发 IV=0x6d，不能沿用首段 IV。
	if !strings.Contains(filtered, "IV=0x0000000000000000000000000000006c") {
		t.Fatalf("implicit IV was not pinned to original sequence:\n%s", filtered)
	}
	if !strings.Contains(filtered, "IV=0x0000000000000000000000000000006d") {
		t.Fatalf("second kept segment did not get its own implicit IV:\n%s", filtered)
	}
	if !strings.Contains(filtered, "#EXT-X-DISCONTINUITY-SEQUENCE:1") {
		t.Fatalf("discontinuity sequence not corrected:\n%s", filtered)
	}
}

func TestFilterHLSAdsRemovesCueMarkedBlock(t *testing.T) {
	raw := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		buildSegments("main_a", 20, 6) +
		"#EXT-X-DISCONTINUITY\n#EXT-X-CUE-OUT:30\n" +
		buildSegments("insert", 5, 6) +
		"#EXT-X-CUE-IN\n#EXT-X-DISCONTINUITY\n" +
		buildSegments("main_b", 20, 6) +
		"#EXT-X-ENDLIST\n"
	filtered := FilterHLSAds(raw, "https://cdn.example/video/index.m3u8")
	if strings.Contains(filtered, "insert_000.ts") {
		t.Fatalf("cue-marked ad block was not stripped:\n%s", filtered)
	}
	if !strings.Contains(filtered, "main_b_000.ts") {
		t.Fatalf("main segments missing:\n%s", filtered)
	}
}

func TestFilterHLSAdsRemovesSpliceWithoutDiscontinuity(t *testing.T) {
	// 无 DISCONTINUITY 的异源关键词中插：靠域名/路径突变识别。
	foreign := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		buildSegments("main_a", 20, 6) +
		buildSegments("https://ads.example.net/promo/ad", 3, 5) +
		buildSegments("main_b", 20, 6) +
		"#EXT-X-ENDLIST\n"
	filtered := FilterHLSAds(foreign, "https://cdn.example/video/index.m3u8")
	if strings.Contains(filtered, "ads.example.net") ||
		!strings.Contains(filtered, "main_b_000.ts") {
		t.Fatalf("foreign splice ad was not stripped:\n%s", filtered)
	}
	if got := M3u8Duration(filtered); got.Seconds() != 240 {
		t.Fatalf("expected 240s after splice removal, got %v", got)
	}

	// 同域名广告目录 + KEY 变化 + 分片时长异常。
	sameHost := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		"#EXT-X-KEY:METHOD=AES-128,URI=\"main.key\"\n" +
		buildSegments("main_a", 20, 6) +
		"#EXT-X-KEY:METHOD=AES-128,URI=\"ad.key\"\n" +
		buildSegments("https://cdn.example/ads/seg", 4, 2) +
		"#EXT-X-KEY:METHOD=AES-128,URI=\"main.key\"\n" +
		buildSegments("main_b", 20, 6) +
		"#EXT-X-ENDLIST\n"
	filtered = FilterHLSAds(sameHost, "https://cdn.example/video/index.m3u8")
	if strings.Contains(filtered, "/ads/") || strings.Contains(filtered, "ad.key") ||
		!strings.Contains(filtered, "main_b_000.ts") {
		t.Fatalf("same-host splice ad was not stripped:\n%s", filtered)
	}

	// 同目录同域名，仅文件名模板带广告词。
	sameScope := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		buildSegments("main_a", 20, 6) +
		buildSegments("ad", 3, 6) +
		buildSegments("main_b", 20, 6) +
		"#EXT-X-ENDLIST\n"
	filtered = FilterHLSAds(sameScope, "https://cdn.example/video/index.m3u8")
	if strings.Contains(filtered, "ad_000.ts") ||
		!strings.Contains(filtered, "main_b_000.ts") {
		t.Fatalf("same-scope splice ad was not stripped:\n%s", filtered)
	}

	// 已知广告投放域名片头（路径无广告词）。
	knownHost := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		buildSegments("https://securepubads.g.doubleclick.net/gampad/seg", 3, 5) +
		buildSegments("main", 30, 6) +
		"#EXT-X-ENDLIST\n"
	filtered = FilterHLSAds(knownHost, "https://cdn.example/video/index.m3u8")
	if strings.Contains(filtered, "doubleclick") ||
		!strings.Contains(filtered, "main_000.ts") {
		t.Fatalf("known ad host preroll was not stripped:\n%s", filtered)
	}
}

func TestFilterHLSAdsKeepsLegitimateSplices(t *testing.T) {
	// 多 CDN 逐片轮换：异源但模板/时长一致、无关键词，不删。
	var alternating strings.Builder
	alternating.WriteString("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n")
	for i := 0; i < 40; i++ {
		host := "cdn-a.example"
		if i%2 == 1 {
			host = "cdn-b.example"
		}
		fmt.Fprintf(&alternating, "#EXTINF:6.000,\nhttps://%s/video/main_%03d.ts\n", host, i)
	}
	alternating.WriteString("#EXT-X-ENDLIST\n")
	if got := FilterHLSAds(alternating.String(), "https://cdn-a.example/video/index.m3u8"); got != alternating.String() {
		t.Fatalf("multi-CDN alternating segments should not be modified:\n%s", got)
	}

	// 同域名片头 logo / 片尾：路径不同但无广告信号，不删。
	introOutro := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		buildSegments("https://cdn.example/intro/logo", 2, 4) +
		buildSegments("main", 30, 6) +
		buildSegments("https://cdn.example/outro/end", 2, 5) +
		"#EXT-X-ENDLIST\n"
	if got := FilterHLSAds(introOutro, "https://cdn.example/video/index.m3u8"); got != introOutro {
		t.Fatalf("legitimate intro/outro should not be modified:\n%s", got)
	}

	// 正片分段换 KEY（part2）：KEY 变化不算广告信号，不删。
	keyRotation := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		"#EXT-X-KEY:METHOD=AES-128,URI=\"k1.key\"\n" +
		buildSegments("main_a", 15, 6) +
		"#EXT-X-KEY:METHOD=AES-128,URI=\"k2.key\"\n" +
		buildSegments("part", 5, 6) +
		"#EXT-X-KEY:METHOD=AES-128,URI=\"k1.key\"\n" +
		buildSegments("main_b", 15, 6) +
		"#EXT-X-ENDLIST\n"
	if got := FilterHLSAds(keyRotation, "https://cdn.example/video/index.m3u8"); got != keyRotation {
		t.Fatalf("legitimate key rotation should not be modified:\n%s", got)
	}

	// 启发式候选总量超过三成：整批放弃，原样返回。
	var many strings.Builder
	many.WriteString("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n")
	for i := 0; i < 4; i++ {
		many.WriteString(buildSegments(fmt.Sprintf("main_%d", i), 4, 6))
		many.WriteString(buildSegments("https://ads.example.net/promo/ad", 3, 5))
	}
	many.WriteString(buildSegments("main_end", 4, 6))
	many.WriteString("#EXT-X-ENDLIST\n")
	if got := FilterHLSAds(many.String(), "https://cdn.example/video/index.m3u8"); got != many.String() {
		t.Fatalf("heuristic removal over ratio cap should keep playlist:\n%s", got)
	}
}

func TestFilterHLSAdsLiveCueSegments(t *testing.T) {
	// 直播片头广告：删段后 MEDIA-SEQUENCE 前移，
	// DISCONTINUITY-SEQUENCE 同步修正，标记行清掉。
	leading := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		"#EXT-X-MEDIA-SEQUENCE:100\n" +
		"#EXT-X-CUE-OUT:12\n" +
		buildSegments("ad", 2, 6) +
		"#EXT-X-CUE-IN\n#EXT-X-DISCONTINUITY\n" +
		buildSegments("main", 6, 6)
	filtered := FilterHLSAds(leading, "https://cdn.example/live/index.m3u8")
	if strings.Contains(filtered, "ad_000.ts") || strings.Contains(filtered, "CUE") {
		t.Fatalf("live leading ad was not stripped:\n%s", filtered)
	}
	if !strings.Contains(filtered, "#EXT-X-MEDIA-SEQUENCE:102") ||
		!strings.Contains(filtered, "#EXT-X-DISCONTINUITY-SEQUENCE:1") ||
		!strings.Contains(filtered, "main_000.ts") {
		t.Fatalf("live sequence numbers were not corrected:\n%s", filtered)
	}

	// 直播 DATERANGE SCTE35 中插：拼接处保留一处 DISCONTINUITY。
	daterange := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		"#EXT-X-MEDIA-SEQUENCE:50\n" +
		buildSegments("main_a", 4, 6) +
		"#EXT-X-DISCONTINUITY\n" +
		"#EXT-X-DATERANGE:ID=\"ad1\",CLASS=\"com.apple.hls.interstitial\",PLANNED-DURATION=12,SCTE35-OUT=0xFC\n" +
		buildSegments("insert", 2, 6) +
		"#EXT-X-DATERANGE:ID=\"ad1\",SCTE35-IN=0xFC\n" +
		"#EXT-X-DISCONTINUITY\n" +
		buildSegments("main_b", 4, 6)
	filtered = FilterHLSAds(daterange, "https://cdn.example/live/index.m3u8")
	if strings.Contains(filtered, "insert_000.ts") ||
		strings.Contains(filtered, "DATERANGE") ||
		!strings.Contains(filtered, "main_b_000.ts") {
		t.Fatalf("live daterange ad was not stripped:\n%s", filtered)
	}
	if count := strings.Count(filtered, "#EXT-X-DISCONTINUITY\n"); count != 1 {
		t.Fatalf("expected one discontinuity at live splice, got %d:\n%s", count, filtered)
	}
	if !strings.Contains(filtered, "#EXT-X-MEDIA-SEQUENCE:50") {
		t.Fatalf("media sequence should not move for midroll removal:\n%s", filtered)
	}

	// 只有 CUE-OUT 带时长、没有 CUE-IN：按时长自动结束区间。
	expiry := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		buildSegments("main_a", 4, 6) +
		"#EXT-X-CUE-OUT:12\n" +
		buildSegments("ad", 2, 6) +
		buildSegments("main_b", 4, 6)
	filtered = FilterHLSAds(expiry, "https://cdn.example/live/index.m3u8")
	if strings.Contains(filtered, "ad_000.ts") ||
		!strings.Contains(filtered, "main_b_000.ts") {
		t.Fatalf("cue-out duration expiry failed:\n%s", filtered)
	}

	// CUE-OUT-CONT 已播完：后面的都是正片，不删。
	elapsed := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		buildSegments("main_a", 4, 6) +
		"#EXT-X-CUE-OUT-CONT:ElapsedTime=12,Duration=12\n" +
		buildSegments("main_b", 4, 6)
	if got := FilterHLSAds(elapsed, "https://cdn.example/live/index.m3u8"); got != elapsed {
		t.Fatalf("elapsed cue-out-cont should keep playlist:\n%s", got)
	}

	// 广告占直播窗口大半：比例上限保护，原样返回。
	mostlyAd := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		buildSegments("main_a", 2, 6) +
		"#EXT-X-CUE-OUT:36\n" +
		buildSegments("ad", 6, 6) +
		"#EXT-X-CUE-IN\n" +
		buildSegments("main_b", 1, 6)
	if got := FilterHLSAds(mostlyAd, "https://cdn.example/live/index.m3u8"); got != mostlyAd {
		t.Fatalf("live playlist mostly ad should be kept:\n%s", got)
	}
}

func TestFilterHLSAdsRemovesVodCueWithoutDiscontinuity(t *testing.T) {
	raw := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		buildSegments("main_a", 20, 6) +
		"#EXT-X-CUE-OUT:30\n" +
		buildSegments("insert", 5, 6) +
		"#EXT-X-CUE-IN\n" +
		buildSegments("main_b", 20, 6) +
		"#EXT-X-ENDLIST\n"
	filtered := FilterHLSAds(raw, "https://cdn.example/video/index.m3u8")
	if strings.Contains(filtered, "insert_000.ts") || strings.Contains(filtered, "CUE") ||
		!strings.Contains(filtered, "main_b_000.ts") {
		t.Fatalf("vod cue ad without discontinuity was not stripped:\n%s", filtered)
	}
}

func TestFilterHLSAdsLiveStrongSignalSpliceWithoutCue(t *testing.T) {
	// 直播无 CUE 标记的异源广告拼接：关键词 + 异域名 +
	// 模板突变，正片占窗口一半以上，删并保留拼接处
	// DISCONTINUITY，MEDIA-SEQUENCE 不动（中插删除）。
	raw := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		"#EXT-X-MEDIA-SEQUENCE:50\n" +
		buildSegments("main_a", 4, 6) +
		"#EXT-X-DISCONTINUITY\n" +
		buildSegments("https://ads.example.net/promo/ad", 2, 5) +
		"#EXT-X-DISCONTINUITY\n" +
		buildSegments("main_b", 4, 6)
	filtered := FilterHLSAds(raw, "https://cdn.example/live/index.m3u8")
	if strings.Contains(filtered, "ads.example.net") ||
		!strings.Contains(filtered, "main_b_000.ts") {
		t.Fatalf("live foreign splice ad was not stripped:\n%s", filtered)
	}
	if !strings.Contains(filtered, "#EXT-X-MEDIA-SEQUENCE:50") {
		t.Fatalf("media sequence should not move for midroll removal:\n%s", filtered)
	}
	if count := strings.Count(filtered, "#EXT-X-DISCONTINUITY\n"); count != 1 {
		t.Fatalf("expected one discontinuity at live splice, got %d:\n%s", count, filtered)
	}

	// 已知广告域名片头（路径无广告词）：删后序号前移。
	known := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		"#EXT-X-MEDIA-SEQUENCE:100\n" +
		buildSegments("https://securepubads.g.doubleclick.net/gampad/seg", 2, 5) +
		"#EXT-X-DISCONTINUITY\n" +
		buildSegments("main", 6, 6)
	filtered = FilterHLSAds(known, "https://cdn.example/live/index.m3u8")
	if strings.Contains(filtered, "doubleclick") ||
		!strings.Contains(filtered, "#EXT-X-MEDIA-SEQUENCE:102") ||
		!strings.Contains(filtered, "main_000.ts") {
		t.Fatalf("live known-ad-host preroll was not stripped:\n%s", filtered)
	}

	// 误杀防护：异源但无关键词、模板一致（多 CDN 轮换）
	// 不删；同域名广告目录在直播里也不猜。
	legit := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		"#EXT-X-MEDIA-SEQUENCE:50\n" +
		buildSegments("main_a", 4, 6) +
		buildSegments("https://cdn-b.example/live/main_b", 2, 6) +
		buildSegments("main_c", 4, 6)
	if got := FilterHLSAds(legit, "https://cdn.example/live/index.m3u8"); got != legit {
		t.Fatalf("live multi-CDN segments should not be modified:\n%s", got)
	}
	sameHost := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		buildSegments("main_a", 4, 6) +
		buildSegments("https://cdn.example/ads/ad", 2, 5) +
		buildSegments("main_b", 4, 6)
	if got := FilterHLSAds(sameHost, "https://cdn.example/live/index.m3u8"); got != sameHost {
		t.Fatalf("live same-host splice should not be guessed:\n%s", got)
	}
}

func TestFilterHLSAdsCueOutWithoutCueInTrimsAtMainReturn(t *testing.T) {
	// CUE-OUT 无时长、无 CUE-IN：广告后 DISCONTINUITY 回到
	// 正片 scope/模板即截断，不连正片一起删（点播）。
	raw := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		buildSegments("main_a", 20, 6) +
		"#EXT-X-DISCONTINUITY\n#EXT-X-CUE-OUT\n" +
		buildSegments("https://ads.example.net/promo/ad", 3, 5) +
		"#EXT-X-DISCONTINUITY\n" +
		buildSegments("main_b", 20, 6) +
		"#EXT-X-ENDLIST\n"
	filtered := FilterHLSAds(raw, "https://cdn.example/video/index.m3u8")
	if strings.Contains(filtered, "ads.example.net") ||
		!strings.Contains(filtered, "main_b_000.ts") ||
		!strings.Contains(filtered, "main_b_019.ts") {
		t.Fatalf("cue overrun trim failed:\n%s", filtered)
	}

	// 直播片头 CUE-OUT 无时长无 CUE-IN：靠全表 dominant
	// scope 截断，序号前移被删片数。
	live := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		"#EXT-X-MEDIA-SEQUENCE:100\n" +
		"#EXT-X-CUE-OUT\n" +
		buildSegments("https://ads.example.net/promo/ad", 2, 5) +
		"#EXT-X-DISCONTINUITY\n" +
		buildSegments("main", 6, 6)
	filtered = FilterHLSAds(live, "https://cdn.example/live/index.m3u8")
	if strings.Contains(filtered, "ads.example.net") ||
		!strings.Contains(filtered, "#EXT-X-MEDIA-SEQUENCE:102") ||
		!strings.Contains(filtered, "main_000.ts") {
		t.Fatalf("live cue overrun trim failed:\n%s", filtered)
	}
}

func TestFilterHLSAdsInterstitialDaterangeStripsMarkerOnly(t *testing.T) {
	// interstitial 资产不在主列表分片里：只删 DATERANGE
	// 标记行，其后正片分片一片不删。
	raw := "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:10\n" +
		buildSegments("main_a", 10, 6) +
		"#EXT-X-DATERANGE:ID=\"ad1\",CLASS=\"com.apple.hls.interstitial\",START-DATE=\"2026-12-27T00:00:00Z\",DURATION=30,X-ASSET-URI=\"https://ads.example/asset.m3u8\"\n" +
		buildSegments("main_b", 10, 6) +
		"#EXT-X-ENDLIST\n"
	filtered := FilterHLSAds(raw, "https://cdn.example/video/index.m3u8")
	if strings.Contains(filtered, "DATERANGE") ||
		strings.Contains(filtered, "asset.m3u8") {
		t.Fatalf("interstitial marker was not stripped:\n%s", filtered)
	}
	if !strings.Contains(filtered, "main_b_000.ts") ||
		M3u8Duration(filtered).Seconds() != 120 {
		t.Fatalf("main segments after interstitial were dropped:\n%s", filtered)
	}
}

func TestFilterHLSAdsSameHostPrerollAdDirectory(t *testing.T) {
	// 同域名 /ads/ 片头广告（无 DISCONTINUITY、无 KEY 变化）：
	// 广告词 + 模板突变 + 目录突变，删；同域名 logo 片头
	// 无广告词，不删（已有 intro/outro 用例覆盖后者）。
	raw := "#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:10\n" +
		buildSegments("https://cdn.example/ads/preroll", 3, 5) +
		buildSegments("main", 30, 6) +
		"#EXT-X-ENDLIST\n"
	filtered := FilterHLSAds(raw, "https://cdn.example/video/index.m3u8")
	if strings.Contains(filtered, "/ads/") ||
		!strings.Contains(filtered, "main_000.ts") {
		t.Fatalf("same-host preroll ad was not stripped:\n%s", filtered)
	}
	if got := M3u8Duration(filtered).Seconds(); got != 180 {
		t.Fatalf("expected 180s after preroll removal, got %v", got)
	}
}

func TestFilterHLSAdsHugePlaylistPassesThrough(t *testing.T) {
	raw := "#EXTM3U\n" + strings.Repeat("#EXTINF:4,\nseg.ts\n", 40000) + "#EXT-X-ENDLIST\n"
	if got := FilterHLSAds(raw, "https://cdn.example/index.m3u8"); got != raw {
		t.Fatal("超大播放列表应原样放行")
	}
}
