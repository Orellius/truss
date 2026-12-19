//! Emits `Net.define(...)` contract modules from `-- @truss net` `export type` blocks.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::path::PathBuf;

use crate::codegen::schema::{
    emit_named_buffer_codec_pair, render_luau_type, render_schema_expr, resolve_type,
};
use crate::codegen::{GenOptions, GeneratedFile, file_header, luau_number, luau_string};
use crate::error::CliError;
use crate::model::{EndpointDef, EndpointKind, NetContractDef, ParsedProject, RateSpec, WireCodec};

const MAX_UNRELIABLE_BYTES: u32 = 900;

/// Generate `<ContractName>.net.gen.luau` for a parsed `-- @truss net` contract.
#[expect(
    clippy::too_many_lines,
    reason = "linear Net.define module emitter across c2s, s2c, and rpc variants"
)]
pub fn generate_net_module(
    contract: &NetContractDef,
    project: &ParsedProject,
    options: &GenOptions,
) -> Result<GeneratedFile, CliError> {
    let mut seen_wire_names = BTreeSet::new();
    let mut sorted_endpoints: Vec<&EndpointDef> = contract.endpoints.iter().collect();
    sorted_endpoints.sort_by(|a, b| a.field_name.cmp(&b.field_name));

    let mut codec_defs = String::new();
    let mut endpoint_schema_refs: BTreeMap<String, String> = BTreeMap::new();

    for ep in &sorted_endpoints {
        let wire_name = ep.wire_name.as_deref().unwrap_or(&ep.field_name);
        if wire_name == "__truss_rpc_req" || wire_name == "__truss_rpc_res" {
            return Err(CliError::Validation {
                path: contract.source_path.clone(),
                message: format!(
                    "endpoint '{}' uses reserved wire name '{wire_name}'",
                    ep.field_name
                ),
            });
        }
        if !seen_wire_names.insert(wire_name.to_string()) {
            return Err(CliError::Validation {
                path: contract.source_path.clone(),
                message: format!(
                    "duplicate wire name '{wire_name}' in contract '{}'",
                    contract.type_name
                ),
            });
        }

        if ep.codec == WireCodec::Buffer {
            let resolved = resolve_type(
                &ep.request,
                project,
                &contract.source_path,
                &mut BTreeSet::new(),
            )?;
            let type_alias = format!("Payload_{}", ep.field_name);
            let enc_fn = format!("encode_{}", ep.field_name);
            let dec_fn = format!("decode_{}", ep.field_name);
            let (enc_src, dec_src, min_b, max_b) = emit_named_buffer_codec_pair(
                &enc_fn,
                &dec_fn,
                &type_alias,
                &resolved,
                &contract.source_path,
            )?;

            if let EndpointKind::C2s {
                unreliable: true,
                max_bytes,
                ..
            }
            | EndpointKind::S2c {
                unreliable: true,
                max_bytes,
                ..
            } = &ep.kind
            {
                let limit = max_bytes.unwrap_or(MAX_UNRELIABLE_BYTES);
                if max_b.is_none_or(|actual_max| actual_max > limit) {
                    return Err(CliError::Validation {
                        path: contract.source_path.clone(),
                        message: format!(
                            "unreliable endpoint '{}' buffer codec max size exceeds {limit} bytes",
                            ep.field_name
                        ),
                    });
                }
            }

            let _ = writeln!(
                codec_defs,
                "type {type_alias} = {}\n",
                render_luau_type(&resolved, 0)
            );
            codec_defs.push_str(&enc_src);
            codec_defs.push('\n');
            codec_defs.push_str(&dec_src);
            codec_defs.push('\n');

            let wire_opts = match max_b {
                Some(max) if min_b > 0 => format!("{{ min = {min_b}, max = {max} }}"),
                Some(max) => format!("{{ max = {max} }}"),
                None if min_b > 0 => format!("{{ min = {min_b} }}"),
                None => String::new(),
            };
            let schema_var = format!("schema_{}", ep.field_name);
            let _ = writeln!(
                codec_defs,
                "local {schema_var} = Schema.codec(Schema.buffer({wire_opts}), {dec_fn}, {enc_fn})\n"
            );
            endpoint_schema_refs.insert(ep.field_name.clone(), schema_var);
        }
    }

    let mut out = file_header();
    let _ = writeln!(
        out,
        "local Truss = require({})",
        luau_string(&options.truss_import)
    );
    out.push_str("local Net = Truss.Net\n");
    out.push_str("local Schema = Truss.Schema\n\n");

    if !codec_defs.is_empty() {
        out.push_str(&codec_defs);
    }

    out.push_str("local contract = Net.define({\n");
    for ep in &sorted_endpoints {
        let req_schema = if let Some(var) = endpoint_schema_refs.get(&ep.field_name) {
            var.clone()
        } else {
            render_schema_expr(&ep.request, None, project, &contract.source_path, 2)?
        };

        let ctor = match &ep.kind {
            EndpointKind::C2s {
                unreliable: true, ..
            } => "Net.c2sUnreliable",
            EndpointKind::C2s {
                unreliable: false, ..
            } => "Net.c2s",
            EndpointKind::S2c {
                unreliable: true, ..
            } => "Net.s2cUnreliable",
            EndpointKind::S2c {
                unreliable: false, ..
            } => "Net.s2c",
            EndpointKind::Rpc { .. } => "Net.rpc",
        };

        let _ = writeln!(out, "\t{} = {ctor}({{", ep.field_name);
        let _ = writeln!(out, "\t\tschema = {req_schema},");

        if let EndpointKind::Rpc { .. } = &ep.kind {
            let res_ty = ep.response.as_ref().ok_or_else(|| CliError::Validation {
                path: contract.source_path.clone(),
                message: format!("rpc endpoint '{}' missing response type", ep.field_name),
            })?;
            let response_schema =
                render_schema_expr(res_ty, None, project, &contract.source_path, 2)?;
            let _ = writeln!(out, "\t\tresponse = {response_schema},");
        }

        match &ep.kind {
            EndpointKind::C2s {
                rate,
                max_bytes,
                ordered,
                in_flight,
                ..
            } => {
                let _ = writeln!(out, "\t\trate = {},", render_rate(rate));
                if let Some(bytes) = max_bytes {
                    let _ = writeln!(out, "\t\tmaxBytes = {bytes},");
                }
                if *ordered {
                    out.push_str("\t\tordered = true,\n");
                }
                if *in_flight {
                    out.push_str("\t\tinFlight = true,\n");
                }
            }
            EndpointKind::S2c {
                max_bytes, ordered, ..
            } => {
                if let Some(bytes) = max_bytes {
                    let _ = writeln!(out, "\t\tmaxBytes = {bytes},");
                }
                if *ordered {
                    out.push_str("\t\tordered = true,\n");
                }
            }
            EndpointKind::Rpc {
                rate,
                timeout,
                in_flight,
            } => {
                let _ = writeln!(out, "\t\trate = {},", render_rate(rate));
                if let Some(sec) = timeout {
                    let _ = writeln!(out, "\t\ttimeout = {},", luau_number(*sec));
                }
                if *in_flight {
                    out.push_str("\t\tinFlight = true,\n");
                }
            }
        }

        if let Some(wire_name) = &ep.wire_name {
            let _ = writeln!(out, "\t\tname = {},", luau_string(wire_name));
        }
        out.push_str("\t}),\n");
    }
    out.push_str("})\n\n");

    if let Some(folder_name) = &contract.folder_name {
        let _ = writeln!(out, "-- Default folder name: {}", luau_string(folder_name));
    }
    out.push_str("return contract\n");

    Ok(GeneratedFile {
        rel_path: PathBuf::from(format!("{}.net.gen.luau", contract.type_name)),
        content: out,
    })
}

fn render_rate(rate: &RateSpec) -> String {
    match rate {
        RateSpec::Unlimited => String::from("Net.UNLIMITED"),
        RateSpec::Bucket { burst, per_sec } => {
            format!(
                "{{ burst = {}, perSec = {} }}",
                luau_number(*burst),
                luau_number(*per_sec)
            )
        }
    }
}
