//! Emits `State.define(...)` bit-packer modules validated against Studio `0.751` limits.

use std::fmt::Write as _;
use std::path::PathBuf;

use crate::codegen::{GenOptions, GeneratedFile, file_header, luau_number, luau_string};
use crate::error::CliError;
use crate::model::{StateDef, StateFieldDef, StateFieldKind};

const MAX_ATTRIBUTES: usize = 64;
const MAX_NAME_BYTES: usize = 50;
const MAX_STRING_BYTES: usize = 50;
const MAX_PAYLOAD_BYTES: usize = 1024;
const WORD_BITS: u32 = 32;
const ATTR_BASE_OVERHEAD: usize = 6;
const STRING_LENGTH_OVERHEAD: usize = 4;
const NUMBER_BYTES: usize = 8;
const VECTOR3_BYTES: usize = 12;
const CFRAME_BYTES: usize = 50;

/// Generate `<StateName>.state.gen.luau` and verify all Roblox Server Authority limits at build time.
pub fn generate_state_module(
    state_def: &StateDef,
    options: &GenOptions,
) -> Result<GeneratedFile, CliError> {
    let mut sorted: Vec<&StateFieldDef> = state_def.fields.iter().collect();
    sorted.sort_by(|a, b| a.name.cmp(&b.name));

    validate_state_limits(state_def, &sorted)?;

    let sim_state_import = format!("{}/State", options.sim_import.trim_end_matches('/'));
    let mut out = file_header();
    let _ = writeln!(
        out,
        "local State = require({})\n",
        luau_string(&sim_state_import)
    );
    out.push_str("local schema = State.define({\n");
    for field in &sorted {
        let ctor = render_state_field(&field.kind);
        let _ = writeln!(out, "\t{} = {ctor},", field.name);
    }
    if state_def.prefix == "s_" {
        out.push_str("})\n\n");
    } else {
        let _ = writeln!(
            out,
            "}}, {{ prefix = {} }})\n",
            luau_string(&state_def.prefix)
        );
    }
    out.push_str("return schema\n");

    Ok(GeneratedFile {
        rel_path: PathBuf::from(format!("{}.state.gen.luau", state_def.type_name)),
        content: out,
    })
}

#[expect(
    clippy::too_many_lines,
    reason = "exhaustive Studio 0.751 limit validator matching State.luau layout"
)]
fn validate_state_limits(state_def: &StateDef, sorted: &[&StateFieldDef]) -> Result<(), CliError> {
    let mut word_attrs: Vec<String> = Vec::new();
    let mut current_bits = 0u32;
    let mut direct_bytes = 0usize;
    let mut direct_count = 0usize;

    for field in sorted {
        match &field.kind {
            StateFieldKind::Bool { .. } => {
                pack_bits(
                    &state_def.prefix,
                    1,
                    &mut word_attrs,
                    &mut current_bits,
                    state_def,
                )?;
            }
            StateFieldKind::Uint { bits, default } => {
                if let Some(val) = default {
                    let max = if *bits == 32 {
                        u32::MAX
                    } else {
                        (1u32 << bits) - 1
                    };
                    if *val > max {
                        return Err(CliError::Validation {
                            path: state_def.source_path.clone(),
                            message: format!(
                                "state field '{}' default {val} exceeds uint({bits}) max {max}",
                                field.name
                            ),
                        });
                    }
                }
                pack_bits(
                    &state_def.prefix,
                    u32::from(*bits),
                    &mut word_attrs,
                    &mut current_bits,
                    state_def,
                )?;
            }
            StateFieldKind::Int { bits, default } => {
                if let Some(val) = default {
                    let half = 1i64 << (*bits - 1);
                    if *val < -half || *val > half - 1 {
                        return Err(CliError::Validation {
                            path: state_def.source_path.clone(),
                            message: format!(
                                "state field '{}' default {val} out of int({bits}) range",
                                field.name
                            ),
                        });
                    }
                }
                pack_bits(
                    &state_def.prefix,
                    u32::from(*bits),
                    &mut word_attrs,
                    &mut current_bits,
                    state_def,
                )?;
            }
            StateFieldKind::Fixed {
                bits,
                scale,
                default,
            } => {
                if let Some(val) = default {
                    let half = f64::from(1u32 << (*bits - 1));
                    let scaled = (val * scale).round();
                    if scaled < -half || scaled > half - 1.0 {
                        return Err(CliError::Validation {
                            path: state_def.source_path.clone(),
                            message: format!(
                                "state field '{}' default {val} out of fixed({bits}, {scale}) range",
                                field.name
                            ),
                        });
                    }
                }
                pack_bits(
                    &state_def.prefix,
                    u32::from(*bits),
                    &mut word_attrs,
                    &mut current_bits,
                    state_def,
                )?;
            }
            StateFieldKind::Number { .. } => {
                let attr_name = format!("{}a{direct_count}", state_def.prefix);
                check_attr_name(&attr_name, state_def)?;
                direct_count += 1;
                direct_bytes += attr_name.len() + ATTR_BASE_OVERHEAD + NUMBER_BYTES;
            }
            StateFieldKind::String { max_bytes, default } => {
                let limit = usize::from(*max_bytes);
                if limit > MAX_STRING_BYTES {
                    return Err(CliError::Validation {
                        path: state_def.source_path.clone(),
                        message: format!(
                            "state field '{}' maxBytes {limit} exceeds Studio limit of 50 bytes",
                            field.name
                        ),
                    });
                }
                if let Some(def) = default
                    && def.len() > limit
                {
                    return Err(CliError::Validation {
                        path: state_def.source_path.clone(),
                        message: format!(
                            "state field '{}' default string exceeds {limit} bytes",
                            field.name
                        ),
                    });
                }
                let attr_name = format!("{}a{direct_count}", state_def.prefix);
                check_attr_name(&attr_name, state_def)?;
                direct_count += 1;
                direct_bytes +=
                    attr_name.len() + ATTR_BASE_OVERHEAD + STRING_LENGTH_OVERHEAD + limit;
            }
            StateFieldKind::Vec3 => {
                let attr_name = format!("{}a{direct_count}", state_def.prefix);
                check_attr_name(&attr_name, state_def)?;
                direct_count += 1;
                direct_bytes += attr_name.len() + ATTR_BASE_OVERHEAD + VECTOR3_BYTES;
            }
            StateFieldKind::CFrame => {
                let attr_name = format!("{}a{direct_count}", state_def.prefix);
                check_attr_name(&attr_name, state_def)?;
                direct_count += 1;
                direct_bytes += attr_name.len() + ATTR_BASE_OVERHEAD + CFRAME_BYTES;
            }
        }
    }

    let attr_count = word_attrs.len() + direct_count;
    if attr_count > MAX_ATTRIBUTES {
        return Err(CliError::Validation {
            path: state_def.source_path.clone(),
            message: format!(
                "@truss state '{}' uses {attr_count} attributes (Studio 0.751 cap: {MAX_ATTRIBUTES})",
                state_def.type_name
            ),
        });
    }

    let word_bytes: usize = word_attrs
        .iter()
        .map(|name| name.len() + ATTR_BASE_OVERHEAD + NUMBER_BYTES)
        .sum();
    let total_bytes = word_bytes + direct_bytes;
    if total_bytes > MAX_PAYLOAD_BYTES {
        return Err(CliError::Validation {
            path: state_def.source_path.clone(),
            message: format!(
                "@truss state '{}' estimated payload {total_bytes} bytes exceeds Studio 0.751 cap of {MAX_PAYLOAD_BYTES} bytes",
                state_def.type_name
            ),
        });
    }

    Ok(())
}

fn pack_bits(
    prefix: &str,
    bits: u32,
    word_attrs: &mut Vec<String>,
    current_bits: &mut u32,
    state_def: &StateDef,
) -> Result<(), CliError> {
    if word_attrs.is_empty() || *current_bits + bits > WORD_BITS {
        let attr_name = format!("{prefix}w{}", word_attrs.len());
        check_attr_name(&attr_name, state_def)?;
        word_attrs.push(attr_name);
        *current_bits = 0;
    }
    *current_bits += bits;
    Ok(())
}

fn check_attr_name(attr_name: &str, state_def: &StateDef) -> Result<(), CliError> {
    if attr_name.len() > MAX_NAME_BYTES {
        return Err(CliError::Validation {
            path: state_def.source_path.clone(),
            message: format!(
                "@truss state '{}' attribute name '{attr_name}' exceeds {MAX_NAME_BYTES} bytes",
                state_def.type_name
            ),
        });
    }
    Ok(())
}

fn render_state_field(kind: &StateFieldKind) -> String {
    match kind {
        StateFieldKind::Bool { default: None } => String::from("State.bool()"),
        StateFieldKind::Bool { default: Some(val) } => format!("State.bool({val})"),
        StateFieldKind::Uint {
            bits,
            default: None,
        } => format!("State.uint({bits})"),
        StateFieldKind::Uint {
            bits,
            default: Some(val),
        } => format!("State.uint({bits}, {val})"),
        StateFieldKind::Int {
            bits,
            default: None,
        } => format!("State.int({bits})"),
        StateFieldKind::Int {
            bits,
            default: Some(val),
        } => format!("State.int({bits}, {val})"),
        StateFieldKind::Fixed {
            bits,
            scale,
            default: None,
        } => format!("State.fixed({bits}, {})", luau_number(*scale)),
        StateFieldKind::Fixed {
            bits,
            scale,
            default: Some(val),
        } => format!(
            "State.fixed({bits}, {}, {})",
            luau_number(*scale),
            luau_number(*val)
        ),
        StateFieldKind::Number { default: None } => String::from("State.number()"),
        StateFieldKind::Number { default: Some(val) } => {
            format!("State.number({})", luau_number(*val))
        }
        StateFieldKind::String {
            max_bytes,
            default: None,
        } => {
            if *max_bytes == 50 {
                String::from("State.string()")
            } else {
                format!("State.string({max_bytes})")
            }
        }
        StateFieldKind::String {
            max_bytes,
            default: Some(val),
        } => format!("State.string({max_bytes}, {})", luau_string(val)),
        StateFieldKind::Vec3 => String::from("State.vec3()"),
        StateFieldKind::CFrame => String::from("State.cframe()"),
    }
}
