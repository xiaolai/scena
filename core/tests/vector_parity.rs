use std::fs;
use std::path::PathBuf;

use base64::Engine;
use scena_core::ffi::{
    spina_buf_free, spina_kernel_abi_version, spina_kernel_close, spina_kernel_dispatch,
    spina_kernel_open, spina_kernel_poll_effects, spina_kernel_snapshot, SpinaBuf,
    SpinaKernelHandle,
};
use scena_core::subtitle;
use serde_json::{json, Value};

fn buf_to_json(buf: SpinaBuf) -> Value {
    assert!(!buf.ptr.is_null(), "expected non-null response buffer");
    let val: Value = unsafe {
        let slice = std::slice::from_raw_parts(buf.ptr, buf.len);
        let parsed = serde_json::from_slice(slice).expect("valid JSON envelope");
        spina_buf_free(buf);
        parsed
    };
    val
}

struct Kernel {
    handle: *mut SpinaKernelHandle,
}

impl Kernel {
    fn open() -> (Self, Value) {
        assert_eq!(spina_kernel_abi_version(), 1);
        let cfg = b"{}";
        let mut handle: *mut SpinaKernelHandle = std::ptr::null_mut();
        let mut out = SpinaBuf {
            ptr: std::ptr::null_mut(),
            len: 0,
            cap: 0,
        };
        let code = unsafe { spina_kernel_open(cfg.as_ptr(), cfg.len(), &mut handle, &mut out) };
        assert_eq!(code, 0, "spina_kernel_open failed");
        assert!(!handle.is_null());
        (Self { handle }, buf_to_json(out))
    }

    fn dispatch(&self, op: &str, payload: Value) -> (i32, Value) {
        let cmd = serde_json::to_vec(&json!({ "op": op, "payload": payload })).unwrap();
        let mut out = SpinaBuf {
            ptr: std::ptr::null_mut(),
            len: 0,
            cap: 0,
        };
        let code = unsafe { spina_kernel_dispatch(self.handle, cmd.as_ptr(), cmd.len(), &mut out) };
        (code, buf_to_json(out))
    }

    fn snapshot(&self) -> (i32, Value) {
        let mut out = SpinaBuf {
            ptr: std::ptr::null_mut(),
            len: 0,
            cap: 0,
        };
        let code = unsafe { spina_kernel_snapshot(self.handle, &mut out) };
        (code, buf_to_json(out))
    }

    fn poll_effects(&self, max_items: u32) -> (i32, Value) {
        let mut out = SpinaBuf {
            ptr: std::ptr::null_mut(),
            len: 0,
            cap: 0,
        };
        let code = unsafe { spina_kernel_poll_effects(self.handle, max_items, &mut out) };
        (code, buf_to_json(out))
    }
}

impl Drop for Kernel {
    fn drop(&mut self) {
        unsafe { spina_kernel_close(self.handle) };
    }
}

fn load_vector(name: &str) -> Value {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests")
        .join("vectors")
        .join(name);
    let raw = fs::read_to_string(&path).expect("read golden vector file");
    serde_json::from_str(&raw).expect("parse golden vector json")
}

#[test]
fn cabi_lifecycle_and_null_guards() {
    let (k, opened) = Kernel::open();
    assert_eq!(opened["ok"], true);
    assert_eq!(opened["data"]["abiVersion"], 1);
    assert_eq!(opened["data"]["appName"], "scena");
    assert_eq!(opened["data"]["defaults"]["volume"], 0.85);

    let (code, snap) = k.snapshot();
    assert_eq!(code, 0);
    assert_eq!(snap["data"]["dispatchedCount"], 0);

    let (code, eff) = k.poll_effects(8);
    assert_eq!(code, 0);
    assert_eq!(eff["data"]["effects"], json!([]));

    let mut out = SpinaBuf {
        ptr: std::ptr::null_mut(),
        len: 0,
        cap: 0,
    };
    let null_code =
        unsafe { spina_kernel_dispatch(std::ptr::null_mut(), b"{}".as_ptr(), 2, &mut out) };
    assert_ne!(null_code, 0);
    let err_env = buf_to_json(out);
    assert_eq!(err_env["ok"], false);
    assert_eq!(err_env["code"], "invalidArg");

    let (bad_code, bad_env) = k.dispatch("nonexistent.op", json!({}));
    assert_ne!(bad_code, 0);
    assert_eq!(bad_env["ok"], false);
    assert_eq!(bad_env["code"], "unknownOp");

    let (_, snap_after) = k.snapshot();
    assert_eq!(snap_after["data"]["dispatchedCount"], 1);
    assert_eq!(snap_after["data"]["lastOp"], "nonexistent.op");
}

#[test]
fn subtitles_golden_vectors_and_limits() {
    let vec_data = load_vector("subtitles.json");
    let (k, _) = Kernel::open();

    for case in vec_data["cases"].as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let mut payload = json!({ "format": case["format"] });
        if let Some(t) = case.get("text") {
            payload["text"] = t.clone();
        }
        if let Some(b) = case.get("dataBase64") {
            payload["dataBase64"] = b.clone();
        }
        let (code, res) = k.dispatch("subtitle.parse", payload);
        assert_eq!(code, 0, "subtitle case {name} failed: {res}");
        assert_eq!(
            res["data"]["cues"], case["expectedCues"],
            "mismatch on {name}"
        );
    }

    for ts in vec_data["invalidTimestamps"].as_array().unwrap() {
        let raw = ts.as_str().unwrap();
        assert!(
            subtitle::parse_timestamp(raw).is_none(),
            "expected timestamp '{raw}' to be rejected"
        );
    }

    for case in vec_data["binaryErrorCases"].as_array().unwrap() {
        let name = case["name"].as_str().unwrap();
        let (code, res) = k.dispatch(
            "subtitle.parse",
            json!({ "format": case["format"], "dataBase64": case["dataBase64"] }),
        );
        assert_ne!(code, 0, "expected failure on {name}");
        assert_eq!(
            res["code"], case["expectedCode"],
            "wrong error code on {name}"
        );
    }

    // 16 MB + 1 byte cap check (direct library call to avoid huge JSON encoding overhead).
    let oversized = vec![b'a'; subtitle::MAX_SUBTITLE_BYTES + 1];
    let err = subtitle::parse_bytes(&oversized, subtitle::SubtitleFormat::Srt).unwrap_err();
    assert_eq!(err.code, "fileTooLarge");
}

#[test]
fn filenames_and_nfo_golden_vectors_and_xxe() {
    let vec_data = load_vector("filenames_and_nfo.json");
    let (k, _) = Kernel::open();
    let current_year = vec_data["currentYear"].as_i64().unwrap();

    for case in vec_data["filenames"].as_array().unwrap() {
        let path = case["path"].as_str().unwrap();
        let (code, res) = k.dispatch(
            "media.parse_filename",
            json!({ "path": path, "currentYear": current_year }),
        );
        assert_eq!(code, 0, "filename parse failed for {path}: {res}");
        assert_eq!(res["data"], case["expected"], "mismatch on {path}");
    }

    let nfo = &vec_data["nfoValid"];
    let (code, res) = k.dispatch("media.parse_nfo", json!({ "xml": nfo["movieXML"] }));
    assert_eq!(code, 0, "nfo parse failed: {res}");
    let exp = &nfo["expected"];
    let data = &res["data"];
    assert_eq!(data["rootKind"], exp["rootKind"]);
    assert_eq!(data["title"], exp["title"]);
    assert_eq!(data["originalTitle"], exp["originalTitle"]);
    assert_eq!(data["year"], exp["year"]);
    assert_eq!(data["runtimeMinutes"], exp["runtimeMinutes"]);
    assert_eq!(data["plot"], exp["plot"]);
    assert_eq!(data["imdbID"], exp["imdbID"]);
    assert_eq!(data["tmdbID"], exp["tmdbID"]);
    assert_eq!(data["doubanID"], exp["doubanID"]);
    assert_eq!(data["genres"], exp["genres"]);
    assert_eq!(
        data["ratings"].as_array().unwrap().len(),
        exp["ratingsCount"].as_u64().unwrap() as usize
    );
    assert_eq!(data["thumbURLs"], exp["thumbURLs"]);
    assert_eq!(data["fanartURLs"], exp["fanartURLs"]);

    // 30-cast cap check
    let actors: String = (1..=35)
        .map(|i| format!("<actor><name>Actor {i}</name><role>Role {i}</role></actor>"))
        .collect();
    let cast_xml = format!("<movie><title>Cap</title>{actors}</movie>");
    let (code, res) = k.dispatch("media.parse_nfo", json!({ "xml": cast_xml }));
    assert_eq!(code, 0);
    assert_eq!(res["data"]["cast"].as_array().unwrap().len(), 30);

    // XXE rejection across UTF-8, UTF-16 LE BOM, UTF-16 BE BOM
    let xxe = vec_data["nfoXXE"].as_str().unwrap();
    let (code, res) = k.dispatch("media.parse_nfo", json!({ "xml": xxe }));
    assert_ne!(code, 0);
    assert_eq!(res["code"], "forbiddenXMLDirective");

    let mut utf16le = vec![0xFF, 0xFE];
    for u in xxe.encode_utf16() {
        utf16le.extend_from_slice(&u.to_le_bytes());
    }
    let b64_le = base64::engine::general_purpose::STANDARD.encode(&utf16le);
    let (code, res) = k.dispatch("media.parse_nfo", json!({ "dataBase64": b64_le }));
    assert_ne!(code, 0);
    assert_eq!(res["code"], "forbiddenXMLDirective");

    let mut utf16be = vec![0xFE, 0xFF];
    for u in xxe.encode_utf16() {
        utf16be.extend_from_slice(&u.to_be_bytes());
    }
    let b64_be = base64::engine::general_purpose::STANDARD.encode(&utf16be);
    let (code, res) = k.dispatch("media.parse_nfo", json!({ "dataBase64": b64_be }));
    assert_ne!(code, 0);
    assert_eq!(res["code"], "forbiddenXMLDirective");

    // Truncated NFO XML rejected
    let (code, res) = k.dispatch(
        "media.parse_nfo",
        json!({ "xml": "<movie><title>Unclosed" }),
    );
    assert_ne!(code, 0);
    assert_eq!(res["code"], "malformedXML");

    // Consecutive document roots rejected
    let (code, res) = k.dispatch(
        "media.parse_nfo",
        json!({ "xml": "<episodedetails><title>A</title></episodedetails><episodedetails><title>B</title></episodedetails>" }),
    );
    assert_ne!(code, 0);
    assert_eq!(res["code"], "malformedXML");

    // Valid UTF-16LE CJK NFO XML parsed cleanly
    let valid_utf16_xml =
        "<?xml version=\"1.0\" encoding=\"UTF-16\"?><movie><title>盗梦空间</title></movie>";
    let mut valid_le = vec![0xFF, 0xFE];
    for u in valid_utf16_xml.encode_utf16() {
        valid_le.extend_from_slice(&u.to_le_bytes());
    }
    let valid_le_b64 = base64::engine::general_purpose::STANDARD.encode(&valid_le);
    let (code, res) = k.dispatch("media.parse_nfo", json!({ "dataBase64": valid_le_b64 }));
    assert_eq!(code, 0, "valid UTF-16LE NFO failed: {res}");
    assert_eq!(res["data"]["title"], "盗梦空间");

    // 2 MB + 1 byte cap check
    let oversized = vec![b' '; scena_core::media::MAX_NFO_BYTES + 1];
    assert_eq!(
        scena_core::media::parse_nfo(&oversized).unwrap_err().code,
        "payloadTooLarge"
    );
}

#[test]
fn podcasts_golden_vectors_and_security() {
    let vec_data = load_vector("podcasts.json");
    let (k, _) = Kernel::open();

    let rss = &vec_data["rssFeed"];
    let (code, res) = k.dispatch(
        "podcast.parse_feed",
        json!({ "xml": rss["xml"], "feedURL": rss["feedURL"] }),
    );
    assert_eq!(code, 0, "rss parse failed: {res}");
    assert_eq!(res["data"]["id"], rss["expectedShowID"]);
    assert_eq!(res["data"]["title"], rss["expectedTitle"]);
    assert_eq!(res["data"]["author"], rss["expectedAuthor"]);
    let eps = res["data"]["episodes"].as_array().unwrap();
    assert_eq!(
        eps.len(),
        rss["expectedEpisodeCount"].as_u64().unwrap() as usize
    );
    let first = &eps[0];
    let exp_first = &rss["expectedFirstEpisode"];
    assert_eq!(first["guid"], exp_first["guid"]);
    assert_eq!(first["title"], exp_first["title"]);
    assert_eq!(first["duration"], exp_first["duration"]);
    assert_eq!(first["audioURL"], exp_first["audioURL"]);
    assert_eq!(first["artworkURL"], exp_first["artworkURL"]);
    assert_eq!(first["pubDateISO"], exp_first["pubDateISO"]);

    let tz = &vec_data["namedTimezoneAndShowNotes"];
    let (code, res) = k.dispatch(
        "podcast.parse_feed",
        json!({ "xml": tz["xml"], "feedURL": tz["feedURL"] }),
    );
    assert_eq!(code, 0, "tz/showNotes parse failed: {res}");
    assert_eq!(
        res["data"]["episodes"][0]["pubDateISO"],
        tz["expectedPubDateISO"]
    );
    assert_eq!(
        res["data"]["episodes"][0]["showNotes"],
        tz["expectedShowNotes"]
    );

    // Truncated RSS and OPML XML rejected
    let (code, res) = k.dispatch(
        "podcast.parse_feed",
        json!({ "xml": "<rss><channel><item><title>Cut off", "feedURL": "https://feeds.example.com/t.xml" }),
    );
    assert_ne!(code, 0);
    assert_eq!(res["code"], "malformedXML");
    let (code, res) = k.dispatch(
        "podcast.parse_opml",
        json!({ "xml": "<opml version=\"2.0\"><body><outline text=\"A\" xmlUrl=\"https://feeds.example.com/a.xml\">" }),
    );
    assert_ne!(code, 0);
    assert_eq!(res["code"], "malformedXML");

    // Unescaped '&' in RSS/OPML attributes fails honestly with malformedXML
    let (code, res) = k.dispatch(
        "podcast.parse_feed",
        json!({
            "xml": "<rss><channel><title>Bad</title><item><title>Ep</title><enclosure url=\"https://cdn.example.com/a.mp3?x=1&y=2\"/></item></channel></rss>",
            "feedURL": "https://feeds.example.com/bad.xml"
        }),
    );
    assert_ne!(code, 0);
    assert_eq!(res["code"], "malformedXML");
    let (code, res) = k.dispatch(
        "podcast.parse_opml",
        json!({ "xml": "<opml version=\"2.0\"><body><outline text=\"Bad\" xmlUrl=\"https://feeds.example.com/a.xml?x=1&y=2\"/></body></opml>" }),
    );
    assert_ne!(code, 0);
    assert_eq!(res["code"], "malformedXML");

    // Valid UTF-16LE CJK RSS and OPML XML parsed cleanly
    let rss_u16 = "<?xml version=\"1.0\" encoding=\"UTF-16\"?><rss version=\"2.0\"><channel><title>中文播客</title></channel></rss>";
    let mut rss_le = vec![0xFF, 0xFE];
    for u in rss_u16.encode_utf16() {
        rss_le.extend_from_slice(&u.to_le_bytes());
    }
    let (code, res) = k.dispatch(
        "podcast.parse_feed",
        json!({
            "dataBase64": base64::engine::general_purpose::STANDARD.encode(&rss_le),
            "feedURL": "https://feeds.example.com/zh.xml"
        }),
    );
    assert_eq!(code, 0, "valid UTF-16LE RSS failed: {res}");
    assert_eq!(res["data"]["title"], "中文播客");

    let opml_u16 = "<?xml version=\"1.0\" encoding=\"UTF-16\"?><opml version=\"2.0\"><body><outline title=\"科技频道\" xmlUrl=\"https://feeds.example.com/tech.xml\"/></body></opml>";
    let mut opml_le = vec![0xFF, 0xFE];
    for u in opml_u16.encode_utf16() {
        opml_le.extend_from_slice(&u.to_le_bytes());
    }
    let (code, res) = k.dispatch(
        "podcast.parse_opml",
        json!({ "dataBase64": base64::engine::general_purpose::STANDARD.encode(&opml_le) }),
    );
    assert_eq!(code, 0, "valid UTF-16LE OPML failed: {res}");
    assert_eq!(res["data"]["subscriptions"][0]["title"], "科技频道");

    let atom = &vec_data["atomFeed"];
    let (code, res) = k.dispatch(
        "podcast.parse_feed",
        json!({ "xml": atom["xml"], "feedURL": atom["feedURL"] }),
    );
    assert_eq!(code, 0, "atom parse failed: {res}");
    assert_eq!(res["data"]["id"], atom["expectedShowID"]);
    assert_eq!(res["data"]["title"], atom["expectedTitle"]);
    assert_eq!(res["data"]["author"], atom["expectedAuthor"]);
    assert_eq!(
        res["data"]["episodes"][0]["audioURL"],
        atom["expectedFirstAudioURL"]
    );

    let opml = &vec_data["opml"];
    let (code, res) = k.dispatch("podcast.parse_opml", json!({ "xml": opml["xml"] }));
    assert_eq!(code, 0, "opml parse failed: {res}");
    assert_eq!(res["data"]["subscriptions"], opml["expected"]);

    let xxe = vec_data["xxePayload"].as_str().unwrap();
    let (code, res) = k.dispatch(
        "podcast.parse_feed",
        json!({ "xml": xxe, "feedURL": "https://feeds.example.com/x.xml" }),
    );
    assert_ne!(code, 0);
    assert_eq!(res["code"], "forbiddenXMLDirective");

    let (code, res) = k.dispatch("podcast.parse_opml", json!({ "xml": xxe }));
    assert_ne!(code, 0);
    assert_eq!(res["code"], "forbiddenXMLDirective");

    // Insecure http:// feed URL rejected
    let (code, res) = k.dispatch(
        "podcast.parse_feed",
        json!({ "xml": "<rss><channel/></rss>", "feedURL": "http://insecure.example.com/f.xml" }),
    );
    assert_ne!(code, 0);
    assert_eq!(res["code"], "insecureScheme");

    for case in vec_data["htmlEntities"].as_array().unwrap() {
        assert_eq!(
            scena_core::podcast::strip_html(case["input"].as_str().unwrap()),
            case["expected"].as_str().unwrap()
        );
    }

    // 5 MB + 1 byte cap check
    let oversized = vec![b' '; scena_core::podcast::MAX_FEED_BYTES + 1];
    assert_eq!(
        scena_core::podcast::parse_feed(&oversized, "https://example.com/feed.xml", false)
            .unwrap_err()
            .code,
        "payloadTooLarge"
    );
}

#[test]
fn webchannels_golden_vectors_and_all_29_manifests() {
    let vec_data = load_vector("webchannels.json");
    let (k, _) = Kernel::open();

    for case in vec_data["deterministicUUIDs"].as_array().unwrap() {
        let (code, res) = k.dispatch(
            "webchannel.deterministic_uuid",
            json!({ "channelID": case["channelID"] }),
        );
        assert_eq!(code, 0);
        assert_eq!(res["data"]["uuid"], case["expectedUUID"]);
    }

    let lookup_desc = |name: &str| -> Value {
        match name {
            "netflix" => vec_data["netflixDescriptor"].clone(),
            "youtube" => vec_data["youtubeDescriptor"].clone(),
            "kindle" => vec_data["kindleDescriptor"].clone(),
            "customPort" => vec_data["customPortDescriptor"].clone(),
            "imdb" => vec_data["imdbDescriptor"].clone(),
            other => panic!("unknown fixture descriptor {other}"),
        }
    };

    for case in vec_data["navigationCases"].as_array().unwrap() {
        let (code, res) = k.dispatch(
            "webchannel.decide_navigation",
            json!({
                "url": case["url"],
                "descriptor": lookup_desc(case["descriptor"].as_str().unwrap()),
                "isMainFrame": case["isMainFrame"]
            }),
        );
        assert_eq!(code, 0, "nav case failed: {res}");
        assert_eq!(
            res["data"]["decision"], case["expected"],
            "url={}",
            case["url"]
        );
    }

    for case in vec_data["watchURLCases"].as_array().unwrap() {
        let (code, res) = k.dispatch(
            "webchannel.parse_watch_url",
            json!({
                "url": case["url"],
                "pageTitle": case["pageTitle"],
                "ogImageURL": case["ogImageURL"],
                "descriptor": lookup_desc(case["descriptor"].as_str().unwrap())
            }),
        );
        assert_eq!(code, 0, "watch url failed: {res}");
        let item = &res["data"]["item"];
        let exp = &case["expected"];
        assert_eq!(item["contentID"], exp["contentID"]);
        assert_eq!(item["canonicalURL"], exp["canonicalURL"]);
        assert_eq!(item["title"], exp["title"]);
        assert_eq!(item["artworkURL"], exp["artworkURL"]);
    }

    for case in vec_data["coverCases"].as_array().unwrap() {
        let (code, res) = k.dispatch(
            "webchannel.resolve_cover",
            json!({
                "descriptor": lookup_desc(case["descriptor"].as_str().unwrap()),
                "url": case["url"],
                "policy": case["policy"]
            }),
        );
        assert_eq!(code, 0, "cover case failed: {res}");
        let data = &res["data"];
        assert_eq!(
            data["isKnownDRMHost"], case["expectedIsKnownDRM"],
            "{}",
            case["name"]
        );
        assert_eq!(
            data["allowsWebViewSnapshot"], case["expectedAllowsSnapshot"],
            "{}",
            case["name"]
        );
        assert_eq!(
            data["refererURL"], case["expectedReferer"],
            "{}",
            case["name"]
        );
        assert_eq!(
            data["templateCoverURL"], case["expectedTemplateCover"],
            "{}",
            case["name"]
        );
    }

    for case in vec_data["invalidManifests"].as_array().unwrap() {
        let (code, res) = k.dispatch("webchannel.validate_manifest", case["manifest"].clone());
        assert_ne!(
            code, 0,
            "expected invalid manifest rejection for {}",
            case["name"]
        );
        assert_eq!(
            res["code"], case["expectedCode"],
            "wrong code for {}",
            case["name"]
        );
    }

    // Load and validate all 29 real plugins/streaming/channels/*/plugin.json manifests.
    let channels_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("..")
        .join("plugins")
        .join("streaming")
        .join("channels");
    let mut count = 0usize;
    let mut entries: Vec<_> = fs::read_dir(&channels_dir)
        .expect("read channels dir")
        .filter_map(Result::ok)
        .collect();
    entries.sort_by_key(|e| e.file_name());
    for entry in entries {
        let manifest_path = entry.path().join("plugin.json");
        if !manifest_path.is_file() {
            continue;
        }
        let raw = fs::read_to_string(&manifest_path).expect("read plugin.json");
        let parsed: Value = serde_json::from_str(&raw).expect("parse plugin.json");
        let (code, res) = k.dispatch("webchannel.validate_manifest", parsed.clone());
        assert_eq!(
            code,
            0,
            "manifest {} failed validation: {res}",
            manifest_path.display()
        );
        assert_eq!(res["data"]["descriptor"]["id"], parsed["id"]);
        count += 1;
    }
    assert_eq!(count, 29, "expected all 29 streaming channel manifests");
}
