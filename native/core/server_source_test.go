package core

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestNormalizeServerAddress(t *testing.T) {
	cases := []struct{ kind, raw, want string }{
		{serverKindFeiniu, "192.168.1.2", "http://192.168.1.2:5666"},
		{serverKindFeiniu, "http://192.168.1.2:5666/v", "http://192.168.1.2:5666"},
		{serverKindFeiniu, "mynas123", "https://mynas123.fnos.net"},
		{serverKindFeiniu, "fnid:mynas123", "https://mynas123.fnos.net"},
		{serverKindFeiniu, "https://mynas123.fnos.net", "https://mynas123.fnos.net"},
		{serverKindJellyfin, "192.168.1.3", "http://192.168.1.3:8096"},
		{serverKindEmby, "nas.example.com", "https://nas.example.com"},
		{serverKindJellyfin, "https://example.com/jellyfin", "https://example.com/jellyfin"},
	}
	for _, tc := range cases {
		got, err := normalizeServerAddress(tc.kind, tc.raw)
		if err != nil || got != tc.want {
			t.Errorf("%s %q = %q, %v; want %q", tc.kind, tc.raw, got, err, tc.want)
		}
	}
}

func TestJellyfinServerFlow(t *testing.T) {
	var sawAuth string
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.URL.Path == "/Users/AuthenticateByName":
			sawAuth = r.Header.Get("Authorization")
			json.NewEncoder(w).Encode(map[string]any{
				"AccessToken": "tok123",
				"User":        map[string]any{"Id": "user1"},
			})
		case r.URL.Path == "/UserViews":
			json.NewEncoder(w).Encode(map[string]any{"Items": []any{
				map[string]any{"Id": "lib1", "Name": "电影", "CollectionType": "movies"},
				map[string]any{"Id": "lib2", "Name": "音乐", "CollectionType": "music"},
			}})
		case r.URL.Path == "/Items":
			if r.URL.Query().Get("ParentId") != "lib1" {
				t.Errorf("ParentId = %q", r.URL.Query().Get("ParentId"))
			}
			json.NewEncoder(w).Encode(map[string]any{
				"TotalRecordCount": 1,
				"Items": []any{map[string]any{
					"Id": "movie1", "Name": "测试电影", "Type": "Movie",
					"Overview": "简介", "CommunityRating": 8.5,
					"ImageTags": map[string]any{"Primary": "tag1"},
				}},
			})
		case r.URL.Path == "/Users/user1/Items/movie1":
			json.NewEncoder(w).Encode(map[string]any{
				"Id": "movie1", "Name": "测试电影", "Type": "Movie",
			})
		case r.URL.Path == "/Items/movie1/PlaybackInfo":
			json.NewEncoder(w).Encode(map[string]any{
				"PlaySessionId": "sess1",
				"MediaSources": []any{map[string]any{
					"Id": "src1", "Container": "mkv",
					"TranscodingUrl": "/videos/movie1/master.m3u8?api_key=tok123",
				}},
			})
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()

	provider := newServerProvider(serverConfig{
		ID: "srv-test", Kind: serverKindJellyfin, Address: server.URL,
		Username: "lei", Password: "secret", Enabled: true,
	})
	ctx := context.Background()
	categories, err := provider.Categories(ctx, true)
	if err != nil || len(categories) != 1 || categories[0].Name != "电影" {
		t.Fatalf("categories = %+v, %v", categories, err)
	}
	if !strings.HasPrefix(sawAuth, "MediaBrowser ") {
		t.Fatalf("auth header = %q", sawAuth)
	}
	dramas, more, err := provider.CatalogPage(ctx, 1, "lib1")
	if err != nil || more || len(dramas) != 1 || dramas[0].Title != "测试电影" {
		t.Fatalf("catalog = %+v more=%v %v", dramas, more, err)
	}
	if !strings.Contains(dramas[0].Cover.(string), "/Items/movie1/Images/Primary") ||
		strings.Contains(dramas[0].Cover.(string), "tok123") {
		t.Fatalf("cover = %v", dramas[0].Cover)
	}
	_, chapters, err := provider.Detail(ctx, "movie1")
	if err != nil || len(chapters) != 1 {
		t.Fatalf("detail chapters = %+v, %v", chapters, err)
	}
	media, err := provider.ResolveMedia(ctx, Task{Chapter: chapters[0]})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(media.URL, "/Videos/movie1/stream.mkv?Static=true") ||
		len(media.Variants) != 1 ||
		media.Credentials == nil ||
		!strings.Contains(media.Credentials.Headers["Authorization"], `Token="tok123"`) {
		t.Fatalf("media = %+v", media)
	}
}

func TestFeiniuServerFlow(t *testing.T) {
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.Header.Get("authx") == "" {
			t.Errorf("missing authx on %s", r.URL.Path)
		}
		switch r.URL.Path {
		case "/v/api/v2/user/loginByPassword":
			var body map[string]any
			json.NewDecoder(r.Body).Decode(&body)
			if len(serverJSONString(body["password"])) != 64 {
				t.Errorf("password not sha256: %v", body["password"])
			}
			json.NewEncoder(w).Encode(map[string]any{
				"code": 0, "data": map[string]any{"token": "fntok"},
			})
		case "/v/api/v1/mediadb/list":
			if r.Header.Get("Authorization") != "fntok" {
				t.Errorf("token header = %q", r.Header.Get("Authorization"))
			}
			json.NewEncoder(w).Encode(map[string]any{"code": 0, "data": []any{
				map[string]any{"guid": "lib1", "name": "影视库"},
			}})
		case "/v/api/v1/item/list":
			json.NewEncoder(w).Encode(map[string]any{"code": 0, "data": map[string]any{
				"total": 1,
				"list": []any{map[string]any{
					"guid": "tv1", "title": "测试剧", "type": "TV",
					"poster": "/ab/cd/poster.webp", "number_of_episodes": 2,
				}},
			}})
		case "/v/api/v1/item/tv1":
			json.NewEncoder(w).Encode(map[string]any{"code": 0, "data": map[string]any{
				"guid": "tv1", "title": "测试剧", "type": "TV",
			}})
		case "/v/api/v1/season/list/tv1":
			json.NewEncoder(w).Encode(map[string]any{"code": 0, "data": []any{
				map[string]any{"guid": "season1", "season_number": 1},
			}})
		case "/v/api/v1/episode/list/season1":
			json.NewEncoder(w).Encode(map[string]any{"code": 0, "data": []any{
				map[string]any{"guid": "ep1", "title": "第一集", "season_number": 1, "episode_number": 1},
				map[string]any{"guid": "ep2", "title": "第二集", "season_number": 1, "episode_number": 2},
			}})
		case "/v/api/v1/play/info":
			json.NewEncoder(w).Encode(map[string]any{"code": 0, "data": map[string]any{
				"media_guid": "media1",
			}})
		case "/v/api/v1/stream":
			json.NewEncoder(w).Encode(map[string]any{"code": 0, "data": map[string]any{
				"direct_link_qualities": []any{},
			}})
		default:
			http.NotFound(w, r)
		}
	}))
	defer server.Close()

	provider := newServerProvider(serverConfig{
		ID: "srv-fn", Kind: serverKindFeiniu, Address: server.URL,
		Username: "lei", Password: "secret", Enabled: true,
	})
	ctx := context.Background()
	categories, err := provider.Categories(ctx, true)
	if err != nil || len(categories) != 1 {
		t.Fatalf("categories = %+v, %v", categories, err)
	}
	dramas, _, err := provider.CatalogPage(ctx, 1, "lib1")
	if err != nil || len(dramas) != 1 ||
		!strings.Contains(dramas[0].Cover.(string), "/v/api/v1/sys/img/ab/cd/poster.webp") {
		t.Fatalf("catalog = %+v, %v", dramas, err)
	}
	_, chapters, err := provider.Detail(ctx, "tv1")
	if err != nil || len(chapters) != 2 || chapters[0].Title != "S1E1 第一集" {
		t.Fatalf("chapters = %+v, %v", chapters, err)
	}
	media, err := provider.ResolveMedia(ctx, Task{Chapter: chapters[0]})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasSuffix(media.URL, "/v/api/v1/media/range/media1") ||
		media.Credentials == nil ||
		media.Credentials.Headers["Authorization"] != "fntok" {
		t.Fatalf("media = %+v", media)
	}
}
