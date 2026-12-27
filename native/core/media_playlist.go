package core

import (
	"math"
	"net/url"
	"path"
	"sort"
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
	host         string
	template     string
	keyword      bool
	knownAdHost  bool
	effectiveKey string
	effectiveMap string
	hasKey       bool
	hasMap       bool
	// index 是分片在原列表中的序号（从 0 起），cue 表示落在
	// EXT-X-CUE-OUT / SCTE-35 标记的广告区间内，discBefore 是
	// 与上一分片之间（首片则为片头）的 DISCONTINUITY 个数。
	index      int
	discBefore int
	cue        bool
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

// 广告路径/域名关键词只作佐证信号，按词边界（分隔符与字母数字
// 交界）匹配，避免 shadow/download/adaptive 一类词误报。
var hlsAdTokens = map[string]bool{
	"ad": true, "ads": true, "adv": true, "advert": true,
	"adverts": true, "advertising": true, "advertisement": true,
	"advertisements": true, "adserver": true, "adservice": true,
	"adservices": true, "adsrv": true, "adnet": true,
	"adnetwork": true, "promo": true, "promos": true,
	"promotion": true, "promotions": true, "commercial": true,
	"commercials": true, "guanggao": true, "gg": true,
	"preroll": true, "midroll": true, "postroll": true,
	"interstitial": true, "interstitials": true, "sponsor": true,
	"sponsored": true, "sponsorship": true, "banner": true,
	"banners": true, "vast": true, "vpaid": true, "scte": true,
}

// 已知广告投放域名（主机名等于或以其为后缀才算，防子串误报）。
var hlsKnownAdHosts = []string{
	"doubleclick.net", "googlesyndication.com", "googleadservices.com",
	"2mdn.net", "adnxs.com", "adsrvr.org", "taboola.com",
	"outbrain.com", "criteo.com", "criteo.net", "pubmatic.com",
	"rubiconproject.com", "openx.net", "smartadserver.com",
	"amazon-adsystem.com", "moatads.com", "serving-sys.com",
	"flashtalking.com", "spotxchange.com", "spotx.tv",
	"freewheel.tv", "teads.tv", "adform.net", "sizmek.com",
	"adroll.com", "quantcast.com", "yieldmo.com", "sharethrough.com",
	"triplelift.com", "innovid.com", "media.net", "adcolony.com",
	"applovin.com", "unityads.unity3d.com", "vungle.com",
	"chartboost.com", "inmobi.com", "smaato.net", "mopub.com",
}

func hlsTextHasAdToken(text string) bool {
	token := strings.Builder{}
	flush := func() bool {
		if token.Len() == 0 {
			return false
		}
		word := token.String()
		token.Reset()
		return hlsAdTokens[word]
	}
	var previous rune
	for _, current := range strings.ToLower(text) {
		isLetter := current >= 'a' && current <= 'z'
		isDigit := current >= '0' && current <= '9'
		if !isLetter && !isDigit {
			if flush() {
				return true
			}
			previous = 0
			continue
		}
		// 字母与数字交界也断词：ad001、001ad 都能拆出 ad。
		if previous != 0 && ((previous >= 'a' && previous <= 'z') != isLetter) {
			if flush() {
				return true
			}
		}
		token.WriteRune(current)
		previous = current
	}
	return flush()
}

func hlsHostIsKnownAd(host string) bool {
	for _, known := range hlsKnownAdHosts {
		if host == known || strings.HasSuffix(host, "."+known) {
			return true
		}
	}
	return false
}

// 文件名模板：去扩展名、数字串折成 #，如 seg_0001.ts -> seg_#。
// 同一正片的分片模板一致，拼接广告的模板通常不同。
func hlsSegmentTemplate(filePath string) string {
	base := strings.ToLower(path.Base(filePath))
	if extension := path.Ext(base); extension != "" {
		base = strings.TrimSuffix(base, extension)
	}
	var builder strings.Builder
	inDigits := false
	for _, current := range base {
		if current >= '0' && current <= '9' {
			if !inDigits {
				builder.WriteByte('#')
				inDigits = true
			}
			continue
		}
		inDigits = false
		builder.WriteRune(current)
	}
	return builder.String()
}

func hlsSegmentScope(base *url.URL, reference string) string {
	scope, _, _, _, _ := hlsSegmentScopeParts(base, reference)
	return scope
}

func hlsSegmentScopeParts(
	base *url.URL, reference string,
) (scope, host, template string, keyword, knownAdHost bool) {
	relative, err := url.Parse(reference)
	if err != nil {
		return "", "", "", false, false
	}
	resolved := relative
	if base != nil {
		resolved = base.ResolveReference(relative)
	}
	host = strings.ToLower(resolved.Hostname())
	dir := strings.ToLower(path.Dir(resolved.Path))
	template = hlsSegmentTemplate(resolved.Path)
	keyword = hlsTextHasAdToken(host + "/" + resolved.Path)
	knownAdHost = hlsHostIsKnownAd(host)
	if host == "" && dir == "." {
		return "", host, template, keyword, knownAdHost
	}
	return host + dir, host, template, keyword, knownAdHost
}

// 广告路径关键词只作佐证信号，按路径段边界匹配。
func hlsScopeLooksLikeAd(scope string) bool {
	return hlsTextHasAdToken(scope)
}

// 广告区间标记解析：state 1=进入广告（CUE-OUT/SCTE35-OUT/
// DATERANGE interstitial），-1=回到正片，0=不是区间标记。
// remaining>0 时广告区间按时长自动结束（直播常只有 CUE-OUT
// 带时长、没有 CUE-IN，或滑动窗口把 CUE-IN 滑出去了）。
func hlsCueMarker(text string) (state int, remaining float64) {
	attributes := nativeHLSAttributes(text)
	duration := func() float64 {
		for _, key := range []string{"PLANNED-DURATION", "DURATION"} {
			if value, err := strconv.ParseFloat(attributes[key], 64); err == nil && value > 0 {
				return value
			}
		}
		// Duration= 一类混合大小写属性名正则匹配不到，兜底查找。
		for _, name := range []string{"planned-duration", "duration"} {
			if value, ok := hlsAttrFloat(text, name); ok && value > 0 {
				return value
			}
		}
		return 0
	}
	switch {
	case strings.HasPrefix(text, "#EXT-X-CUE-OUT-CONT"):
		remaining = duration()
		if elapsed, ok := hlsAttrFloat(text, "elapsedtime"); ok && remaining > 0 {
			if elapsed >= remaining {
				// 已播完的广告区间，窗口里剩下的已是正片。
				return -1, 0
			}
			remaining -= elapsed
		}
		return 1, remaining
	case strings.HasPrefix(text, "#EXT-X-CUE-OUT"):
		remaining = duration()
		if remaining == 0 {
			if value, err := strconv.ParseFloat(
				strings.TrimSpace(strings.TrimPrefix(text, "#EXT-X-CUE-OUT:")), 64,
			); err == nil && value > 0 {
				remaining = value
			}
		}
		return 1, remaining
	case strings.HasPrefix(text, "#EXT-X-CUE-IN"):
		return -1, 0
	case strings.HasPrefix(text, "#EXT-X-DATERANGE:"):
		upper := strings.ToUpper(text)
		switch {
		case strings.Contains(upper, "SCTE35-OUT"):
			return 1, duration()
		case strings.Contains(upper, "SCTE35-IN"):
			return -1, 0
		}
		class := strings.ToLower(attributes["CLASS"])
		if strings.Contains(class, "interstitial") || hlsTextHasAdToken(class) {
			return 1, duration()
		}
		return 0, 0
	case strings.HasPrefix(text, "#EXT-X-SCTE35"),
		strings.HasPrefix(text, "#EXT-X-SPLICEPOINT-SCTE35"),
		strings.HasPrefix(text, "#EXT-OATCLS-SCTE35"):
		// 裸 SCTE35 标记进出方向不明（出点入点都可能打），
		// 只认写明 OUT/IN 的，宁可漏删不可误删正片。
		upper := strings.ReplaceAll(strings.ToUpper(text), "\"", "")
		switch {
		case strings.Contains(upper, "TYPE=OUT"), strings.Contains(upper, "CUE=OUT"),
			strings.Contains(upper, "SCTE35-OUT"):
			return 1, duration()
		case strings.Contains(upper, "TYPE=IN"), strings.Contains(upper, "CUE=IN"),
			strings.Contains(upper, "SCTE35-IN"):
			return -1, 0
		}
		return 0, 0
	}
	return 0, 0
}

// 属性名大小写不敏感地取数值属性（ElapsedTime 一类混合大小写
// 属性名 nativeHLSAttributes 的正则匹配不到）。
func hlsAttrFloat(text, name string) (float64, bool) {
	lower := strings.ToLower(text)
	at := strings.Index(lower, name+"=")
	if at < 0 {
		return 0, false
	}
	rest := lower[at+len(name)+1:]
	if comma := strings.IndexByte(rest, ','); comma >= 0 {
		rest = rest[:comma]
	}
	value, err := strconv.ParseFloat(strings.Trim(rest, "\" "), 64)
	return value, err == nil
}

func hlsIsCueMarkerLine(text string) bool {
	state, _ := hlsCueMarker(text)
	return state != 0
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

// FilterHLSAds 拦截 HLS 切片广告（点播与直播共用，流代理与
// 下载都走这里，开关见设置「屏蔽广告」）：
//   - 显式标记（CUE-OUT/IN、SCTE35、DATERANGE interstitial）：
//     点播直播都删，直播按 MEDIA-SEQUENCE 前移补序号、拼接处
//     保留一处 DISCONTINUITY；
//   - 启发式拼接识别只用于点播（有 ENDLIST）：DISCONTINUITY
//     分块的异源短块/中插短块，以及无 DISCONTINUITY 时按
//     域名/路径/文件名模板突变 + 广告关键词 + KEY/MAP 变化 +
//     分片时长异常综合打分的拼接段。
//
// 误杀防护：启发式删除总量 ≤30%、单段 ≤90s 且占比有限、正片
// 主体须占 ≥70%；显式标记删除后保留时长点播 ≥50%、直播
// ≥40% 且至少留 2 片，否则整表原样返回。没删到任何分片时
// 返回原文逐字不变。
func FilterHLSAds(body, base string) string {
	if strings.Contains(body, "#EXT-X-STREAM-INF:") ||
		strings.Contains(body, "#EXT-X-I-FRAME-STREAM-INF:") {
		return body
	}
	isLive := !strings.Contains(body, "#EXT-X-ENDLIST")
	if isLive &&
		!strings.Contains(body, "#EXT-X-CUE-OUT") &&
		!strings.Contains(body, "SCTE35") &&
		!strings.Contains(body, "#EXT-X-DATERANGE:") {
		// 直播只删显式标记段：滑动窗口里启发式猜测太容易
		// 误删正片且序号对不齐，没有标记直接放行。
		return body
	}
	baseURL, _ := url.Parse(base)
	lines := strings.Split(strings.ReplaceAll(body, "\r\n", "\n"), "\n")

	var header []string
	var footer []string
	var segments []hlsSegment
	var pending []string
	inSegments := false
	pendingDuration := 0.0
	pendingHasKey := false
	pendingHasMap := false
	pendingDisc := 0
	activeKey := ""
	activeMap := ""
	inCue := false
	cueRemaining := 0.0
	mediaSequence := int64(0)

	for index, line := range lines {
		text := strings.TrimSpace(line)
		if text == "#EXT-X-ENDLIST" {
			footer = append(footer, lines[index:]...)
			break
		}
		if text == "#EXT-X-DISCONTINUITY" {
			pendingDisc++
			continue
		}
		if text == "" {
			if !inSegments {
				header = append(header, line)
			}
			continue
		}
		if strings.HasPrefix(text, "#") {
			if state, remaining := hlsCueMarker(text); state != 0 {
				inCue = state > 0
				cueRemaining = remaining
				inSegments = true
				pending = append(pending, line)
				continue
			}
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
			if !inSegments {
				header = append(header, line)
			} else {
				pending = append(pending, line)
			}
			continue
		}

		inSegments = true
		scope, host, template, keyword, knownAdHost :=
			hlsSegmentScopeParts(baseURL, text)
		segment := hlsSegment{
			lines:        append(pending, line),
			duration:     pendingDuration,
			scope:        scope,
			host:         host,
			template:     template,
			keyword:      keyword,
			knownAdHost:  knownAdHost,
			effectiveKey: activeKey,
			effectiveMap: activeMap,
			hasKey:       pendingHasKey,
			hasMap:       pendingHasMap,
			index:        len(segments),
			discBefore:   pendingDisc,
			cue:          inCue,
		}
		segments = append(segments, segment)
		if inCue && cueRemaining > 0 {
			cueRemaining -= pendingDuration
			if cueRemaining <= 0.001 {
				inCue = false
				cueRemaining = 0
			}
		}
		pending = nil
		pendingDuration = 0
		pendingHasKey = false
		pendingHasMap = false
		pendingDisc = 0
	}
	trailing := pending
	if len(segments) < 2 {
		return body
	}

	// DISCONTINUITY 分块（旧启发式以块为单位）。
	var blocks []hlsBlock
	for _, segment := range segments {
		if segment.discBefore > 0 && len(blocks) > 0 &&
			len(blocks[len(blocks)-1].segments) > 0 {
			blocks = append(blocks, hlsBlock{})
		}
		if len(blocks) == 0 {
			blocks = append(blocks, hlsBlock{})
		}
		last := &blocks[len(blocks)-1]
		last.segments = append(last.segments, segment)
		last.duration += segment.duration
	}

	totalDuration := 0.0
	maxBlockDuration := 0.0
	scopeDurations := map[string]float64{}
	templateDurations := map[string]float64{}
	for _, block := range blocks {
		totalDuration += block.duration
		if block.duration > maxBlockDuration {
			maxBlockDuration = block.duration
		}
	}
	for _, segment := range segments {
		if segment.scope != "" {
			scopeDurations[segment.scope] += segment.duration
		}
		templateDurations[segment.scope+"\x00"+segment.template] += segment.duration
	}
	if totalDuration <= 0 {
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
	mainTemplateKey := ""
	mainTemplateDuration := 0.0
	for key, duration := range templateDurations {
		if duration > mainTemplateDuration {
			mainTemplateKey = key
			mainTemplateDuration = duration
		}
	}
	mainHost := ""
	mainTemplate := ""
	for _, segment := range segments {
		if segment.scope == mainScope && mainHost == "" {
			mainHost = segment.host
		}
		if segment.scope+"\x00"+segment.template == mainTemplateKey {
			mainTemplate = segment.template
		}
	}

	// 显式标记段：强信号，点播直播都删（比例上限在最后把关）。
	removed := make([]bool, len(segments))
	for _, segment := range segments {
		if segment.cue {
			removed[segment.index] = true
		}
	}

	// 启发式只用于点播。
	heuristic := make([]bool, len(segments))
	if !isLive && maxBlockDuration > 0 {
		hasDominantScope := mainScope != "" && mainScopeDuration >= totalDuration*0.75
		ratioLimit := 0.2
		if totalDuration < 180 {
			ratioLimit = 0.25
		}

		// 异源广告候选块：整块不在主 scope、≤90s、占比有限。
		// 30s 以上的还要一个佐证信号（广告关键词，或该 scope
		// 只出现在这块），避免误删多 CDN 分发的正片段。
		foreignAd := make([]bool, len(blocks))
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
				if segment.keyword || segment.knownAdHost {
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
		cueBlock := make([]bool, len(blocks))
		for i, block := range blocks {
			cueBlock[i] = len(block.segments) > 0
			for _, segment := range block.segments {
				if !segment.cue {
					cueBlock[i] = false
				}
			}
		}

		isMain := make([]bool, len(blocks))
		mainDuration := 0.0
		firstMain, lastMain := -1, -1
		for i, block := range blocks {
			if foreignAd[i] || cueBlock[i] {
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

		if mainDuration >= totalDuration*0.7 {
			for i, block := range blocks {
				midrollShort := !isMain[i] && firstMain >= 0 &&
					i > firstMain &&
					i < lastMain &&
					block.duration > 0 &&
					block.duration <= 30
				if foreignAd[i] || midrollShort {
					for _, segment := range block.segments {
						heuristic[segment.index] = true
					}
				}
			}
			hlsMarkSpliceRuns(
				segments, heuristic, mainScope, mainHost, mainTemplate,
				mainTemplateKey, hasDominantScope, totalDuration, ratioLimit,
			)
		}
	}

	// 启发式删除总量上限：猜测信号删掉超过三成大概率是误判
	// （如多 CDN/多段正片），整批放弃，只保留显式标记删除。
	heuristicDuration := 0.0
	for _, segment := range segments {
		if heuristic[segment.index] && !removed[segment.index] {
			heuristicDuration += segment.duration
		}
	}
	if heuristicDuration > totalDuration*0.3 {
		heuristic = make([]bool, len(segments))
	}
	removedAny := false
	keptDuration := 0.0
	keptCount := 0
	firstKept := -1
	for _, segment := range segments {
		if removed[segment.index] || heuristic[segment.index] {
			removed[segment.index] = true
			removedAny = true
			continue
		}
		keptDuration += segment.duration
		keptCount++
		if firstKept < 0 {
			firstKept = segment.index
		}
	}
	if !removedAny || keptCount == 0 {
		return body
	}
	if isLive {
		// 直播窗口里广告段可占大半，但至少留 2 片、40% 时长，
		// 否则播放器无片可播/频繁卡顿，宁可这一轮不删。
		if keptCount < 2 || keptDuration < totalDuration*0.4 {
			return body
		}
	} else if keptDuration < totalDuration*0.5 {
		return body
	}

	// 删掉片头分片后，首个保留段之前的 DISCONTINUITY 数变了，
	// 同步修正 EXT-X-DISCONTINUITY-SEQUENCE（没有就补一行）；
	// 直播还要把 MEDIA-SEQUENCE 前移被删的片头片数，否则
	// 播放器会以为分片缺失/重复。点播不改 MEDIA-SEQUENCE，
	// 靠下面给隐式 IV 逐段补显式 IV（旧行为）。
	origDiscBeforeFirstKept := 0
	for i := 0; i <= firstKept; i++ {
		origDiscBeforeFirstKept += segments[i].discBefore
	}
	if origDiscBeforeFirstKept > 0 {
		found := false
		for i, line := range header {
			text := strings.TrimSpace(line)
			if strings.HasPrefix(text, "#EXT-X-DISCONTINUITY-SEQUENCE:") {
				value, _ := strconv.ParseInt(
					strings.TrimSpace(strings.TrimPrefix(text, "#EXT-X-DISCONTINUITY-SEQUENCE:")), 10, 64)
				header[i] = "#EXT-X-DISCONTINUITY-SEQUENCE:" +
					strconv.FormatInt(value+int64(origDiscBeforeFirstKept), 10)
				found = true
			}
		}
		if !found {
			header = append(header,
				"#EXT-X-DISCONTINUITY-SEQUENCE:"+strconv.Itoa(origDiscBeforeFirstKept))
		}
	}
	if isLive && firstKept > 0 {
		found := false
		for i, line := range header {
			text := strings.TrimSpace(line)
			if strings.HasPrefix(text, "#EXT-X-MEDIA-SEQUENCE:") {
				header[i] = "#EXT-X-MEDIA-SEQUENCE:" +
					strconv.FormatInt(mediaSequence+int64(firstKept), 10)
				found = true
			}
		}
		if !found {
			header = append(header,
				"#EXT-X-MEDIA-SEQUENCE:"+strconv.FormatInt(mediaSequence+int64(firstKept), 10))
		}
	}

	output := make([]string, 0, len(lines))
	output = append(output, header...)
	prevKept := -1
	emittedKey := ""
	emittedMap := ""
	keptIndex := 0
	emittedShift := 0
	for _, segment := range segments {
		if removed[segment.index] {
			continue
		}
		if prevKept >= 0 {
			if segment.index == prevKept+1 {
				// 原本相邻的保留段之间有几处 DISCONTINUITY
				// 就保留几处（正片自身的拼接点不许丢）。
				for i := 0; i < segment.discBefore; i++ {
					output = append(output, "#EXT-X-DISCONTINUITY")
				}
			} else if isLive {
				// 直播删段拼接处保留一处 DISCONTINUITY：
				// 广告段前后时间戳通常不连续，靠它让播放器
				// 重置时间线。点播保持无缝拼接（旧行为）。
				bounded := segment.discBefore > 0
				for i := prevKept + 1; i < segment.index && !bounded; i++ {
					bounded = segments[i].discBefore > 0
				}
				if bounded {
					output = append(output, "#EXT-X-DISCONTINUITY")
				}
			}
		}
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
			if hlsIsCueMarkerLine(trimmed) {
				// 广告区间标记随删段一并去掉，保留段上残留的
				// CUE-IN/SCTE35-IN 也清掉，免得播放器误判。
				continue
			}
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
		prevKept = segment.index
	}
	for _, line := range trailing {
		if hlsIsCueMarkerLine(strings.TrimSpace(line)) {
			continue
		}
		output = append(output, line)
	}
	output = append(output, footer...)
	return strings.Join(output, "\n")
}

// 无 DISCONTINUITY 的拼接广告识别：把分片按（scope+文件名模板）
// 切成连续段（run），非正片段综合打分——scope 突变 1、异域名
// 再 1、广告关键词 2、KEY/MAP 变化 2、分片时长异常 1、模板
// 突变 1、夹在正片之间 1；夹心段 ≥4、片头/片尾段 ≥5 才删。
// 已知广告域名、或主 scope 占 ≥75% 时单次出现的异源短段
// （与分块异源规则同口径）直接删。多 CDN 轮换分发时异源
// scope 反复出现且无关键词/时长异常，分数不够不会误删。
func hlsMarkSpliceRuns(
	segments []hlsSegment,
	heuristic []bool,
	mainScope, mainHost, mainTemplate, mainTemplateKey string,
	hasDominantScope bool,
	totalDuration, ratioLimit float64,
) {
	type run struct {
		start, end int
		duration   float64
	}
	var runs []run
	for i, segment := range segments {
		key := segment.scope + "\x00" + segment.template
		if i > 0 {
			previous := segments[i-1]
			if previous.scope+"\x00"+previous.template == key {
				runs[len(runs)-1].end = i + 1
				runs[len(runs)-1].duration += segment.duration
				continue
			}
		}
		runs = append(runs, run{start: i, end: i + 1, duration: segment.duration})
	}
	scopeRuns := map[string]int{}
	for _, current := range runs {
		scopeRuns[segments[current.start].scope]++
	}

	// 正片分片时长中位数（时长异常的参照）。
	var mainDurations []float64
	mainKeys := map[string]bool{}
	for _, segment := range segments {
		if segment.scope+"\x00"+segment.template == mainTemplateKey &&
			segment.duration > 0 {
			mainDurations = append(mainDurations, segment.duration)
		}
		if segment.scope == mainScope {
			mainKeys[segment.effectiveKey+"\x00"+segment.effectiveMap] = true
		}
	}
	median := 0.0
	if len(mainDurations) > 0 {
		sort.Float64s(mainDurations)
		median = mainDurations[len(mainDurations)/2]
	}

	for _, current := range runs {
		first := segments[current.start]
		last := segments[current.end-1]
		if first.scope+"\x00"+first.template == mainTemplateKey {
			continue
		}
		if current.duration <= 0 || current.duration > 90 ||
			current.duration > totalDuration*ratioLimit {
			continue
		}
		mainBefore, mainAfter := false, false
		for i := 0; i < current.start; i++ {
			if segments[i].scope == mainScope {
				mainBefore = true
				break
			}
		}
		for i := current.end; i < len(segments); i++ {
			if segments[i].scope == mainScope {
				mainAfter = true
				break
			}
		}
		if !mainBefore && !mainAfter {
			continue
		}
		sandwiched := mainBefore && mainAfter

		foreignHost := first.host != "" && mainHost != "" && first.host != mainHost
		scopeDiff := first.scope != mainScope
		templateDiff := first.template != mainTemplate
		keyword, knownAdHost := false, false
		for i := current.start; i < current.end; i++ {
			keyword = keyword || segments[i].keyword
			knownAdHost = knownAdHost || segments[i].knownAdHost
		}
		// KEY/MAP 变化只在正片自身不轮换 KEY 时算信号，
		// 且要与相邻正片段比（相邻也是异源段时无从判断）。
		keyChange := false
		if len(mainKeys) <= 1 {
			if current.start > 0 && segments[current.start-1].scope == mainScope &&
				(first.effectiveKey != segments[current.start-1].effectiveKey ||
					first.effectiveMap != segments[current.start-1].effectiveMap) {
				keyChange = true
			}
			if current.end < len(segments) && segments[current.end].scope == mainScope &&
				(last.effectiveKey != segments[current.end].effectiveKey ||
					last.effectiveMap != segments[current.end].effectiveMap) {
				keyChange = true
			}
		}
		count := current.end - current.start
		average := current.duration / float64(count)
		durationAnomaly := count >= 2 && median > 0 &&
			(average <= median*0.65 || average >= median*1.55)
		onlyRunScope := scopeRuns[first.scope] == 1

		remove := false
		switch {
		case knownAdHost && foreignHost:
			remove = true
		case foreignHost && hasDominantScope && onlyRunScope &&
			(current.duration < 30 || keyword):
			remove = true
		default:
			score := 0
			if scopeDiff {
				score++
			}
			if foreignHost {
				score++
			}
			if keyword {
				score += 2
			}
			if keyChange {
				score += 2
			}
			if durationAnomaly {
				score++
			}
			if templateDiff {
				score++
			}
			if sandwiched {
				score++
			}
			if sandwiched {
				remove = score >= 4
			} else {
				remove = score >= 5
			}
		}
		if !remove {
			continue
		}
		for i := current.start; i < current.end; i++ {
			heuristic[i] = true
		}
	}
}
