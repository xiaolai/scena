use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};

use crate::{current_utc_iso8601, unique_id_hex, CoreError};

pub(crate) fn write_bytes_atomic(target: &Path, bytes: &[u8]) -> Result<(), CoreError> {
    let parent = target
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent)
        .map_err(|e| CoreError::new("ioError", format!("Failed creating parent dir: {e}")))?;

    let tmp_name = format!(
        ".{}.{}.tmp",
        target
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("scena-store"),
        unique_id_hex()
    );
    let tmp_path = parent.join(tmp_name);
    let result: std::io::Result<()> = (|| {
        let mut opts = OpenOptions::new();
        opts.write(true).create_new(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut file = opts.open(&tmp_path)?;
        file.write_all(bytes)?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            file.set_permissions(fs::Permissions::from_mode(0o600))?;
        }
        file.sync_all()?;
        drop(file);
        fs::rename(&tmp_path, target)?;
        Ok(())
    })();
    if let Err(err) = result {
        let _ = fs::remove_file(&tmp_path);
        return Err(CoreError::new(
            "ioError",
            format!("Atomic save failed: {err}"),
        ));
    }
    Ok(())
}

pub(crate) fn preserve_corrupt_file(target: &Path, fallback_stem: &str) -> Option<PathBuf> {
    if !target.exists() {
        return None;
    }
    let stamp = current_utc_iso8601().replace(':', "-");
    let parent = target
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let stem = target
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or(fallback_stem);
    let ext = target
        .extension()
        .and_then(|s| s.to_str())
        .unwrap_or("json");
    let mut candidate = parent.join(format!("{stem}.corrupt.{stamp}.{ext}"));
    let mut suffix = 2u32;
    while candidate.exists() {
        candidate = parent.join(format!("{stem}.corrupt.{stamp}-{suffix}.{ext}"));
        suffix += 1;
    }
    fs::copy(target, &candidate).ok().map(|_| candidate)
}

pub(crate) fn path_is_inside(candidate: &Path, root: &Path) -> bool {
    let Ok(canon_root) = fs::canonicalize(root) else {
        return false;
    };
    let Ok(canon_cand) = fs::canonicalize(candidate) else {
        return false;
    };
    canon_cand == canon_root || canon_cand.starts_with(&canon_root)
}

pub(crate) fn file_modified_epoch(meta: &fs::Metadata) -> i64 {
    meta.modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}
