package core

import (
	"context"
	"encoding/json"
	"errors"
	"net/url"
	"strings"
)

const comicPageLimit = 2000

// ComicPages 调模块 comicPages(task)，返回 {pages:[...]}
// （也容忍直接返回数组、页为纯字符串 URL）。页数与 bands
// 钳制，非法 URL 的页丢弃；全空报错。
func (p *jsProvider) ComicPages(ctx context.Context, task Task) ([]ComicPage, error) {
	var raw json.RawMessage
	if err := p.call(ctx, "comicPages", &raw, task); err != nil {
		return nil, err
	}
	var rows []json.RawMessage
	var wrapped struct {
		Pages []json.RawMessage `json:"pages"`
	}
	if json.Unmarshal(raw, &wrapped) == nil && wrapped.Pages != nil {
		rows = wrapped.Pages
	} else if err := json.Unmarshal(raw, &rows); err != nil {
		return nil, errors.New("漫画模块返回的页面列表无效")
	}
	pages := make([]ComicPage, 0, min(len(rows), comicPageLimit))
	for _, row := range rows {
		if len(pages) >= comicPageLimit {
			break
		}
		var page ComicPage
		var plain string
		if json.Unmarshal(row, &plain) == nil {
			page.URL = plain
		} else if json.Unmarshal(row, &page) != nil {
			continue
		}
		page.URL = strings.TrimSpace(page.URL)
		parsed, err := url.Parse(page.URL)
		if err != nil || (parsed.Scheme != "http" && parsed.Scheme != "https") || parsed.Host == "" {
			continue
		}
		page.Referer = strings.TrimSpace(page.Referer)
		if strings.ContainsAny(page.Referer, "\r\n") {
			page.Referer = ""
		}
		if page.Bands < 0 || page.Bands > 64 {
			page.Bands = 0
		}
		if page.Width < 0 {
			page.Width = 0
		}
		if page.Height < 0 {
			page.Height = 0
		}
		pages = append(pages, page)
	}
	if len(pages) == 0 {
		return nil, errors.New("这一话没有可读的图片页")
	}
	return pages, nil
}

type jsRecommendationPage struct {
	Items   []Drama         `json:"items"`
	Cursor  json.RawMessage `json:"cursor"`
	HasMore bool            `json:"hasMore"`
}

type jsDanmakuIDs struct {
	Series string `json:"series"`
	Video  string `json:"video"`
}

type jsMediaAuthorization struct {
	Header string `json:"header"`
	Value  string `json:"value"`
}

type jsSeason struct {
	Number int   `json:"number"`
	Drama  Drama `json:"drama"`
}

func moduleRaw(raw json.RawMessage) json.RawMessage {
	if len(raw) == 0 {
		return nil
	}
	return raw
}

func (p *jsProvider) quickCall(function string, result any, arguments ...any) error {
	ctx, cancel := context.WithTimeout(context.Background(), moduleQuickTimeout)
	defer cancel()
	return p.call(ctx, function, result, arguments...)
}

func (p *jsProvider) Suggestions(ctx context.Context, query string) ([]string, error) {
	var names []string
	return names, p.call(ctx, "suggestions", &names, query)
}

func (p *jsProvider) ValidRecommendation(genre string, cursor json.RawMessage) error {
	var ignored any
	return p.quickCall("validRecommendation", &ignored, genre, moduleRaw(cursor))
}

func (p *jsProvider) Recommendations(ctx context.Context, genre string, cursor json.RawMessage, seen []string) (RecommendationPage, error) {
	var page jsRecommendationPage
	if err := p.call(ctx, "recommendations", &page, genre, moduleRaw(cursor), seen); err != nil {
		return RecommendationPage{}, err
	}
	return RecommendationPage{Dramas: page.Items, Cursor: page.Cursor, HasMore: page.HasMore}, nil
}

func (p *jsProvider) DanmakuIDs(task Task) (string, string, bool) {
	var ids *jsDanmakuIDs
	if p.quickCall("danmakuIds", &ids, task) != nil || ids == nil || ids.Series == "" || ids.Video == "" {
		return "", "", false
	}
	return ids.Series, ids.Video, true
}

func (p *jsProvider) Danmaku(ctx context.Context, series, video string, startMS, durationMS int64) (DanmakuPage, error) {
	var page DanmakuPage
	return page, p.call(ctx, "danmaku", &page, series, video, startMS, durationMS)
}

func (p *jsProvider) Devices(ctx context.Context, register bool) (bool, error) {
	var ready bool
	return ready, p.call(ctx, "devices", &ready, register)
}

func (p *jsProvider) RankingPage(ctx context.Context, board RankingBoard, page int) (RankingPage, error) {
	var result RankingPage
	return result, p.call(ctx, "rankingPage", &result, board.ID, page)
}

func (p *jsProvider) Seasons(ctx context.Context, sourceID string) ([]Season, error) {
	var found []jsSeason
	if err := p.call(ctx, "seasons", &found, sourceID); err != nil || len(found) == 0 {
		return nil, err
	}
	seasons := make([]Season, 0, len(found))
	for _, season := range found {
		seasons = append(seasons, Season{Number: season.Number, Drama: season.Drama})
	}
	return seasons, nil
}

func (p *jsProvider) CoverAddress(ctx context.Context, drama LibraryDrama, sourceID string) (string, error) {
	var address string
	return address, p.call(ctx, "coverAddress", &address, drama, sourceID)
}

func (p *jsProvider) CoverDecrypt(ctx context.Context, address string) ([]CoverDecrypt, error) {
	var rules CoverDecryptList
	if err := p.call(ctx, "coverDecrypt", &rules, address); err != nil {
		return nil, err
	}
	if err := validateCoverDecryptRules(rules); err != nil {
		return nil, err
	}
	return rules, nil
}

func (p *jsProvider) NeedsExtraMetadata(drama LibraryDrama) bool {
	var needed bool
	return p.quickCall("needsExtraMetadata", &needed, drama) == nil && needed
}

func (p *jsProvider) ExtraMetadata(ctx context.Context, drama LibraryDrama, sourceID string) (LibraryDrama, error) {
	var patch *Drama
	if err := p.call(ctx, "extraMetadata", &patch, drama, sourceID); err != nil {
		return drama, err
	}
	if patch != nil && patch.ID == drama.ID {
		drama = MergeNativeDrama(drama, NativeNormalize(*patch))
	}
	return drama, ctx.Err()
}

func (p *jsProvider) CatalogState() json.RawMessage {
	var state json.RawMessage
	if p.quickCall("catalogState", &state) != nil || string(state) == "null" {
		return nil
	}
	return state
}

func (p *jsProvider) RestoreCatalogState(raw json.RawMessage) {
	var ignored any
	_ = p.quickCall("restoreCatalogState", &ignored, moduleRaw(raw))
}

func (p *jsProvider) AuthorizesMedia(address *url.URL) bool {
	if allowed, _ := p.module.allowsURL(address); !allowed {
		return false
	}
	for _, path := range p.module.manifest.MediaAuthPaths {
		if strings.HasPrefix(address.Path, path) {
			return true
		}
	}
	return false
}

func (p *jsProvider) MediaAuthorization(ctx context.Context, address *url.URL, referer string) (string, string, error) {
	var result jsMediaAuthorization
	if err := p.call(ctx, "mediaAuthorization", &result, address.String(), referer); err != nil {
		return "", "", err
	}
	if strings.TrimSpace(result.Header) == "" || strings.ContainsAny(result.Header+result.Value, "\r\n") {
		return "", "", errors.New("模块返回的播放凭证无效")
	}
	return result.Header, result.Value, nil
}

func (p *jsProvider) RejectMediaAuthorization(address *url.URL, value string) {
	var ignored any
	_ = p.quickCall("rejectMediaAuthorization", &ignored, address.String(), value)
}
