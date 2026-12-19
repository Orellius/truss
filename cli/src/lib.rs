//! Optional zero-IDL Luau code generator and static security auditor for `truss`.

pub mod annotation;
pub mod audit;
pub mod codegen;
pub mod error;
pub mod io;
pub mod model;
pub mod parse;

use std::path::{Path, PathBuf};

use crate::audit::{AuditOptions, audit_files};
use crate::codegen::{GenOptions, GeneratedFile, generate_project};
use crate::error::CliError;
use crate::io::{collect_luau_files, write_contained};
use crate::model::AuditFinding;
use crate::parse::parse_project;

/// Parse a Luau source string with `full_moon` using Luau syntax.
pub fn parse_luau(source: &str) -> Result<full_moon::ast::Ast, CliError> {
    parse::parse_luau(source, Path::new("<memory>"))
}

/// Run code generation over `input` and write generated `.luau` files into `out_dir`.
pub fn run_gen(
    input: &Path,
    out_dir: &Path,
    options: &GenOptions,
) -> Result<Vec<PathBuf>, CliError> {
    let files = collect_luau_files(input)?;
    let project = parse_project(input, &files)?;
    let generated = generate_project(&project, options)?;
    let mut written = Vec::with_capacity(generated.len());
    for file in generated {
        let path = write_contained(out_dir, &file.rel_path, &file.content)?;
        written.push(path);
    }
    Ok(written)
}

/// Generate Luau outputs in memory without writing to disk.
pub fn generate_in_memory(
    input: &Path,
    options: &GenOptions,
) -> Result<Vec<GeneratedFile>, CliError> {
    let files = collect_luau_files(input)?;
    let project = parse_project(input, &files)?;
    generate_project(&project, options)
}

/// Run static security audit over all `.luau` files under `input`.
pub fn run_audit(input: &Path, options: &AuditOptions) -> Result<Vec<AuditFinding>, CliError> {
    let files = collect_luau_files(input)?;
    audit_files(&files, options)
}
