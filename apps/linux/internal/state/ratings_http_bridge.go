package state

import (
	"context"
	"fmt"
	"io"
	"net/http"
	"time"

	"github.com/xiaolai/scena/apps/linux/internal/coreabi"
)

func (s *RatingsService) httpKernel() *coreabi.Kernel {
	if s != nil && s.kernel != nil {
		return s.kernel
	}
	return coreabi.Shared()
}

func (s *RatingsService) fetchTMDBEnrichmentViaRust(
	ctx context.Context,
	title, mtype, lang, region, key string,
	year *int,
	catalog *ChannelCatalog,
	isVisible func(string) bool,
) (ok bool, imdbID, posterURL, overview, attribution string, tmdbID *int, providers []AvailableOnProvider) {
	k := s.httpKernel()
	if k == nil {
		return false, "", "", "", "", nil, nil
	}
	searchBody, sCode, used, sErr := s.doSpecRequest(ctx, coreabi.RatingsHTTPBuildRequest{
		Provider:      "tmdb_search",
		Query:         title,
		MediaType:     mtype,
		Year:          year,
		Language:      lang,
		APIKeyOrToken: key,
	}, nil)
	if !used || sErr != nil || sCode != http.StatusOK {
		return used, "", "", "", "", nil, nil
	}
	var searchParsed rustTMDBSearchResp
	if err := k.ParseRatingsResponse(coreabi.RatingsHTTPParseRequest{
		Provider:  "tmdb_search",
		Body:      string(searchBody),
		MediaType: mtype,
	}, &searchParsed); err != nil || len(searchParsed.Items) == 0 {
		return true, "", "", "", "", nil, nil
	}
	hit := searchParsed.Items[0]
	tid := hit.ID
	tid64 := int64(tid)
	tmdbID = &tid
	if hit.PosterPath != "" {
		posterURL = "https://image.tmdb.org/t/p/w500" + hit.PosterPath
	}
	overview = hit.Overview

	if detBody, dCode, dUsed, dErr := s.doSpecRequest(ctx, coreabi.RatingsHTTPBuildRequest{
		Provider:      "tmdb_details",
		TMDBID:        &tid64,
		MediaType:     mtype,
		Language:      lang,
		APIKeyOrToken: key,
	}, nil); dUsed && dErr == nil && dCode == http.StatusOK {
		var det rustTMDBDetailResp
		if k.ParseRatingsResponse(coreabi.RatingsHTTPParseRequest{
			Provider:  "tmdb_details",
			Body:      string(detBody),
			MediaType: mtype,
		}, &det) == nil {
			if det.Detail.PosterPath != "" {
				posterURL = "https://image.tmdb.org/t/p/w500" + det.Detail.PosterPath
			}
			if det.Detail.Overview != "" {
				overview = det.Detail.Overview
			}
			if det.Detail.IMDbID != "" {
				imdbID = det.Detail.IMDbID
			}
		}
	}

	if wpBody, wCode, wUsed, wErr := s.doSpecRequest(ctx, coreabi.RatingsHTTPBuildRequest{
		Provider:      "tmdb_watch_providers",
		TMDBID:        &tid64,
		MediaType:     mtype,
		APIKeyOrToken: key,
	}, nil); wUsed && wErr == nil && wCode == http.StatusOK {
		var wp rustTMDBWatchProvidersResp
		if k.ParseRatingsResponse(coreabi.RatingsHTTPParseRequest{
			Provider: "tmdb_watch_providers",
			Body:     string(wpBody),
			Region:   region,
		}, &wp) == nil && wp.RegionCode != "" {
			attribution = "JustWatch / TMDb"
			add := func(offer string, rows []struct {
				ProviderName string `json:"providerName"`
			}) {
				for _, p := range rows {
					sym, slug, pid, inScena := MatchProviderToChannel(p.ProviderName, catalog, isVisible)
					providers = append(providers, AvailableOnProvider{
						Name:         p.ProviderName,
						Offer:        offer,
						SymbolSlug:   sym,
						ChannelSlug:  slug,
						PluginID:     pid,
						URL:          ValidatedHTTPSURL(wp.Link),
						OpensInScena: inScena,
					})
				}
			}
			add("subscription", wp.Flatrate)
			add("free", wp.Free)
			add("rent", wp.Rent)
			add("buy", wp.Buy)
		}
	}
	return true, imdbID, posterURL, overview, attribution, tmdbID, providers
}

func (s *RatingsService) doSpecRequest(ctx context.Context, specReq coreabi.RatingsHTTPBuildRequest, client *http.Client) (body []byte, statusCode int, usedRust bool, err error) {
	k := s.httpKernel()
	if k == nil {
		return nil, 0, false, nil
	}
	spec, sErr := k.BuildRatingsRequest(specReq)
	if sErr != nil || spec.URL == "" {
		return nil, 0, false, nil
	}
	reqCtx := ctx
	if spec.TimeoutMS > 0 {
		var cancel context.CancelFunc
		reqCtx, cancel = context.WithTimeout(ctx, time.Duration(spec.TimeoutMS)*time.Millisecond)
		defer cancel()
	}
	method := spec.Method
	if method == "" {
		method = http.MethodGet
	}
	req, rErr := http.NewRequestWithContext(reqCtx, method, spec.URL, nil)
	if rErr != nil {
		return nil, 0, true, rErr
	}
	for hk, hv := range spec.Headers {
		req.Header.Set(hk, hv)
	}
	req.Header.Set("User-Agent", "Scena/1.0 (Linux)")
	if client == nil {
		client = s.client()
	}
	resp, dErr := client.Do(req)
	if dErr != nil {
		return nil, 0, true, dErr
	}
	defer resp.Body.Close()
	limit := spec.MaxResponseBytes
	if limit <= 0 {
		limit = 2 * 1024 * 1024
	}
	data, rdErr := io.ReadAll(io.LimitReader(resp.Body, limit+1))
	if rdErr != nil {
		return nil, resp.StatusCode, true, rdErr
	}
	if int64(len(data)) > limit {
		return nil, resp.StatusCode, true, fmt.Errorf("ratings response exceeded %d bytes", limit)
	}
	return data, resp.StatusCode, true, nil
}

type rustTMDBSearchResp struct {
	Items []struct {
		ID           int    `json:"id"`
		MediaType    string `json:"mediaType"`
		Title        string `json:"title"`
		Year         *int   `json:"year"`
		Overview     string `json:"overview"`
		PosterPath   string `json:"posterPath"`
		BackdropPath string `json:"backdropPath"`
	} `json:"items"`
}

type rustTMDBDetailResp struct {
	Detail struct {
		ID         int    `json:"id"`
		Title      string `json:"title"`
		Year       *int   `json:"year"`
		Overview   string `json:"overview"`
		IMDbID     string `json:"imdbId"`
		PosterPath string `json:"posterPath"`
	} `json:"detail"`
}

type rustTMDBWatchProvidersResp struct {
	RegionCode string `json:"regionCode"`
	Link       string `json:"link"`
	Flatrate   []struct {
		ProviderName string `json:"providerName"`
	} `json:"flatrate"`
	Free []struct {
		ProviderName string `json:"providerName"`
	} `json:"free"`
	Rent []struct {
		ProviderName string `json:"providerName"`
	} `json:"rent"`
	Buy []struct {
		ProviderName string `json:"providerName"`
	} `json:"buy"`
}

type rustDoubanSuggestResp struct {
	CaptchaDetected bool `json:"captchaDetected"`
	Items           []struct {
		DoubanID string   `json:"doubanId"`
		Title    string   `json:"title"`
		Year     *int     `json:"year"`
		Rating   *float64 `json:"rating"`
		Votes    *int     `json:"votes"`
	} `json:"items"`
}

type rustIMDbSuggestResp struct {
	Items []struct {
		ID       string `json:"id"`
		Title    string `json:"title"`
		Year     *int   `json:"year"`
		QID      string `json:"qid"`
		Stars    string `json:"stars"`
		ImageURL string `json:"imageUrl"`
	} `json:"items"`
}
