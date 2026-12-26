package core

import (
	"math"
	"net/url"
	"path"
	"strconv"
	"strings"
	"time"
)

func parseExtInfSeconds(line string) (float64, bool) {
	if !strings.HasPrefix(line, "#EXTINF:") {
		return 0, false
	}
	value := strings.TrimSpace(strings.TrimPrefix(line, "#EXTINF:"))
	if comma := strings.IndexByte(value, ','); comma >= 0 {
		value = value[:comma]
	}
	seconds, err := strconv.ParseFloat(strings.TrimSpace(value), 64)
	if err != nil || seconds < 0 || math.IsNaN(seconds) || math.IsInf(seconds, 0) {
		return 0, false
	}
	return seconds, true
}

func M3u8Duration(raw string) time.Duration {
	var total time.Duration
	for _, line := range strings.Split(raw, "\n") {
		seconds, ok := parseExtInfSeconds(strings.TrimSpace(line))
		if !ok {
			continue
		}
		total += time.Duration(seconds * float64(time.Second))
	}
	return total
}

type hlsSegment struct {
	lines        []string
	duration     float64
	scope        string
	effectiveKey string
	effectiveMap string
	hasKey       bool
	hasMap       bool
	// index 是分片在原列表中的序号（从 0 起），cue 表示落在
	// EXT-X-CUE-OUT / SCTE-35 标记的广告区间内。
	index int
	cue   bool
}

type hlsBlock struct {
	segments []hlsSegment
	duration float64
}

func (block hlsBlock) allOutsideScope(scope string) bool {
	if scope == "" || len(block.segments) == 0 {
		return false
	}
	for _, segment := range block.segments {
		if segment.scope == "" || segment.scope == scope {
			return false
		}
	}
	return true
}

func hlsSegmentScope(base *url.URL, reference string) string {
	relative, err := url.Parse(reference)
	if err != nil {
		return ""
	}
	resolved := relative
	if base != nil {
		resolved = base.ResolveReference(relative)
	}
	host := strings.ToLower(resolved.Hostname())
	dir := strings.ToLower(path.Dir(resolved.Path))
	if host == "" && dir == "." {
		return ""
	}
	return host + dir
}

// 广告路径关键词只作佐证信号，按路径段边界匹配。
func hlsScopeLooksLikeAd(scope string) bool {
	for _, part := range strings.FieldsFunc(scope, func(r rune) bool {
		return r == '/' || r == '.' || r == '-' || r == '_'
	}) {
		switch part {
		case "ad", "ads", "guanggao", "promo", "advert", "commercial":
			return true
		}
	}
	return false
}

// AES-128 且没写 IV 时，IV 按规范取 media sequence number；
// 删段后序号前移，必须给保留段补显式 IV（原序号的大端 128 位）。
func hlsKeyWithImplicitIV(line string, sequence int64) string {
	attributes := nativeHLSAttributes(line)
	if attributes["METHOD"] != "AES-128" {
		return line
	}
	if _, explicit := attributes["IV"]; explicit {
		return line
	}
	return strings.TrimSpace(line) + ",IV=0x" +
		strings.Repeat("0", 32-len(strconv.FormatInt(sequence, 16))) +
		strconv.FormatInt(sequence, 16)
}

func normalizeHLSKeyLine(line string) string {
	trimmed := strings.TrimSpace(line)
	if nativeHLSAttributes(trimmed)["METHOD"] == "NONE" {
		return ""
	}
	return line
}

func FilterHLSAds(body, base string) string {
	if !strings.Contains(body, "#EXT-X-DISCONTINUITY") ||
		!strings.Contains(body, "#EXT-X-ENDLIST") ||
		strings.Contains(body, "#EXT-X-STREAM-INF:") ||
		strings.Contains(body, "#EXT-X-I-FRAME-STREAM-INF:") {
		return body
	}
	baseURL, _ := url.Parse(base)
	lines := strings.Split(strings.ReplaceAll(body, "\r\n", "\n"), "\n")

	var header []string
	var footer []string
	var blocks []hlsBlock
	var current hlsBlock
	var pending []string
	inSegments := false
	pendingDuration := 0.0
	pendingHasKey := false
	pendingHasMap := false
	activeKey := ""
	activeMap := ""
	inCue := false
	segmentIndex := 0
	mediaSequence := int64(0)

	flushBlock := func() {
		if len(current.segments) > 0 {
			blocks = append(blocks, current)
			current = hlsBlock{}
		}
	}

	for index, line := range lines {
		text := strings.TrimSpace(line)
		if text == "#EXT-X-ENDLIST" {
			flushBlock()
			footer = append(footer, lines[index:]...)
			break
		}
		if text == "#EXT-X-DISCONTINUITY" {
			if inSegments {
				flushBlock()
			}
			continue
		}
		if text == "" {
			if !inSegments {
				header = append(header, line)
			}
			continue
		}
		if strings.HasPrefix(text, "#") {
			if strings.HasPrefix(text, "#EXT-X-KEY:") {
				activeKey = normalizeHLSKeyLine(line)
				pendingHasKey = true
				inSegments = true
				pending = append(pending, line)
				continue
			}
			if strings.HasPrefix(text, "#EXT-X-MAP:") {
				activeMap = line
				pendingHasMap = true
				inSegments = true
				pending = append(pending, line)
				continue
			}
			if seconds, ok := parseExtInfSeconds(text); ok {
				pendingDuration = seconds
				inSegments = true
				pending = append(pending, line)
				continue
			}
			if strings.HasPrefix(text, "#EXT-X-BYTERANGE:") ||
				strings.HasPrefix(text, "#EXT-X-PROGRAM-DATE-TIME:") ||
				strings.HasPrefix(text, "#EXT-X-GAP") ||
				strings.HasPrefix(text, "#EXT-X-BITRATE:") {
				inSegments = true
				pending = append(pending, line)
				continue
			}
			if strings.HasPrefix(text, "#EXT-X-MEDIA-SEQUENCE:") && !inSegments {
				if value, err := strconv.ParseInt(
					strings.TrimSpace(strings.TrimPrefix(text, "#EXT-X-MEDIA-SEQUENCE:")), 10, 64,
				); err == nil {
					mediaSequence = value
				}
				header = append(header, line)
				continue
			}
			if strings.HasPrefix(text, "#EXT-X-CUE-OUT") ||
				(strings.HasPrefix(text, "#EXT-X-DATERANGE:") &&
					strings.Contains(text, "SCTE35-OUT")) {
				inCue = true
				inSegments = true
				pending = append(pending, line)
				continue
			}
			if strings.HasPrefix(text, "#EXT-X-CUE-IN") ||
				(strings.HasPrefix(text, "#EXT-X-DATERANGE:") &&
					strings.Contains(text, "SCTE35-IN")) {
				inCue = false
				inSegments = true
				pending = append(pending, line)
				continue
			}
			if !inSegments {
				header = append(header, line)
			} else {
				pending = append(pending, line)
			}
			continue
		}

		inSegments = true
		segment := hlsSegment{
			lines:        append(pending, line),
			duration:     pendingDuration,
			scope:        hlsSegmentScope(baseURL, text),
			effectiveKey: activeKey,
			effectiveMap: activeMap,
			hasKey:       pendingHasKey,
			hasMap:       pendingHasMap,
			index:        segmentIndex,
			cue:          inCue,
		}
		segmentIndex++
		current.segments = append(current.segments, segment)
		current.duration += pendingDuration
		pending = nil
		pendingDuration = 0
		pendingHasKey = false
		pendingHasMap = false
	}
	flushBlock()
	if len(blocks) < 2 {
		return body
	}

	totalDuration := 0.0
	maxBlockDuration := 0.0
	scopeDurations := map[string]float64{}
	for _, block := range blocks {
		totalDuration += block.duration
		if block.duration > maxBlockDuration {
			maxBlockDuration = block.duration
		}
		for _, segment := range block.segments {
			if segment.scope != "" {
				scopeDurations[segment.scope] += segment.duration
			}
		}
	}
	if totalDuration <= 0 || maxBlockDuration <= 0 {
		return body
	}

	mainScope := ""
	mainScopeDuration := 0.0
	for scope, duration := range scopeDurations {
		if duration > mainScopeDuration {
			mainScope = scope
			mainScopeDuration = duration
		}
	}

	hasDominantScope := mainScope != "" && mainScopeDuration >= totalDuration*0.75
	// 异源广告候选：整块不在主 scope、≤90s、占比有限。30s 以上的
	// 还要一个佐证信号（广告路径关键词，或该 scope 只出现在这块），
	// 避免误删多 CDN 分发的正片段。
	foreignAd := make([]bool, len(blocks))
	ratioLimit := 0.2
	if totalDuration < 180 {
		ratioLimit = 0.25
	}
	for i, block := range blocks {
		if !hasDominantScope || !block.allOutsideScope(mainScope) ||
			block.duration <= 0 || block.duration > 90 ||
			block.duration > totalDuration*ratioLimit {
			continue
		}
		if block.duration < 30 {
			foreignAd[i] = true
			continue
		}
		keyword := false
		onlyHere := true
		for _, segment := range block.segments {
			if hlsScopeLooksLikeAd(segment.scope) {
				keyword = true
			}
		}
		for j, other := range blocks {
			if j == i {
				continue
			}
			for _, segment := range other.segments {
				for _, mine := range block.segments {
					if segment.scope == mine.scope {
						onlyHere = false
					}
				}
			}
		}
		foreignAd[i] = keyword || onlyHere
	}
	cueAd := make([]bool, len(blocks))
	for i, block := range blocks {
		cueAd[i] = len(block.segments) > 0
		for _, segment := range block.segments {
			if !segment.cue {
				cueAd[i] = false
			}
		}
	}

	isMain := make([]bool, len(blocks))
	mainDuration := 0.0
	firstMain, lastMain := -1, -1
	for i, block := range blocks {
		if foreignAd[i] || cueAd[i] {
			continue
		}
		if block.duration >= 30 || block.duration >= maxBlockDuration*0.4 {
			isMain[i] = true
			mainDuration += block.duration
			if firstMain < 0 {
				firstMain = i
			}
			lastMain = i
		}
	}
	if mainDuration < totalDuration*0.7 {
		return body
	}

	ad := make([]bool, len(blocks))
	removed := false
	keptDuration := 0.0
	for i, block := range blocks {
		midrollShort := !isMain[i] && firstMain >= 0 &&
			i > firstMain &&
			i < lastMain &&
			block.duration > 0 &&
			block.duration <= 30
		if foreignAd[i] || cueAd[i] || midrollShort {
			ad[i] = true
			removed = true
			continue
		}
		keptDuration += block.duration
	}
	if !removed || keptDuration < totalDuration*0.5 {
		return body
	}

	// 删掉片头块后，首个保留段之前的 DISCONTINUITY 数变了，
	// 同步修正 EXT-X-DISCONTINUITY-SEQUENCE（没有就补一行）。
	leadingRemoved := 0
	for leadingRemoved < len(blocks) && ad[leadingRemoved] {
		leadingRemoved++
	}
	if leadingRemoved > 0 {
		found := false
		for i, line := range header {
			text := strings.TrimSpace(line)
			if strings.HasPrefix(text, "#EXT-X-DISCONTINUITY-SEQUENCE:") {
				value, _ := strconv.ParseInt(
					strings.TrimSpace(strings.TrimPrefix(text, "#EXT-X-DISCONTINUITY-SEQUENCE:")), 10, 64)
				header[i] = "#EXT-X-DISCONTINUITY-SEQUENCE:" +
					strconv.FormatInt(value+int64(leadingRemoved), 10)
				found = true
			}
		}
		if !found {
			header = append(header,
				"#EXT-X-DISCONTINUITY-SEQUENCE:"+strconv.Itoa(leadingRemoved))
		}
	}

	output := make([]string, 0, len(lines))
	output = append(output, header...)
	prevKept := -1
	emittedKey := ""
	emittedMap := ""
	keptIndex := 0
	emittedShift := 0
	for i, block := range blocks {
		if ad[i] {
			continue
		}
		if prevKept >= 0 && i == prevKept+1 {
			output = append(output, "#EXT-X-DISCONTINUITY")
		}
		for _, segment := range block.segments {
			// 序号因删段前移时，隐式 IV 的 KEY 要补原序号的显式 IV；
			// 显式 IV 对后续所有段生效而原隐式 IV 逐段递增，所以
			// 前移的隐式 IV 段每段都要重发带本段 IV 的 KEY。
			shift := segment.index - keptIndex
			shifted := shift != 0
			implicitShifted := shifted && segment.effectiveKey != "" &&
				hlsKeyWithImplicitIV(segment.effectiveKey,
					mediaSequence+int64(segment.index)) != segment.effectiveKey
			if !segment.hasKey &&
				(segment.effectiveKey != emittedKey || shift != emittedShift ||
					implicitShifted) {
				if segment.effectiveKey != "" {
					keyLine := segment.effectiveKey
					if shifted {
						keyLine = hlsKeyWithImplicitIV(
							keyLine, mediaSequence+int64(segment.index))
					}
					// KEY 没变且只是前移量变化时，只有隐式 IV
					// 才需要重发；显式 IV/METHOD=NONE 不受影响。
					if segment.effectiveKey != emittedKey ||
						keyLine != segment.effectiveKey {
						output = append(output, keyLine)
					}
				} else if segment.effectiveKey != emittedKey {
					output = append(output, "#EXT-X-KEY:METHOD=NONE")
				}
				emittedKey = segment.effectiveKey
			}
			emittedShift = shift
			if !segment.hasMap && segment.effectiveMap != emittedMap && segment.effectiveMap != "" {
				output = append(output, segment.effectiveMap)
				emittedMap = segment.effectiveMap
			}
			for _, line := range segment.lines {
				trimmed := strings.TrimSpace(line)
				if strings.HasPrefix(trimmed, "#EXT-X-KEY:") {
					emittedKey = normalizeHLSKeyLine(line)
					if shifted {
						line = hlsKeyWithImplicitIV(
							line, mediaSequence+int64(segment.index))
					}
				} else if strings.HasPrefix(trimmed, "#EXT-X-MAP:") {
					emittedMap = line
				}
				output = append(output, line)
			}
			keptIndex++
		}
		prevKept = i
	}
	output = append(output, footer...)
	return strings.Join(output, "\n")
}
