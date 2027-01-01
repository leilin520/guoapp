package core

import (
	"context"
	"errors"
)

// nativeComicPages 取漫画/图集一章的图片页列表，供阅读器。
// 入参与 resolve 同构（drama + chapter + index），不建播放会话。
func (engine *nativeEngine) nativeComicPages(ctx context.Context, input nativeInput) (any, error) {
	source, _, valid := SplitProviderDramaID(input.Drama.ID)
	if !valid {
		return nil, errors.New("漫画信息无效，请刷新列表")
	}
	p, ok := engine.downloader.provider(source)
	if !ok {
		return nil, errors.New("请选择有效站源")
	}
	comic, ok := providerAs[ComicProvider](p)
	if !ok {
		// 混合内容源（影视源里的图文/写真/漫画分类）没有
		// comicPages：从详情 images 取页，没有就兜底封面，
		// 不再报「暂时无法播放」（lei 2027-01-02）。
		return engine.mixedContentPages(ctx, p, input)
	}
	task := Task{
		DramaID:    input.Drama.ID,
		DramaTitle: input.Drama.Title,
		Chapter:    input.Chapter,
		Index:      input.Index,
	}
	pages, err := comic.ComicPages(ctx, task)
	if err != nil {
		return nil, err
	}
	return map[string]any{"pages": pages}, nil
}

func (engine *nativeEngine) mixedContentPages(ctx context.Context, p Provider, input nativeInput) (any, error) {
	_, sourceID, _ := SplitProviderDramaID(input.Drama.ID)
	images := nativeImageList(input.Chapter.Images)
	if len(images) == 0 {
		images = input.Drama.Images
	}
	if len(images) == 0 {
		if raw, chapters, err := p.Detail(ctx, sourceID); err == nil {
			images = nativeImageList(raw.Images)
			if len(images) == 0 && input.Index >= 0 && input.Index < len(chapters) {
				images = nativeImageList(chapters[input.Index].Images)
			}
			if len(images) == 0 {
				images = nativeImageList(raw.Cover)
			}
		}
	}
	if len(images) == 0 && input.Drama.Cover != "" {
		images = []string{input.Drama.Cover}
	}
	if len(images) == 0 {
		return nil, errors.New("该内容暂时没有可看的图片")
	}
	pages := make([]ComicPage, 0, len(images))
	for _, image := range images {
		pages = append(pages, ComicPage{URL: image})
	}
	return map[string]any{"pages": pages}, nil
}
