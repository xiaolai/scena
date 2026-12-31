package state

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
	"github.com/xiaolai/scena/apps/linux/internal/models"
)

// LookupDouban performs a polite, serialized, zero-retry, circuit-breaker-guarded Douban rating lookup.
func (s *RatingsService) LookupDouban(ctx context.Context, title, originalTitle string, year *int) (score *float64, votes *int, doubanID string, blocked bool, searchURL string) {
	searchURL = DoubanSearchURL(title, originalTitle)
	if s.prefs == nil {
		return nil, nil, "", false, searchURL
	}
	query := strings.TrimSpace(title)
	if originalTitle != "" && hasCJK(originalTitle) {
		query = strings.TrimSpace(originalTitle)
	}
	if query == "" {
		return nil, nil, "", false, searchURL
	}
	normKey := strings.ToLower(strings.TrimSpace(title))
	if year != nil {
		normKey = fmt.Sprintf("%s_%d", normKey, *year)
	}

	// Serialize Douban admission, spacing sleep, post-wait breaker/cache recheck, and HTTP call.
	s.doubanMu.Lock()
	defer s.doubanMu.Unlock()

	checkState := func() (snap models.Preferences, cachedScore *float64, cachedVotes *int, cachedID string, hit, isBlocked bool) {
		snap = s.prefs.Snapshot()
		if !snap.DoubanEnabled {
			return snap, nil, nil, "", false, false
		}
		if snap.DoubanBreakerUntilUnix > time.Now().Unix() {
			return snap, nil, nil, "", false, true
		}
		s.mu.Lock()
		handle := s.cacheHandle
		s.mu.Unlock()
		if s.kernel != nil && handle != "" {
			if cached, err := s.kernel.GetRatingsDouban(handle, normKey); err == nil && cached != nil {
				switch cached.Status {
				case "hit":
					var votes *int
					if cached.Votes != nil {
						vi := int(*cached.Votes)
						votes = &vi
					}
					return snap, cached.Rating, votes, safeStrPtr(cached.DoubanID), true, false
				case "blocked":
					return snap, nil, nil, "", true, true
				case "miss":
					return snap, nil, nil, "", true, false
				}
			}
		}
		return snap, nil, nil, "", false, false
	}

	snap, cs, cv, cid, hit, isBlocked := checkState()
	if !snap.DoubanEnabled {
		return nil, nil, "", false, searchURL
	}
	if isBlocked {
		return nil, nil, "", true, searchURL
	}
	if hit {
		return cs, cv, cid, false, searchURL
	}

	if wait := 2500*time.Millisecond - time.Since(s.lastDoubanCallAt); wait > 0 {
		timer := time.NewTimer(wait)
		select {
		case <-timer.C:
		case <-ctx.Done():
			timer.Stop()
			return nil, nil, "", false, searchURL
		}
		// Recheck enabled flag, circuit breaker, and cache after waiting.
		snap, cs, cv, cid, hit, isBlocked = checkState()
		if !snap.DoubanEnabled {
			return nil, nil, "", false, searchURL
		}
		if isBlocked {
			return nil, nil, "", true, searchURL
		}
		if hit {
			return cs, cv, cid, false, searchURL
		}
	}

	endpoint := DoubanDefaultSuggestURL
	if custom := ValidatedHTTPSURL(snap.DoubanEndpoint); custom != "" {
		endpoint = custom
	}
	now := time.Now()
	s.lastDoubanCallAt = now

	boundOrigin := ""
	doubanToken := s.effectiveDoubanToken(snap)
	sendTok := ""
	if ShouldSendDoubanToken(endpoint, doubanToken, snap.DoubanTokenOrigin) {
		boundOrigin = EndpointOrigin(snap.DoubanTokenOrigin)
		sendTok = doubanToken
	}
	doubanClient := doubanRedirectClient(s.client(), boundOrigin)

	var body []byte
	statusCode := 0
	if b, code, usedRust, dErr := s.doSpecRequest(ctx, coreabi.RatingsHTTPBuildRequest{
		Provider:       "douban_suggest",
		Query:          query,
		DoubanEndpoint: endpoint,
		DoubanToken:    sendTok,
	}, doubanClient); usedRust {
		if dErr != nil {
			return nil, nil, "", false, searchURL
		}
		body = b
		statusCode = code
	} else {
		reqURL := endpoint + "?q=" + url.QueryEscape(query)
		req, err := http.NewRequestWithContext(ctx, http.MethodGet, reqURL, nil)
		if err != nil {
			return nil, nil, "", false, searchURL
		}
		req.Header.Set("User-Agent", "Scena/1.0 (Linux)")
		if sendTok != "" {
			req.Header.Set("Authorization", "Bearer "+sendTok)
		}
		resp, err := doubanClient.Do(req)
		if err != nil {
			return nil, nil, "", false, searchURL
		}
		defer resp.Body.Close()
		body, _ = io.ReadAll(io.LimitReader(resp.Body, 512*1024))
		statusCode = resp.StatusCode
	}

	var rustDouban rustDoubanSuggestResp
	usedRustDouban := false
	isCaptcha := false
	if k := s.httpKernel(); k != nil {
		if pErr := k.ParseRatingsResponse(coreabi.RatingsHTTPParseRequest{
			Provider: "douban_suggest",
			Body:     string(body),
		}, &rustDouban); pErr == nil {
			usedRustDouban = true
			isCaptcha = rustDouban.CaptchaDetected
		}
	}
	if !usedRustDouban {
		bodyLow := strings.ToLower(string(body))
		for _, m := range doubanCaptchaMarkers {
			if strings.Contains(bodyLow, m) {
				isCaptcha = true
				break
			}
		}
	}
	if statusCode == 403 || statusCode == 418 || statusCode == 429 || isCaptcha {
		until := now.Add(DoubanBreakerDuration).Unix()
		_ = s.prefs.Update(func(p *models.Preferences) { p.DoubanBreakerUntilUnix = until })
		if s.kernel != nil && s.cacheHandle != "" {
			_ = s.kernel.PutRatingsDouban(s.cacheHandle, coreabi.RatingsDoubanEntry{
				NormKey:        normKey,
				Status:         "blocked",
				Source:         "suggest",
				FetchedAtEpoch: now.Unix(),
				ExpiresAtEpoch: until,
			})
		}
		return nil, nil, "", true, searchURL
	}
	if statusCode != 200 {
		return nil, nil, "", false, searchURL
	}
	if usedRustDouban {
		if len(rustDouban.Items) == 0 {
			if s.kernel != nil && s.cacheHandle != "" {
				_ = s.kernel.PutRatingsDouban(s.cacheHandle, coreabi.RatingsDoubanEntry{
					NormKey:        normKey,
					Status:         "miss",
					Source:         "suggest",
					FetchedAtEpoch: now.Unix(),
					ExpiresAtEpoch: now.Unix() + DoubanMissCacheTTLSeconds,
				})
			}
			return nil, nil, "", false, searchURL
		}
		pick := rustDouban.Items[0]
		if year != nil {
			for _, it := range rustDouban.Items {
				if it.Year != nil && *it.Year == *year {
					pick = it
					break
				}
			}
		}
		id := strings.TrimSpace(pick.DoubanID)
		var idPtr, titlePtr *string
		var votesPtr *int64
		if id != "" {
			idPtr = &id
		}
		if pick.Title != "" {
			tp := pick.Title
			titlePtr = &tp
		}
		if pick.Votes != nil {
			vp := int64(*pick.Votes)
			votesPtr = &vp
		}
		if s.kernel != nil && s.cacheHandle != "" {
			_ = s.kernel.PutRatingsDouban(s.cacheHandle, coreabi.RatingsDoubanEntry{
				NormKey:        normKey,
				Status:         "hit",
				DoubanID:       idPtr,
				Title:          titlePtr,
				Rating:         pick.Rating,
				Votes:          votesPtr,
				Source:         "suggest",
				FetchedAtEpoch: now.Unix(),
				ExpiresAtEpoch: now.Unix() + DoubanHitCacheTTLSeconds,
			})
		}
		return pick.Rating, pick.Votes, id, false, searchURL
	}
	var items []struct {
		ID    string `json:"id"`
		Title string `json:"title"`
		Year  string `json:"year"`
		Rate  string `json:"rate"`
	}
	if err := json.Unmarshal(body, &items); err != nil || len(items) == 0 {
		if s.kernel != nil && s.cacheHandle != "" {
			_ = s.kernel.PutRatingsDouban(s.cacheHandle, coreabi.RatingsDoubanEntry{
				NormKey:        normKey,
				Status:         "miss",
				Source:         "suggest",
				FetchedAtEpoch: now.Unix(),
				ExpiresAtEpoch: now.Unix() + DoubanMissCacheTTLSeconds,
			})
		}
		return nil, nil, "", false, searchURL
	}
	pick := items[0]
	if year != nil {
		ys := strconv.Itoa(*year)
		for _, it := range items {
			if strings.TrimSpace(it.Year) == ys {
				pick = it
				break
			}
		}
	}
	var parsedScore *float64
	if pick.Rate != "" {
		if f, err := strconv.ParseFloat(strings.TrimSpace(pick.Rate), 64); err == nil && f > 0 && f <= 10 {
			parsedScore = &f
		}
	}
	id := strings.TrimSpace(pick.ID)
	var idPtr, titlePtr *string
	if id != "" {
		idPtr = &id
	}
	if pick.Title != "" {
		tp := pick.Title
		titlePtr = &tp
	}
	if s.kernel != nil && s.cacheHandle != "" {
		_ = s.kernel.PutRatingsDouban(s.cacheHandle, coreabi.RatingsDoubanEntry{
			NormKey:        normKey,
			Status:         "hit",
			DoubanID:       idPtr,
			Title:          titlePtr,
			Rating:         parsedScore,
			Source:         "suggest",
			FetchedAtEpoch: now.Unix(),
			ExpiresAtEpoch: now.Unix() + DoubanHitCacheTTLSeconds,
		})
	}
	return parsedScore, nil, id, false, searchURL
}

func safeStrPtr(p *string) string {
	if p == nil {
		return ""
	}
	return *p
}

func hasCJK(s string) bool {
	for _, r := range s {
		if r >= 0x4E00 && r <= 0x9FFF {
			return true
		}
	}
	return false
}
