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
		return nil, errors.New("该站源不是漫画/图集源")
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
