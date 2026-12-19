//! CLI entrypoint for `truss-cli`.

use std::path::PathBuf;
use std::process::ExitCode;

use clap::{Parser, Subcommand, ValueEnum};
use truss_cli::audit::{AuditFormat, AuditOptions, format_findings};
use truss_cli::codegen::GenOptions;
use truss_cli::model::Severity;
use truss_cli::{run_audit, run_gen};

#[derive(Debug, Parser)]
#[command(
    name = "truss-cli",
    version,
    about = "Optional zero-IDL Luau code generator and static security auditor for truss"
)]
struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Debug, Subcommand)]
enum Command {
    /// Generate Net contracts, buffer codecs, State packers, and boot wiring from --!strict Luau.
    Gen {
        /// Input Luau file or directory containing annotated `export type` blocks.
        #[arg(value_name = "INPUT")]
        input: PathBuf,

        /// Output directory for generated `.gen.luau` files.
        #[arg(short, long, value_name = "DIR")]
        out: PathBuf,

        /// Require path for `@truss` (default: `@truss`).
        #[arg(long, default_value = "@truss")]
        truss_import: String,

        /// Require path for `@truss-sim` (default: `@truss-sim`).
        #[arg(long, default_value = "@truss-sim")]
        sim_import: String,

        /// Optional require path prefix for `-- @truss service` modules in `boot.gen.luau`.
        #[arg(long)]
        services_prefix: Option<String>,
    },

    /// Audit Luau files for `InvokeClient`, unchecked `Instance` params, and yield-between-check-and-write.
    Audit {
        /// Input Luau file or directory to audit.
        #[arg(value_name = "INPUT")]
        input: PathBuf,

        /// Output format (`text` or `json`).
        #[arg(long, value_enum, default_value_t = CliFormat::Text)]
        format: CliFormat,

        /// Additional function or method names treated as yielding calls for TRUSS003.
        #[arg(long = "yield-fn", value_name = "NAME")]
        yield_fns: Vec<String>,
    },
}

#[derive(Debug, Clone, Copy, ValueEnum)]
enum CliFormat {
    Text,
    Json,
}

fn main() -> ExitCode {
    let cli = Cli::parse();
    match cli.command {
        Command::Gen {
            input,
            out,
            truss_import,
            sim_import,
            services_prefix,
        } => {
            let options = GenOptions {
                truss_import,
                sim_import,
                services_prefix,
            };
            match run_gen(&input, &out, &options) {
                Ok(written) => {
                    for path in &written {
                        println!("generated {}", path.display());
                    }
                    ExitCode::SUCCESS
                }
                Err(err) => {
                    eprintln!("error: {err}");
                    ExitCode::from(2)
                }
            }
        }
        Command::Audit {
            input,
            format,
            yield_fns,
        } => {
            let options = AuditOptions {
                extra_yield_fns: yield_fns,
            };
            match run_audit(&input, &options) {
                Ok(findings) => {
                    let fmt = match format {
                        CliFormat::Text => AuditFormat::Text,
                        CliFormat::Json => AuditFormat::Json,
                    };
                    print!("{}", format_findings(&findings, fmt));
                    let has_error = findings.iter().any(|f| f.severity == Severity::Error);
                    if has_error {
                        ExitCode::from(1)
                    } else {
                        ExitCode::SUCCESS
                    }
                }
                Err(err) => {
                    eprintln!("error: {err}");
                    ExitCode::from(2)
                }
            }
        }
    }
}
