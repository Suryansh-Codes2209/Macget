//! What a stopped torrent has on disk, so that a resume needn't read it all.
//!
//! Written once, when the torrent stops and its data is flushed. It counts only
//! while every file still has the size and modification time noted here: after a
//! crash, or when something else touched a file, all of it is checked again.

use std::{fs, os::fd::AsRawFd, os::unix::fs::MetadataExt, path::Path, path::PathBuf};

use serde_json::{json, Value};

/// Size and modification time; `null` for a file that isn't there.
fn stamp(files: &[PathBuf]) -> Value {
    let one = |f: &PathBuf| match fs::metadata(f) {
        Ok(m) => json!([m.len(), m.mtime(), m.mtime_nsec()]),
        Err(_) => Value::Null,
    };
    files.iter().map(one).collect()
}

fn path(folder: &Path, info_hash: &str) -> PathBuf {
    folder.join(format!("{info_hash}.pieces.json"))
}

pub fn save(folder: &Path, info_hash: &str, files: &[PathBuf], have: &[u8]) {
    for f in files {
        if let Ok(f) = fs::File::open(f) {
            // Not `sync_all`: its F_FULLFSYNC takes long, per file.
            // SAFETY: the descriptor is open for as long as `f` lives.
            unsafe { libc::fsync(f.as_raw_fd()) };
        }
    }
    let hex: String = have.iter().map(|b| format!("{b:02x}")).collect();
    let text = json!({"files": stamp(files), "have": hex}).to_string();
    let (to, tmp) = (path(folder, info_hash), path(folder, info_hash).with_extension("tmp"));
    // Losing this only costs a full check.
    let _ = fs::create_dir_all(folder)
        .and_then(|_| fs::write(&tmp, text))
        .and_then(|_| fs::rename(&tmp, &to));
}

pub fn load(folder: &Path, info_hash: &str, files: &[PathBuf]) -> Option<Vec<u8>> {
    let v: Value = serde_json::from_slice(&fs::read(path(folder, info_hash)).ok()?).ok()?;
    if v["files"] != stamp(files) {
        return None;
    }
    let hex = v["have"].as_str()?;
    (0..hex.len())
        .step_by(2)
        .map(|i| u8::from_str_radix(hex.get(i..i + 2)?, 16).ok())
        .collect()
}

pub fn forget(folder: &Path, info_hash: &str) {
    let _ = fs::remove_file(path(folder, info_hash));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn counts_only_while_the_files_are_untouched() {
        let d = tempfile::tempdir().unwrap();
        let state = d.path().join("state");
        let files = [d.path().join("a"), d.path().join("never made")];
        fs::write(&files[0], "abc").unwrap();
        assert_eq!(load(&state, "h", &files), None);
        save(&state, "h", &files, &[0x0f, 0xa0]);
        assert_eq!(load(&state, "h", &files), Some(vec![0x0f, 0xa0]));
        assert_eq!(load(&state, "other", &files), None);
        assert_eq!(load(&state, "h", &files[..1]), None);
        std::thread::sleep(std::time::Duration::from_millis(5));
        fs::write(&files[0], "abd").unwrap();
        assert_eq!(load(&state, "h", &files), None, "same size, other contents");
        save(&state, "h", &files, &[1]);
        forget(&state, "h");
        assert_eq!(load(&state, "h", &files), None);
    }
}
