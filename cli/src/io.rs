//! Bounded file I/O and path-contained atomic writes for `truss-cli`.

use std::fs::{self, File, OpenOptions};
use std::io::{Read, Write};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

use crate::error::CliError;

/// Maximum input Luau source size accepted by `truss-cli` (4 MiB).
pub const MAX_FILE_BYTES: u64 = 4 * 1024 * 1024;

const MAX_WALK_DEPTH: usize = 64;
const IGNORED_DIRS: &[&str] = &[".git", "target", "node_modules", "Packages", "DevPackages"];
static TEMP_COUNTER: AtomicU64 = AtomicU64::new(0);

/// Read a UTF-8 file up to [`MAX_FILE_BYTES`].
pub fn read_bounded_utf8(path: &Path) -> Result<String, CliError> {
    let file = File::open(path).map_err(|source| CliError::Io {
        path: path.to_path_buf(),
        source,
    })?;

    let mut bytes = Vec::new();
    file.take(MAX_FILE_BYTES + 1)
        .read_to_end(&mut bytes)
        .map_err(|source| CliError::Io {
            path: path.to_path_buf(),
            source,
        })?;

    if u64::try_from(bytes.len()).unwrap_or(u64::MAX) > MAX_FILE_BYTES {
        return Err(CliError::FileTooLarge {
            path: path.to_path_buf(),
            max_bytes: MAX_FILE_BYTES,
        });
    }

    String::from_utf8(bytes).map_err(|err| CliError::Io {
        path: path.to_path_buf(),
        source: std::io::Error::new(std::io::ErrorKind::InvalidData, err),
    })
}

/// Collect all `.luau` files under `input` in deterministic sorted, deduplicated order.
///
/// Symlinks escaping the canonicalized root directory are skipped.
pub fn collect_luau_files(input: &Path) -> Result<Vec<PathBuf>, CliError> {
    let canonical_root = fs::canonicalize(input).map_err(|source| CliError::Io {
        path: input.to_path_buf(),
        source,
    })?;

    if canonical_root.is_file() {
        return Ok(vec![canonical_root]);
    }

    let mut files = Vec::new();
    walk_dir(&canonical_root, &canonical_root, 0, &mut files)?;
    files.sort();
    files.dedup();
    Ok(files)
}

fn walk_dir(root: &Path, dir: &Path, depth: usize, out: &mut Vec<PathBuf>) -> Result<(), CliError> {
    if depth > MAX_WALK_DEPTH {
        return Ok(());
    }

    let entries = fs::read_dir(dir).map_err(|source| CliError::Io {
        path: dir.to_path_buf(),
        source,
    })?;

    let mut paths = Vec::new();
    for entry in entries {
        let entry = entry.map_err(|source| CliError::Io {
            path: dir.to_path_buf(),
            source,
        })?;
        paths.push(entry.path());
    }
    paths.sort();

    for path in paths {
        let meta = fs::symlink_metadata(&path).map_err(|source| CliError::Io {
            path: path.clone(),
            source,
        })?;

        if meta.file_type().is_symlink() {
            let Ok(target) = fs::canonicalize(&path) else {
                continue;
            };
            if !target.starts_with(root) || target.is_dir() {
                continue;
            }
            if target.extension().and_then(|ext| ext.to_str()) == Some("luau") {
                out.push(target);
            }
            continue;
        }

        if meta.is_dir() {
            if let Some(name) = path.file_name().and_then(|n| n.to_str())
                && IGNORED_DIRS.contains(&name)
            {
                continue;
            }
            walk_dir(root, &path, depth + 1, out)?;
        } else if meta.is_file() && path.extension().and_then(|ext| ext.to_str()) == Some("luau") {
            out.push(path);
        }
    }

    Ok(())
}

/// Write `content` atomically to `root.join(rel_path)`, rejecting traversal or symlink escapes.
///
/// Intermediate directories are validated component-by-component before creation, and the
/// target file is written via a sibling temp file (`create_new(true)`) + `fs::rename` so
/// symlinks are never followed and partial writes never occur.
#[expect(
    clippy::too_many_lines,
    reason = "component-by-component directory containment check plus atomic temp-file rename"
)]
pub fn write_contained(root: &Path, rel_path: &Path, content: &str) -> Result<PathBuf, CliError> {
    if rel_path.is_absolute()
        || rel_path.components().any(|component| {
            matches!(
                component,
                Component::ParentDir | Component::RootDir | Component::Prefix(_)
            )
        })
    {
        return Err(CliError::PathEscape {
            path: rel_path.to_path_buf(),
            root: root.to_path_buf(),
        });
    }

    let file_name = rel_path.file_name().ok_or_else(|| CliError::PathEscape {
        path: rel_path.to_path_buf(),
        root: root.to_path_buf(),
    })?;

    fs::create_dir_all(root).map_err(|source| CliError::Io {
        path: root.to_path_buf(),
        source,
    })?;
    let canonical_root = fs::canonicalize(root).map_err(|source| CliError::Io {
        path: root.to_path_buf(),
        source,
    })?;

    // Walk and verify every intermediate parent component before creating directories.
    let mut current_dir = canonical_root.clone();
    if let Some(parent_rel) = rel_path.parent() {
        for component in parent_rel.components() {
            if let Component::Normal(segment) = component {
                current_dir.push(segment);
                match fs::symlink_metadata(&current_dir) {
                    Ok(meta) => {
                        if meta.file_type().is_symlink() || !meta.is_dir() {
                            return Err(CliError::PathEscape {
                                path: current_dir,
                                root: canonical_root,
                            });
                        }
                    }
                    Err(err) if err.kind() == std::io::ErrorKind::NotFound => {
                        fs::create_dir(&current_dir).map_err(|source| CliError::Io {
                            path: current_dir.clone(),
                            source,
                        })?;
                    }
                    Err(source) => {
                        return Err(CliError::Io {
                            path: current_dir,
                            source,
                        });
                    }
                }
            }
        }
    }

    let canonical_parent = fs::canonicalize(&current_dir).map_err(|source| CliError::Io {
        path: current_dir.clone(),
        source,
    })?;
    if !canonical_parent.starts_with(&canonical_root) {
        return Err(CliError::PathEscape {
            path: canonical_parent,
            root: canonical_root,
        });
    }

    let target = canonical_parent.join(file_name);
    if let Ok(meta) = fs::symlink_metadata(&target)
        && meta.file_type().is_symlink()
    {
        return Err(CliError::PathEscape {
            path: target,
            root: canonical_root,
        });
    }

    // Write to a sibling temp file with `create_new(true)` and atomically rename into place.
    let seq = TEMP_COUNTER.fetch_add(1, Ordering::Relaxed);
    let tmp_name = format!(
        ".truss_tmp_{}_{}_{}",
        std::process::id(),
        seq,
        file_name.to_string_lossy()
    );
    let tmp_path = canonical_parent.join(tmp_name);
    let mut tmp_file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&tmp_path)
        .map_err(|source| CliError::Io {
            path: tmp_path.clone(),
            source,
        })?;

    if let Err(source) = tmp_file.write_all(content.as_bytes()) {
        let _ = fs::remove_file(&tmp_path);
        return Err(CliError::Io {
            path: tmp_path,
            source,
        });
    }
    drop(tmp_file);

    if let Err(source) = fs::rename(&tmp_path, &target) {
        let _ = fs::remove_file(&tmp_path);
        return Err(CliError::Io {
            path: target,
            source,
        });
    }

    Ok(target)
}
