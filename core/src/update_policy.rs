use std::cmp::Ordering;

use serde::Deserialize;
use serde_json::{json, Value};

use crate::CoreError;

pub const RELEASES_URL_PREFIX: &str = "https://github.com/xiaolai/scena/releases/";

#[derive(Debug, Clone, PartialEq, Eq)]
struct Semver {
    core: [u64; 3],
    prerelease: Vec<String>,
}

fn parse_semver(raw: &str) -> Result<Semver, CoreError> {
    let trimmed = raw.trim();
    let without_v = trimmed
        .strip_prefix('v')
        .or_else(|| trimmed.strip_prefix('V'))
        .unwrap_or(trimmed);
    let without_build = without_v.split('+').next().unwrap_or(without_v);
    let (core_str, pre_opt) = match without_build.split_once('-') {
        Some((c, p)) => (c, Some(p)),
        None => (without_build, None),
    };
    if core_str.is_empty() {
        return Err(CoreError::new(
            "invalidSemver",
            format!("Invalid semver version: '{raw}'"),
        ));
    }
    let parts: Vec<&str> = core_str.split('.').collect();
    if parts.is_empty() || parts.len() > 3 {
        return Err(CoreError::new(
            "invalidSemver",
            format!("Invalid semver version: '{raw}'"),
        ));
    }
    let mut core = [0u64; 3];
    for (idx, part) in parts.iter().enumerate() {
        if part.is_empty() || !part.bytes().all(|b| b.is_ascii_digit()) {
            return Err(CoreError::new(
                "invalidSemver",
                format!("Invalid semver version: '{raw}'"),
            ));
        }
        core[idx] = part.parse::<u64>().map_err(|_| {
            CoreError::new("invalidSemver", format!("Invalid semver version: '{raw}'"))
        })?;
    }
    let prerelease = match pre_opt {
        None => Vec::new(),
        Some(pre) => {
            if pre.is_empty() {
                return Err(CoreError::new(
                    "invalidSemver",
                    format!("Invalid semver pre-release: '{raw}'"),
                ));
            }
            let ids: Vec<String> = pre.split('.').map(str::to_string).collect();
            if ids.iter().any(|id| {
                id.is_empty() || !id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
            }) {
                return Err(CoreError::new(
                    "invalidSemver",
                    format!("Invalid semver pre-release: '{raw}'"),
                ));
            }
            ids
        }
    };
    Ok(Semver { core, prerelease })
}

fn compare_prerelease(a: &[String], b: &[String]) -> Ordering {
    match (a.is_empty(), b.is_empty()) {
        (true, true) => return Ordering::Equal,
        (true, false) => return Ordering::Greater,
        (false, true) => return Ordering::Less,
        (false, false) => {}
    }
    for (pa, pb) in a.iter().zip(b.iter()) {
        if pa == pb {
            continue;
        }
        let a_num = pa
            .bytes()
            .all(|c| c.is_ascii_digit())
            .then(|| pa.parse::<u64>().ok())
            .flatten();
        let b_num = pb
            .bytes()
            .all(|c| c.is_ascii_digit())
            .then(|| pb.parse::<u64>().ok())
            .flatten();
        match (a_num, b_num) {
            (Some(na), Some(nb)) => return na.cmp(&nb),
            (Some(_), None) => return Ordering::Less,
            (None, Some(_)) => return Ordering::Greater,
            (None, None) => return pa.cmp(pb),
        }
    }
    a.len().cmp(&b.len())
}

pub fn compare_semver(lhs: &str, rhs: &str) -> Result<i32, CoreError> {
    let a = parse_semver(lhs)?;
    let b = parse_semver(rhs)?;
    let ord = a
        .core
        .cmp(&b.core)
        .then_with(|| compare_prerelease(&a.prerelease, &b.prerelease));
    Ok(match ord {
        Ordering::Less => -1,
        Ordering::Equal => 0,
        Ordering::Greater => 1,
    })
}

fn has_traversal_or_control(raw: &str, parsed: &url::Url) -> bool {
    if raw.chars().any(char::is_control) || raw.contains('\\') {
        return true;
    }
    let decoded = crate::webchannel_watch::percent_decode_utf8(parsed.path());
    for candidate in [raw, parsed.path(), decoded.as_str()] {
        if candidate.contains('\\') {
            return true;
        }
        let path_part = candidate
            .split_once("://")
            .map(|(_, rest)| rest.find('/').map(|i| &rest[i..]).unwrap_or(""))
            .unwrap_or(candidate);
        let clean = path_part.split(['?', '#']).next().unwrap_or(path_part);
        if clean
            .split('/')
            .any(|seg| seg == ".." || crate::webchannel_watch::percent_decode_utf8(seg) == "..")
        {
            return true;
        }
    }
    false
}

pub fn validate_release_url(raw: &str) -> Result<String, &'static str> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("emptyUrl");
    }
    if !trimmed.starts_with(RELEASES_URL_PREFIX) {
        return Err("disallowedPrefix");
    }
    let parsed = url::Url::parse(trimmed).map_err(|_| "invalidUrl")?;
    if parsed.scheme() != "https" {
        return Err("insecureScheme");
    }
    if !parsed.username().is_empty() || parsed.password().is_some() {
        return Err("userinfoForbidden");
    }
    if parsed.host_str() != Some("github.com") {
        return Err("disallowedHost");
    }
    if !matches!(parsed.port(), None | Some(443)) {
        return Err("disallowedPort");
    }
    if parsed.query().is_some() || parsed.fragment().is_some() {
        return Err("queryOrFragmentForbidden");
    }
    if !parsed.path().starts_with("/xiaolai/scena/releases/") {
        return Err("disallowedPath");
    }
    if has_traversal_or_control(trimmed, &parsed) {
        return Err("pathTraversal");
    }
    Ok(parsed.to_string())
}

pub fn dispatch_raw(op: &str, raw_payload: &str) -> Result<Value, CoreError> {
    match op {
        "update.compare_semver" => {
            #[derive(Deserialize)]
            struct Req {
                lhs: String,
                rhs: String,
            }
            let req: Req = serde_json::from_str(raw_payload).map_err(|e| {
                CoreError::new("invalidPayload", format!("update.compare_semver: {e}"))
            })?;
            let order = compare_semver(&req.lhs, &req.rhs)?;
            Ok(json!({ "order": order }))
        }
        "update.validate_release_url" => {
            #[derive(Deserialize)]
            struct Req {
                url: String,
            }
            let req: Req = serde_json::from_str(raw_payload).map_err(|e| {
                CoreError::new(
                    "invalidPayload",
                    format!("update.validate_release_url: {e}"),
                )
            })?;
            match validate_release_url(&req.url) {
                Ok(normalized) => Ok(json!({ "valid": true, "normalizedUrl": normalized })),
                Err(reason) => Ok(json!({ "valid": false, "reason": reason })),
            }
        }
        other => Err(CoreError::new(
            "unknownOp",
            format!("Unsupported update op: {other}"),
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compares_semver_with_prefix_prerelease_and_build_metadata() {
        assert_eq!(compare_semver("v0.2.1", "0.2.1+build.42").unwrap(), 0);
        assert_eq!(
            compare_semver("0.2.0-alpha.1", "0.2.0-alpha.2").unwrap(),
            -1
        );
        assert_eq!(
            compare_semver("0.2.0-alpha.1", "0.2.0-alpha.beta").unwrap(),
            -1
        );
        assert_eq!(compare_semver("0.2.0-beta", "0.2.0").unwrap(), -1);
        assert_eq!(compare_semver("V1.2", "1.1.9").unwrap(), 1);
        assert_eq!(compare_semver("0.2.0-rc.1", "0.2.0-rc.1.1").unwrap(), -1);
        assert_eq!(
            compare_semver("bad", "1.0.0").unwrap_err().code,
            "invalidSemver"
        );
        assert_eq!(
            compare_semver("1.0.0-", "1.0.0").unwrap_err().code,
            "invalidSemver"
        );
        assert_eq!(
            compare_semver("1.0.0-a..b", "1.0.0").unwrap_err().code,
            "invalidSemver"
        );
    }

    #[test]
    fn validates_strict_github_release_urls() {
        assert!(
            validate_release_url("https://github.com/xiaolai/scena/releases/tag/v0.2.1").is_ok()
        );
        assert!(validate_release_url("https://github.com/xiaolai/scena/releases/latest").is_ok());
        assert!(validate_release_url(
            "https://github.com/xiaolai/scena/releases/download/v0.2.1/Scena.dmg"
        )
        .is_ok());

        for bad in [
            "",
            "http://github.com/xiaolai/scena/releases/tag/v0.2.1",
            "https://evil.example.com/xiaolai/scena/releases/tag/v0.2.1",
            "https://user:pass@github.com/xiaolai/scena/releases/tag/v0.2.1",
            "https://github.com:8443/xiaolai/scena/releases/tag/v0.2.1",
            "https://github.com/xiaolai/scena/releases/../evil",
            "https://github.com/xiaolai/scena/releases/%2e%2e/evil",
            "https://github.com/xiaolai/scena/releases/tag/v0.2.1?redirect=https://evil.com",
            "https://github.com/xiaolai/scena/releases/tag/v0.2.1#frag",
            "https://github.com/xiaolai/scena/releases/download/v0.2.1\\evil",
        ] {
            assert!(
                validate_release_url(bad).is_err(),
                "expected rejection: {bad}"
            );
        }
    }
}
