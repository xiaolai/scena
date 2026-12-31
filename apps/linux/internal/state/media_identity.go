package state

import (
	"encoding/json"
	"net/url"
	"strconv"
	"strings"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
)

type rawMediaIdentityPayload struct {
	JSONLDBlocks       []string                  `json:"jsonLDBlocks"`
	OGTitle            string                    `json:"ogTitle"`
	OGType             string                    `json:"ogType"`
	OGImage            string                    `json:"ogImage"`
	MetaTitle          string                    `json:"metaTitle"`
	DocumentTitle      string                    `json:"documentTitle"`
	Href               string                    `json:"href"`
	MediaSessionTitle  string                    `json:"mediaSessionTitle"`
	MediaSessionArtist string                    `json:"mediaSessionArtist"`
	DOMTitle           string                    `json:"domTitle"`
	DOMYear            *int                      `json:"domYear"`
	DOMMediaTypeHint   string                    `json:"domMediaTypeHint"`
	DOMWatchProviders  []WebChannelWatchProvider `json:"domWatchProviders"`
}

var genericIdentityTitles = map[string]bool{
	"netflix": true, "home": true, "browse": true, "sign in": true,
	"prime video": true, "amazon prime video": true,
	"home - netflix": true, "browse - netflix": true,
}

var identitySiteSuffixes = []string{
	" - Netflix", " | Netflix", " - Prime Video", " | Prime Video",
	" - IMDb", " | IMDb", " - 爱奇艺", " - 哔哩哔哩", " - bilibili",
	" - Netflix Official Site",
}

// ParseMediaIdentityJSON converts the read-only JS payload emitted by scena-cef-helper into a canonical identity.
func ParseMediaIdentityJSON(rawJSON string, ch models.ChannelInfo, currentURL string) *WebChannelMediaIdentity {
	if ch.Section == models.SectionListening || ch.Section == models.SectionReading {
		return nil
	}
	if len(rawJSON) == 0 || len(rawJSON) > MaxMediaIdentityJSONBytes {
		return nil
	}
	var payload rawMediaIdentityPayload
	if err := json.Unmarshal([]byte(rawJSON), &payload); err != nil {
		return nil
	}
	pageURL := ValidatedHTTPSURL(payload.Href)
	if pageURL == "" {
		pageURL = ValidatedHTTPSURL(currentURL)
	}
	if pageURL == "" {
		return nil
	}
	urlIMDb := extractIMDbIDFromURL(pageURL)
	providers := filterDOMWatchProviders(payload.DOMWatchProviders, pageURL)
	isCN := strings.EqualFold(ch.Category, "cn")

	// 1. Inspect up to 8 JSON-LD blocks (<= 16 KB each).
	limit := len(payload.JSONLDBlocks)
	if limit > MaxMediaIdentityBlocks {
		limit = MaxMediaIdentityBlocks
	}
	for i := 0; i < limit; i++ {
		blk := payload.JSONLDBlocks[i]
		if len(blk) == 0 || len(blk) > MaxMediaIdentityBlockBytes {
			continue
		}
		var doc any
		if err := json.Unmarshal([]byte(blk), &doc); err != nil {
			continue
		}
		if hit := findJSONLDMediaHit(doc, 0); hit != nil {
			if hit.IMDbID == "" {
				hit.IMDbID = urlIMDb
			}
			hit.CanonicalURL = pageURL
			hit.IsCNChannel = isCN
			hit.Source = "json-ld"
			hit.WatchProviders = providers
			return hit
		}
	}

	// 2. Fallback strictly requires a verified detail/watch route.
	if !isMediaDetailRoute(pageURL, ch.Descriptor) {
		return nil
	}
	domTitle := cleanIdentityCandidate(payload.DOMTitle, ch.Name())
	ogTitle := cleanIdentityCandidate(payload.OGTitle, ch.Name())
	metaTitle := cleanIdentityCandidate(payload.MetaTitle, ch.Name())
	docTitle := cleanIdentityCandidate(payload.DocumentTitle, ch.Name())
	msTitle := cleanIdentityCandidate(payload.MediaSessionTitle, ch.Name())

	chosen := domTitle
	source := "title"
	if chosen == "" && ogTitle != "" {
		chosen = ogTitle
		source = "og"
	}
	if chosen == "" {
		chosen = metaTitle
	}
	if chosen == "" {
		chosen = docTitle
	}
	if chosen == "" {
		chosen = msTitle
	}
	if chosen == "" {
		return nil
	}
	title, extractedYear := stripTrailingYear(chosen)
	if title == "" || genericIdentityTitles[strings.ToLower(title)] {
		return nil
	}
	var year *int
	if payload.DOMYear != nil && *payload.DOMYear >= 1888 && *payload.DOMYear <= 2035 {
		y := *payload.DOMYear
		year = &y
	} else if extractedYear != nil {
		year = extractedYear
	}
	kind := "movie"
	lowerHint := strings.ToLower(strings.TrimSpace(payload.DOMMediaTypeHint))
	lowerOG := strings.ToLower(payload.OGType)
	if lowerHint == "tv" || strings.Contains(lowerOG, "tv") || strings.Contains(lowerOG, "episode") || strings.Contains(lowerOG, "series") {
		kind = "tv"
	}
	showTitle := ""
	if kind == "tv" {
		showTitle = title
	}
	return &WebChannelMediaIdentity{
		Kind:           kind,
		Title:          title,
		ShowTitle:      showTitle,
		Year:           year,
		IMDbID:         urlIMDb,
		CanonicalURL:   pageURL,
		IsCNChannel:    isCN,
		Source:         source,
		WatchProviders: providers,
	}
}

func isMediaDetailRoute(rawURL string, desc coreabi.WebChannelDescriptor) bool {
	u, err := url.Parse(rawURL)
	if err != nil || !strings.EqualFold(u.Scheme, "https") {
		return false
	}
	p := strings.ToLower(u.Path)
	for _, pat := range desc.HistoryPatterns {
		lp := strings.ToLower(strings.TrimSpace(pat))
		if lp != "" && strings.Contains(p, lp) {
			return true
		}
	}
	host := strings.ToLower(u.Hostname())
	if (host == "netflix.com" || strings.HasSuffix(host, ".netflix.com")) && u.Query().Get("jbv") != "" {
		jbv := u.Query().Get("jbv")
		allDigits := len(jbv) > 0
		for _, r := range jbv {
			if r < '0' || r > '9' {
				allDigits = false
				break
			}
		}
		if allDigits {
			return true
		}
	}
	for _, marker := range []string{"/title/", "/detail/", "/movies/", "/series/", "/show/"} {
		if strings.Contains(p, marker) {
			return true
		}
	}
	return false
}

func extractIMDbIDFromURL(rawURL string) string {
	if k := coreabi.Shared(); k != nil {
		var resp struct {
			IMDbID string `json:"imdbId"`
		}
		if err := k.Dispatch("ratings_match.normalize_identity", map[string]any{"url": rawURL, "rawId": rawURL}, &resp); err == nil {
			return resp.IMDbID
		}
	}
	u, err := url.Parse(rawURL)
	if err != nil {
		return ""
	}
	host := strings.ToLower(u.Hostname())
	if host != "imdb.com" && host != "www.imdb.com" && host != "m.imdb.com" {
		return ""
	}
	parts := strings.Split(u.Path, "/")
	for i := 0; i+1 < len(parts); i++ {
		if parts[i] == "title" {
			cand := strings.ToLower(parts[i+1])
			if reIMDbID.MatchString(cand) {
				return cand
			}
		}
	}
	return ""
}

func findJSONLDMediaHit(node any, depth int) *WebChannelMediaIdentity {
	if depth > 4 || node == nil {
		return nil
	}
	if arr, ok := node.([]any); ok {
		for _, it := range arr {
			if hit := findJSONLDMediaHit(it, depth+1); hit != nil {
				return hit
			}
		}
		return nil
	}
	m, ok := node.(map[string]any)
	if !ok {
		return nil
	}
	types := extractJSONLDTypes(m["@type"])
	matched := ""
	for _, t := range types {
		if t == "movie" || t == "tvseries" || t == "tvseason" || t == "tvepisode" {
			matched = t
			break
		}
	}
	if matched != "" {
		imdbID, doubanID := extractSameAsIDs(m["sameAs"])
		if matched == "tvepisode" {
			series, _ := m["partOfSeries"].(map[string]any)
			seriesName, _ := series["name"].(string)
			epName, _ := m["name"].(string)
			sImdb, sDouban := extractSameAsIDs(series["sameAs"])
			if sImdb != "" {
				imdbID = sImdb
			}
			if sDouban != "" {
				doubanID = sDouban
			}
			rawTitle := strings.TrimSpace(seriesName)
			if rawTitle == "" {
				rawTitle = strings.TrimSpace(epName)
			}
			if rawTitle == "" {
				return nil
			}
			title, y := stripTrailingYear(cleanSiteSuffixes(rawTitle, ""))
			if y == nil {
				y = extractJSONLDYear(series)
				if y == nil {
					y = extractJSONLDYear(m)
				}
			}
			orig, _ := series["alternateName"].(string)
			if orig == "" {
				orig, _ = m["alternateName"].(string)
			}
			return &WebChannelMediaIdentity{
				Kind:          "tv",
				Title:         title,
				OriginalTitle: strings.TrimSpace(orig),
				ShowTitle:     strings.TrimSpace(seriesName),
				Year:          y,
				IMDbID:        imdbID,
				DoubanID:      doubanID,
			}
		}
		rawName, _ := m["name"].(string)
		rawName = strings.TrimSpace(rawName)
		if rawName == "" {
			return nil
		}
		title, y := stripTrailingYear(cleanSiteSuffixes(rawName, ""))
		if y == nil {
			y = extractJSONLDYear(m)
		}
		kind := "movie"
		showTitle := ""
		if matched == "tvseries" || matched == "tvseason" {
			kind = "tv"
			showTitle = title
		}
		orig, _ := m["alternateName"].(string)
		return &WebChannelMediaIdentity{
			Kind:          kind,
			Title:         title,
			OriginalTitle: strings.TrimSpace(orig),
			ShowTitle:     showTitle,
			Year:          y,
			IMDbID:        imdbID,
			DoubanID:      doubanID,
		}
	}
	if graph, ok := m["@graph"]; ok {
		return findJSONLDMediaHit(graph, depth+1)
	}
	return nil
}

func extractJSONLDTypes(v any) []string {
	switch x := v.(type) {
	case string:
		return []string{strings.ToLower(strings.TrimSpace(x))}
	case []any:
		out := make([]string, 0, len(x))
		for _, it := range x {
			if s, ok := it.(string); ok {
				out = append(out, strings.ToLower(strings.TrimSpace(s)))
			}
		}
		return out
	default:
		return nil
	}
}

func extractSameAsIDs(v any) (imdb, douban string) {
	var items []string
	switch x := v.(type) {
	case string:
		items = []string{x}
	case []any:
		for _, it := range x {
			if s, ok := it.(string); ok {
				items = append(items, s)
			}
		}
	}
	for _, raw := range items {
		safe := ValidatedHTTPSURL(raw)
		if safe == "" {
			continue
		}
		if imdb == "" {
			imdb = extractIMDbIDFromURL(safe)
		}
		if douban == "" {
			if u, err := url.Parse(safe); err == nil && strings.EqualFold(u.Hostname(), "movie.douban.com") {
				parts := strings.Split(u.Path, "/")
				for i := 0; i+1 < len(parts); i++ {
					if parts[i] == "subject" && reDoubanID.MatchString(parts[i+1]) {
						douban = parts[i+1]
						break
					}
				}
			}
		}
	}
	return imdb, douban
}

func extractJSONLDYear(m map[string]any) *int {
	if m == nil {
		return nil
	}
	for _, key := range []string{"datePublished", "startDate", "copyrightYear"} {
		switch x := m[key].(type) {
		case float64:
			y := int(x)
			if y >= 1888 && y <= 2200 {
				return &y
			}
		case string:
			s := strings.TrimSpace(x)
			if len(s) >= 4 {
				if y, err := strconv.Atoi(s[:4]); err == nil && y >= 1888 && y <= 2200 {
					return &y
				}
			}
		}
	}
	return nil
}

func cleanSiteSuffixes(text, channelName string) string {
	out := strings.TrimSpace(text)
	for _, sfx := range identitySiteSuffixes {
		if strings.HasSuffix(strings.ToLower(out), strings.ToLower(sfx)) {
			out = strings.TrimSpace(out[:len(out)-len(sfx)])
		}
	}
	if channelName != "" {
		for _, sep := range []string{" - ", " | ", " — "} {
			suf := sep + channelName
			if strings.HasSuffix(strings.ToLower(out), strings.ToLower(suf)) {
				out = strings.TrimSpace(out[:len(out)-len(suf)])
			}
		}
	}
	if len(out) > 6 && strings.HasPrefix(strings.ToLower(out), "watch ") {
		rest := strings.TrimSpace(out[6:])
		if rest != "" {
			out = rest
		}
	}
	return out
}

func cleanIdentityCandidate(raw, channelName string) string {
	t := strings.TrimSpace(raw)
	if t == "" || genericIdentityTitles[strings.ToLower(t)] {
		return ""
	}
	t = cleanSiteSuffixes(t, channelName)
	if t == "" || strings.EqualFold(t, channelName) || genericIdentityTitles[strings.ToLower(t)] {
		return ""
	}
	return t
}

func stripTrailingYear(text string) (string, *int) {
	if m := reTrailingYear.FindStringSubmatch(strings.TrimSpace(text)); len(m) == 3 {
		if y, err := strconv.Atoi(m[2]); err == nil {
			return strings.TrimSpace(m[1]), &y
		}
	}
	return strings.TrimSpace(text), nil
}

func filterDOMWatchProviders(raw []WebChannelWatchProvider, pageURL string) []WebChannelWatchProvider {
	if len(raw) == 0 {
		return nil
	}
	deniedSub := []string{"watchlist", "added by", "sign in", "create account", "see all", "more options", "add to list", "episodes", "trailer"}
	deniedPref := []string{"add ", "added ", "remove ", "sign ", "log in", "create ", "watch options", "watch now"}
	allowedOffer := map[string]bool{"subscription": true, "free": true, "rent": true, "buy": true}
	seen := map[string]bool{}
	var out []WebChannelWatchProvider
	pageParsed, _ := url.Parse(pageURL)
	isIMDb := pageParsed != nil && (strings.EqualFold(pageParsed.Hostname(), "imdb.com") || strings.EqualFold(pageParsed.Hostname(), "www.imdb.com") || strings.EqualFold(pageParsed.Hostname(), "m.imdb.com"))

	for _, it := range raw {
		if len(out) >= 20 {
			break
		}
		if strings.ContainsAny(it.Name, "\r\n") {
			continue
		}
		name := strings.TrimSpace(it.Name)
		if name == "" || len(name) > 48 {
			continue
		}
		low := strings.ToLower(name)
		skip := false
		for _, d := range deniedSub {
			if strings.Contains(low, d) {
				skip = true
				break
			}
		}
		for _, d := range deniedPref {
			if strings.HasPrefix(low, d) {
				skip = true
				break
			}
		}
		if skip {
			continue
		}
		offer := strings.ToLower(strings.TrimSpace(it.Offer))
		if !allowedOffer[offer] {
			offer = "subscription"
		}
		key := low + "|" + offer
		if seen[key] {
			continue
		}
		seen[key] = true
		href := strings.TrimSpace(it.Href)
		lowHref := strings.ToLower(href)
		if strings.Contains(lowHref, "watchlist") || strings.Contains(lowHref, "registration/signin") || strings.Contains(lowHref, "ap/signin") {
			continue
		}
		safeHref := ""
		if strings.HasPrefix(href, "/") && isIMDb && pageParsed != nil {
			if rel, err := url.Parse(href); err == nil {
				safeHref = ValidatedHTTPSURL(pageParsed.ResolveReference(rel).String())
			}
		} else {
			safeHref = ValidatedHTTPSURL(href)
		}
		out = append(out, WebChannelWatchProvider{Name: name, Offer: offer, Href: safeHref})
	}
	return out
}

