package core

import (
	"context"
	"strings"
	"testing"
)

const testLXSource = `/*!
 * @name 测试聚合音源
 * @description 五平台测试
 * @version 1.2.3
 */
const { EVENT_NAMES, request, on, send, utils } = globalThis.lx
on(EVENT_NAMES.request, ({ action, source, info }) => {
  if (action !== 'musicUrl') return Promise.reject(new Error('action not support: ' + action))
  const digest = utils.crypto.md5(info.musicInfo.songmid)
  return new Promise((resolve, reject) => {
    request('https://api.example.invalid/url?source=' + source + '&type=' + info.type + '&digest=' + digest, (err, resp) => {
      if (err) return reject(err)
      resolve(resp.body.url)
    })
  })
})
send(EVENT_NAMES.inited, {
  status: true,
  openDevTools: false,
  sources: {
    wy: { name: '网易云音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k', 'flac'] },
    kw: { name: '酷我音乐', type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k'] },
  },
})`

type lxTestHost struct {
	moduleTestHost
}

func (host *lxTestHost) Fetch(_ context.Context, request HTTPRequest) (HTTPResponse, error) {
	host.requests = append(host.requests, request)
	body := `{"code":404}`
	switch {
	case strings.Contains(request.URL, "cloudsearch"):
		body = `{"result":{"songs":[{"id":123,"name":"走马","ar":[{"name":"陈粒"}],"al":{"name":"如也","id":9,"picUrl":"https://p1.music.126.net/x.jpg"},"dt":236000}]}}`
	case strings.Contains(request.URL, "song/lyric"):
		body = `{"lrc":{"lyric":"[00:01.00]走马"}}`
	case strings.Contains(request.URL, "playlist/detail"):
		body = `{"result":{"tracks":[{"id":123,"name":"走马","artists":[{"name":"陈粒"}],"album":{"name":"如也","picUrl":"https://p1.music.126.net/x.jpg"},"duration":236000}]}}`
	case strings.Contains(request.URL, "api.example.invalid"):
		body = `{"url":"https://media.example.invalid/song.mp3"}`
	}
	return HTTPResponse{
		Status: 200,
		Header: map[string][]string{"Content-Type": {"application/json"}},
		Body:   []byte(body),
		URL:    request.URL,
	}, nil
}

func TestConvertLXSource(t *testing.T) {
	if !looksLikeLXSource(testLXSource) {
		t.Fatal("LX source not detected")
	}
	if looksLikeLXSource(testSpiderSource) {
		t.Fatal("spider source misdetected as LX")
	}
	raw, err := convertSourcePackage([]byte(testLXSource), "3.js")
	if err != nil {
		t.Fatal(err)
	}
	module, err := unpackModule(raw)
	if err != nil {
		t.Fatal(err)
	}
	manifest := module.manifest
	if manifest.Name != "测试聚合音源" || manifest.Version != "1.2.3" || manifest.ConvertedFrom != "lx" {
		t.Fatalf("manifest = %+v", manifest)
	}
	if !strings.HasPrefix(manifest.ID, "lx-") {
		t.Fatalf("id = %q", manifest.ID)
	}

	// 落盘后走完整链：分类（声明平台）/搜索（网易云命中）/
	// 详情（音质线路+歌词）/取链（Promise handler + lx.request）。
	manifestJSON, code, err := modulePackageFiles(raw)
	if err != nil {
		t.Fatal(err)
	}
	directory := writeTestModule(t, string(manifestJSON), string(code))
	loaded, err := readModule(directory)
	if err != nil {
		t.Fatal(err)
	}
	provider := loaded.provider(&lxTestHost{})
	ctx := context.Background()
	categories, err := provider.Categories(ctx, false)
	if err != nil || len(categories) != 2 || categories[0].ID != "wy" || categories[1].ID != "kw" {
		t.Fatalf("categories = %v, %v", categories, err)
	}
	searcher, ok := providerAs[Searcher](provider)
	if !ok {
		t.Fatal("declared search capability is missing")
	}
	found, _, err := searcher.Search(ctx, 1, "走马")
	if err != nil || len(found) != 1 || found[0].Title != "走马" || found[0].ContentKind != "audio" {
		t.Fatalf("search = %+v, %v", found, err)
	}
	drama, chapters, lines, err := provider.DetailLines(ctx, found[0].SourceID)
	if err != nil || drama.Title != "走马" || len(chapters) != 1 || len(lines) != 3 {
		t.Fatalf("detail = %+v, %d chapters, %d lines, %v", drama, len(chapters), len(lines), err)
	}
	if lines[0].Name != "320k" || !strings.Contains(chapters[0].Lyric, "走马") {
		t.Fatalf("lines/lyric = %+v / %q", lines, chapters[0].Lyric)
	}
	media, err := provider.ResolveMedia(ctx, Task{Chapter: chapters[0]})
	if err != nil || media.URL != "https://media.example.invalid/song.mp3" {
		t.Fatalf("media = %+v, %v", media, err)
	}
}
