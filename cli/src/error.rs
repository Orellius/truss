//! Error types for `truss-cli`.

use std::path::PathBuf;
use thiserror::Error;

/// Errors returned by `truss-cli` file I/O, parsing, validation, and code generation.
#[derive(Debug, Error)]
pub enum CliError {
    /// Filesystem I/O failure.
    #[error("I/O error at {path}: {source}")]
    Io {
        path: PathBuf,
        #[source]
        source: std::io::Error,
    },

    /// Input file exceeded the bounded read limit.
    #[error("file {path} exceeds maximum size of {max_bytes} bytes")]
    FileTooLarge { path: PathBuf, max_bytes: u64 },

    /// Output path attempted to escape the configured output directory.
    #[error("path {path} escapes root directory {root}")]
    PathEscape { path: PathBuf, root: PathBuf },

    /// `full_moon` failed to parse a Luau source file.
    #[error("failed to parse Luau in {path}: {message}")]
    ParseLuau { path: PathBuf, message: String },

    /// Invalid or unsupported `-- @truss` annotation.
    #[error("invalid @truss annotation at {path}:{line}: {message}")]
    Annotation {
        path: PathBuf,
        line: usize,
        message: String,
    },

    /// Schema, Net, State, or Boot validation error.
    #[error("validation error in {path}: {message}")]
    Validation { path: PathBuf, message: String },
}
