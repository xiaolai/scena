use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};

use crate::{current_utc_iso8601, unique_id_hex, CoreError};

fn rename_with_retry(src: &Path, dst: &Path) -> io::Result<()> {
    #[cfg(windows)]
    {
        const BACKOFF_MS: &[u64] = &[10, 20, 40, 80, 120, 160, 200];
        let mut last_err = None;
        for attempt in 0..=BACKOFF_MS.len() {
            match fs::rename(src, dst) {
                Ok(()) => return Ok(()),
                Err(err)
                    if matches!(err.raw_os_error(), Some(5 | 32 | 33))
                        && attempt < BACKOFF_MS.len() =>
                {
                    last_err = Some(err);
                    std::thread::sleep(std::time::Duration::from_millis(BACKOFF_MS[attempt]));
                }
                Err(err) => return Err(err),
            }
        }
        Err(last_err.unwrap_or_else(|| io::Error::other("rename failed")))
    }
    #[cfg(not(windows))]
    {
        fs::rename(src, dst)
    }
}

#[cfg(unix)]
fn sync_parent_dir(parent: &Path) -> io::Result<()> {
    let dir = File::open(parent)?;
    match dir.sync_all() {
        Ok(()) => Ok(()),
        Err(err)
            if matches!(
                err.kind(),
                io::ErrorKind::InvalidInput | io::ErrorKind::Unsupported
            ) =>
        {
            Ok(())
        }
        Err(err) => Err(err),
    }
}

fn create_temp_file_0600(parent: &Path, name_hint: &str) -> io::Result<(PathBuf, File)> {
    let tmp_name = format!(".{name_hint}.{}.tmp", unique_id_hex());
    let tmp_path = parent.join(tmp_name);
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    let file = opts.open(&tmp_path)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        file.set_permissions(fs::Permissions::from_mode(0o600))?;
    }
    Ok((tmp_path, file))
}

pub(crate) fn write_bytes_atomic(target: &Path, bytes: &[u8]) -> Result<(), CoreError> {
    let parent = target
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    fs::create_dir_all(parent)
        .map_err(|e| CoreError::new("ioError", format!("Failed creating parent dir: {e}")))?;

    let hint = target
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or("scena-store");
    let (tmp_path, mut file) = create_temp_file_0600(parent, hint)
        .map_err(|e| CoreError::new("ioError", format!("Atomic save failed: {e}")))?;
    let result: io::Result<()> = (|| {
        file.write_all(bytes)?;
        file.sync_all()?;
        drop(file);
        rename_with_retry(&tmp_path, target)?;
        Ok(())
    })();
    if let Err(err) = result {
        let _ = fs::remove_file(&tmp_path);
        return Err(CoreError::new(
            "ioError",
            format!("Atomic save failed: {err}"),
        ));
    }
    #[cfg(unix)]
    sync_parent_dir(parent)
        .map_err(|e| CoreError::new("ioError", format!("Parent directory sync failed: {e}")))?;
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
    let mut reader = File::open(target).ok()?;
    let hint = candidate
        .file_name()
        .and_then(|n| n.to_str())
        .unwrap_or(fallback_stem);
    let (tmp_path, mut writer) = create_temp_file_0600(parent, hint).ok()?;
    let res: io::Result<()> = (|| {
        io::copy(&mut reader, &mut writer)?;
        writer.sync_all()?;
        drop(writer);
        rename_with_retry(&tmp_path, &candidate)?;
        Ok(())
    })();
    if res.is_err() {
        let _ = fs::remove_file(&tmp_path);
        return None;
    }
    #[cfg(unix)]
    let _ = sync_parent_dir(parent);
    Some(candidate)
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn write_and_preserve_corrupt_file_are_atomic_and_private() {
        let dir = std::env::temp_dir().join(format!("scena-fs-atomic-{}", unique_id_hex()));
        fs::create_dir_all(&dir).unwrap();
        let target = dir.join("state.json");
        write_bytes_atomic(&target, b"{broken").unwrap();
        assert_eq!(fs::read(&target).unwrap(), b"{broken");
        let backup = preserve_corrupt_file(&target, "state").expect("backup created");
        assert_eq!(fs::read(&backup).unwrap(), b"{broken");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let t_mode = fs::metadata(&target).unwrap().permissions().mode() & 0o777;
            let b_mode = fs::metadata(&backup).unwrap().permissions().mode() & 0o777;
            assert_eq!(t_mode, 0o600);
            assert_eq!(b_mode, 0o600);
        }
        let _ = fs::remove_dir_all(&dir);
    }
}
