//! Emits `Schema.*` expressions and bounds-checked binary `buffer` codecs.

use std::collections::BTreeSet;
use std::fmt::Write as _;
use std::path::{Path, PathBuf};

use crate::codegen::{GenOptions, GeneratedFile, file_header, luau_number, luau_string};
use crate::error::CliError;
use crate::model::{CodecDef, FieldHint, ParsedProject, StructField, TypeExpr};

const DEFAULT_STRING_MAX: u32 = 256;
const DEFAULT_ARRAY_MAX: u32 = 256;

/// Emit a standalone `<TypeName>.codec.gen.luau` module exporting `encode`, `decode`, and `schema`.
pub fn generate_codec_module(
    codec: &CodecDef,
    project: &ParsedProject,
    options: &GenOptions,
) -> Result<GeneratedFile, CliError> {
    let resolved = resolve_type(&codec.ty, project, &codec.source_path, &mut BTreeSet::new())?;
    let mut out = file_header();
    let _ = writeln!(
        out,
        "local Truss = require({})",
        luau_string(&options.truss_import)
    );
    out.push_str("local Schema = Truss.Schema\n\n");

    let luau_ty = render_luau_type(&resolved, 0);
    let _ = writeln!(out, "export type {} = {luau_ty}\n", codec.type_name);

    let (encode_fn, decode_fn, min_bytes, max_bytes) =
        emit_buffer_codec_pair(&codec.type_name, &resolved, &codec.source_path)?;

    out.push_str(&encode_fn);
    out.push('\n');
    out.push_str(&decode_fn);
    out.push('\n');

    let wire_opts = match max_bytes {
        Some(max) if min_bytes > 0 => format!("{{ min = {min_bytes}, max = {max} }}"),
        Some(max) => format!("{{ max = {max} }}"),
        None if min_bytes > 0 => format!("{{ min = {min_bytes} }}"),
        None => String::new(),
    };

    let _ = writeln!(
        out,
        "local schema = Schema.codec(Schema.buffer({wire_opts}), decode, encode)\n"
    );
    out.push_str("return table.freeze({\n");
    out.push_str("\tencode = encode,\n");
    out.push_str("\tdecode = decode,\n");
    out.push_str("\tschema = schema,\n");
    out.push_str("})\n");

    Ok(GeneratedFile {
        rel_path: PathBuf::from(format!("{}.codec.gen.luau", codec.type_name)),
        content: out,
    })
}

/// Render a `Schema.*` Luau expression for `ty` at `indent` tabs.
pub fn render_schema_expr(
    ty: &TypeExpr,
    hint: Option<&FieldHint>,
    project: &ParsedProject,
    path: &Path,
    indent: usize,
) -> Result<String, CliError> {
    let mut visiting = BTreeSet::new();
    render_schema_inner(ty, hint, project, path, indent, &mut visiting)
}

#[expect(
    clippy::too_many_lines,
    reason = "exhaustive match over TypeExpr variants"
)]
fn render_schema_inner(
    ty: &TypeExpr,
    hint: Option<&FieldHint>,
    project: &ParsedProject,
    path: &Path,
    indent: usize,
    visiting: &mut BTreeSet<String>,
) -> Result<String, CliError> {
    match ty {
        TypeExpr::Void => Ok(String::from("Schema.void()")),
        TypeExpr::Bool => Ok(String::from("Schema.bool()")),
        TypeExpr::Number => render_number_schema(hint, path),
        TypeExpr::String => render_string_schema(hint, path),
        TypeExpr::Vector3 => match hint {
            None
            | Some(FieldHint::Vec3 {
                max_magnitude: None,
            }) => Ok(String::from("Schema.vec3()")),
            Some(FieldHint::Vec3 {
                max_magnitude: Some(mag),
            }) => Ok(format!(
                "Schema.vec3({{ maxMagnitude = {} }})",
                luau_number(*mag)
            )),
            Some(_) => Err(CliError::Validation {
                path: path.to_path_buf(),
                message: String::from("incompatible @truss hint on Vector3 field"),
            }),
        },
        TypeExpr::CFrame => match hint {
            None | Some(FieldHint::CFrame { max_position: None }) => {
                Ok(String::from("Schema.cframe()"))
            }
            Some(FieldHint::CFrame {
                max_position: Some(pos),
            }) => Ok(format!(
                "Schema.cframe({{ maxPosition = {} }})",
                luau_number(*pos)
            )),
            Some(_) => Err(CliError::Validation {
                path: path.to_path_buf(),
                message: String::from("incompatible @truss hint on CFrame field"),
            }),
        },
        TypeExpr::Buffer => match hint {
            None => Ok(String::from("Schema.buffer()")),
            Some(FieldHint::Buffer { min, max }) => Ok(format!(
                "Schema.buffer({})",
                render_min_max_opts(*min, *max)
            )),
            Some(_) => Err(CliError::Validation {
                path: path.to_path_buf(),
                message: String::from("incompatible @truss hint on buffer field"),
            }),
        },
        TypeExpr::Instance => match hint {
            Some(FieldHint::Instance { class_name }) => {
                Ok(format!("Schema.instance({})", luau_string(class_name)))
            }
            _ => Err(CliError::Validation {
                path: path.to_path_buf(),
                message: String::from(
                    "Instance field requires @truss instance(ClassName) annotation (fail-closed)",
                ),
            }),
        },
        TypeExpr::LiteralString(s) => Ok(format!("Schema.literal({})", luau_string(s))),
        TypeExpr::LiteralBool(b) => Ok(format!("Schema.literal({b})")),
        TypeExpr::Optional(inner) => {
            let inner_expr = render_schema_inner(inner, hint, project, path, indent, visiting)?;
            Ok(format!("Schema.optional({inner_expr})"))
        }
        TypeExpr::Array(elem) => {
            let inner_expr = render_schema_inner(elem, None, project, path, indent, visiting)?;
            match hint {
                None => Ok(format!("Schema.array({inner_expr})")),
                Some(FieldHint::Array { min, max }) => {
                    let opts = render_min_max_opts(*min, *max);
                    if opts.is_empty() {
                        Ok(format!("Schema.array({inner_expr})"))
                    } else {
                        Ok(format!("Schema.array({inner_expr}, {opts})"))
                    }
                }
                Some(_) => Err(CliError::Validation {
                    path: path.to_path_buf(),
                    message: String::from("incompatible @truss hint on array field"),
                }),
            }
        }
        TypeExpr::Map { key, value } => {
            let key_expr = render_schema_inner(key, None, project, path, indent, visiting)?;
            let val_expr = render_schema_inner(value, None, project, path, indent, visiting)?;
            match hint {
                None => Ok(format!("Schema.map({key_expr}, {val_expr})")),
                Some(FieldHint::Map { min, max }) => {
                    let opts = render_min_max_opts(*min, *max);
                    if opts.is_empty() {
                        Ok(format!("Schema.map({key_expr}, {val_expr})"))
                    } else {
                        Ok(format!("Schema.map({key_expr}, {val_expr}, {opts})"))
                    }
                }
                Some(_) => Err(CliError::Validation {
                    path: path.to_path_buf(),
                    message: String::from("incompatible @truss hint on map field"),
                }),
            }
        }
        TypeExpr::Struct(fields) => {
            if fields.is_empty() {
                return Ok(String::from("Schema.struct({})"));
            }
            let tabs = "\t".repeat(indent);
            let field_tabs = "\t".repeat(indent + 1);
            let mut sorted: Vec<&StructField> = fields.iter().collect();
            sorted.sort_by(|a, b| a.name.cmp(&b.name));
            let mut out = String::from("Schema.struct({\n");
            for field in sorted {
                let expr = render_schema_inner(
                    &field.ty,
                    field.hint.as_ref(),
                    project,
                    path,
                    indent + 1,
                    visiting,
                )?;
                let _ = writeln!(out, "{field_tabs}{} = {expr},", field.name);
            }
            let _ = write!(out, "{tabs}}})");
            Ok(out)
        }
        TypeExpr::Union(variants) => {
            if variants
                .iter()
                .all(|v| matches!(v, TypeExpr::LiteralString(_)))
            {
                let items: Vec<String> = variants
                    .iter()
                    .filter_map(|v| match v {
                        TypeExpr::LiteralString(s) => Some(luau_string(s)),
                        _ => None,
                    })
                    .collect();
                return Ok(format!("Schema.oneOf({{ {} }})", items.join(", ")));
            }
            let mut rendered = Vec::with_capacity(variants.len());
            for variant in variants {
                rendered.push(render_schema_inner(
                    variant, None, project, path, indent, visiting,
                )?);
            }
            Ok(format!("Schema.union({{ {} }})", rendered.join(", ")))
        }
        TypeExpr::Named(name) => {
            if !visiting.insert(name.clone()) {
                return Err(CliError::Validation {
                    path: path.to_path_buf(),
                    message: format!("cyclic type reference involving '{name}'"),
                });
            }
            let Some((_, target)) = project.exported_types.get(name) else {
                return Err(CliError::Validation {
                    path: path.to_path_buf(),
                    message: format!("unknown referenced export type '{name}'"),
                });
            };
            let res = render_schema_inner(target, hint, project, path, indent, visiting);
            visiting.remove(name);
            res
        }
    }
}

fn render_number_schema(hint: Option<&FieldHint>, path: &Path) -> Result<String, CliError> {
    match hint {
        None | Some(FieldHint::F32 | FieldHint::F64) => Ok(String::from("Schema.number()")),
        Some(FieldHint::U8) => Ok(String::from("Schema.int(0, 255)")),
        Some(FieldHint::U16) => Ok(String::from("Schema.int(0, 65535)")),
        Some(FieldHint::U32) => Ok(String::from("Schema.int(0, 4294967295)")),
        Some(FieldHint::I32) => Ok(String::from("Schema.int(-2147483648, 2147483647)")),
        Some(FieldHint::Int { min, max }) => match (min, max) {
            (Some(lo), Some(hi)) => Ok(format!("Schema.int({lo}, {hi})")),
            (Some(lo), None) => Ok(format!("Schema.int({lo})")),
            (None, Some(hi)) => Ok(format!("Schema.int(nil, {hi})")),
            (None, None) => Ok(String::from("Schema.int()")),
        },
        Some(FieldHint::Number { min, max }) => {
            let mut parts = Vec::new();
            if let Some(lo) = min {
                parts.push(format!("min = {}", luau_number(*lo)));
            }
            if let Some(hi) = max {
                parts.push(format!("max = {}", luau_number(*hi)));
            }
            if parts.is_empty() {
                Ok(String::from("Schema.number()"))
            } else {
                Ok(format!("Schema.number({{ {} }})", parts.join(", ")))
            }
        }
        Some(_) => Err(CliError::Validation {
            path: path.to_path_buf(),
            message: String::from("incompatible @truss hint on number field"),
        }),
    }
}

fn render_string_schema(hint: Option<&FieldHint>, path: &Path) -> Result<String, CliError> {
    match hint {
        None => Ok(String::from("Schema.string()")),
        Some(FieldHint::Key) => Ok(String::from("Schema.key()")),
        Some(FieldHint::String {
            min,
            max,
            raw_bytes,
        }) => {
            let mut parts = Vec::new();
            if let Some(lo) = min {
                parts.push(format!("min = {lo}"));
            }
            if let Some(hi) = max {
                parts.push(format!("max = {hi}"));
            }
            if *raw_bytes {
                parts.push(String::from("rawBytes = true"));
            }
            if parts.is_empty() {
                Ok(String::from("Schema.string()"))
            } else {
                Ok(format!("Schema.string({{ {} }})", parts.join(", ")))
            }
        }
        Some(_) => Err(CliError::Validation {
            path: path.to_path_buf(),
            message: String::from("incompatible @truss hint on string field"),
        }),
    }
}

fn render_min_max_opts(min: Option<u32>, max: Option<u32>) -> String {
    let mut parts = Vec::new();
    if let Some(lo) = min {
        parts.push(format!("min = {lo}"));
    }
    if let Some(hi) = max {
        parts.push(format!("max = {hi}"));
    }
    if parts.is_empty() {
        String::new()
    } else {
        format!("{{ {} }}", parts.join(", "))
    }
}

/// Resolve all `TypeExpr::Named` references recursively, rejecting cycles.
pub fn resolve_type(
    ty: &TypeExpr,
    project: &ParsedProject,
    path: &Path,
    visiting: &mut BTreeSet<String>,
) -> Result<TypeExpr, CliError> {
    match ty {
        TypeExpr::Named(name) => {
            if !visiting.insert(name.clone()) {
                return Err(CliError::Validation {
                    path: path.to_path_buf(),
                    message: format!("cyclic type reference involving '{name}'"),
                });
            }
            let Some((_, target)) = project.exported_types.get(name) else {
                return Err(CliError::Validation {
                    path: path.to_path_buf(),
                    message: format!("unknown referenced export type '{name}'"),
                });
            };
            let resolved = resolve_type(target, project, path, visiting)?;
            visiting.remove(name);
            Ok(resolved)
        }
        TypeExpr::Optional(inner) => Ok(TypeExpr::Optional(Box::new(resolve_type(
            inner, project, path, visiting,
        )?))),
        TypeExpr::Array(elem) => Ok(TypeExpr::Array(Box::new(resolve_type(
            elem, project, path, visiting,
        )?))),
        TypeExpr::Map { key, value } => Ok(TypeExpr::Map {
            key: Box::new(resolve_type(key, project, path, visiting)?),
            value: Box::new(resolve_type(value, project, path, visiting)?),
        }),
        TypeExpr::Struct(fields) => {
            let mut out = Vec::with_capacity(fields.len());
            for field in fields {
                out.push(StructField {
                    name: field.name.clone(),
                    ty: resolve_type(&field.ty, project, path, visiting)?,
                    hint: field.hint.clone(),
                    line: field.line,
                });
            }
            Ok(TypeExpr::Struct(out))
        }
        TypeExpr::Union(items) => {
            let mut out = Vec::with_capacity(items.len());
            for item in items {
                out.push(resolve_type(item, project, path, visiting)?);
            }
            Ok(TypeExpr::Union(out))
        }
        other => Ok(other.clone()),
    }
}

/// Render a `TypeExpr` as strict Luau type syntax (never emitting `{ read T }`).
pub fn render_luau_type(ty: &TypeExpr, indent: usize) -> String {
    match ty {
        TypeExpr::Void => String::from("nil"),
        TypeExpr::Bool => String::from("boolean"),
        TypeExpr::Number => String::from("number"),
        TypeExpr::String => String::from("string"),
        TypeExpr::Vector3 => String::from("Vector3"),
        TypeExpr::CFrame => String::from("CFrame"),
        TypeExpr::Buffer => String::from("buffer"),
        TypeExpr::Instance => String::from("Instance"),
        TypeExpr::LiteralString(s) => luau_string(s),
        TypeExpr::LiteralBool(b) => b.to_string(),
        TypeExpr::Optional(inner) => format!("{}?", render_luau_type(inner, indent)),
        TypeExpr::Array(elem) => format!("{{ {} }}", render_luau_type(elem, indent)),
        TypeExpr::Map { key, value } => {
            format!(
                "{{ [{}]: {} }}",
                render_luau_type(key, indent),
                render_luau_type(value, indent)
            )
        }
        TypeExpr::Struct(fields) => {
            if fields.is_empty() {
                return String::from("{}");
            }
            let tabs = "\t".repeat(indent);
            let field_tabs = "\t".repeat(indent + 1);
            let mut sorted: Vec<&StructField> = fields.iter().collect();
            sorted.sort_by(|a, b| a.name.cmp(&b.name));
            let mut out = String::from("{\n");
            for field in sorted {
                let _ = writeln!(
                    out,
                    "{field_tabs}read {}: {},",
                    field.name,
                    render_luau_type(&field.ty, indent + 1)
                );
            }
            let _ = write!(out, "{tabs}}}");
            out
        }
        TypeExpr::Union(items) => items
            .iter()
            .map(|item| render_luau_type(item, indent))
            .collect::<Vec<_>>()
            .join(" | "),
        TypeExpr::Named(name) => name.clone(),
    }
}

/// Emit a pair of local `encode`/`decode` Luau functions for a resolved struct/primitive `TypeExpr`.
///
/// Returns `(encode_source, decode_source, min_bytes, max_bytes)`.
pub fn emit_buffer_codec_pair(
    type_name: &str,
    resolved: &TypeExpr,
    path: &Path,
) -> Result<(String, String, u32, Option<u32>), CliError> {
    emit_named_buffer_codec_pair("encode", "decode", type_name, resolved, path)
}

/// Emit `encode_name` and `decode_name` Luau functions for `resolved`.
#[expect(
    clippy::too_many_lines,
    reason = "emits matched encode and decode Luau buffer loops in lockstep"
)]
pub fn emit_named_buffer_codec_pair(
    encode_name: &str,
    decode_name: &str,
    type_name: &str,
    resolved: &TypeExpr,
    path: &Path,
) -> Result<(String, String, u32, Option<u32>), CliError> {
    let TypeExpr::Struct(fields) = resolved else {
        return Err(CliError::Validation {
            path: path.to_path_buf(),
            message: format!(
                "buffer codec for '{type_name}' requires a struct table type (use codec=schema for primitives/unions)"
            ),
        });
    };

    let mut sorted: Vec<&StructField> = fields.iter().collect();
    sorted.sort_by(|a, b| a.name.cmp(&b.name));

    let mut min_bytes = 0u32;
    let mut max_bytes: Option<u32> = Some(0);
    let mut size_lines = String::new();
    let mut write_lines = String::new();
    let mut read_lines = String::new();
    let mut result_fields = String::new();

    for field in &sorted {
        let spec = classify_wire_field(field, path)?;
        min_bytes = min_bytes
            .checked_add(spec.min_bytes)
            .ok_or_else(|| CliError::Validation {
                path: path.to_path_buf(),
                message: format!("buffer codec '{type_name}' min byte size overflow"),
            })?;
        max_bytes = match (max_bytes, spec.max_bytes) {
            (Some(acc), Some(add)) => {
                let sum = acc.checked_add(add).ok_or_else(|| CliError::Validation {
                    path: path.to_path_buf(),
                    message: format!("buffer codec '{type_name}' max byte size overflow"),
                })?;
                Some(sum)
            }
            _ => None,
        };
        let fname = &field.name;
        let var = format!("v_{fname}");
        match spec.kind {
            WireFieldKind::Bool => {
                size_lines.push_str("\tsize += 1\n");
                let _ = writeln!(
                    write_lines,
                    "\tbuffer.writeu8(buf, offset, if value.{fname} then 1 else 0)"
                );
                write_lines.push_str("\toffset += 1\n");
                read_lines.push_str(
                    "\tif offset + 1 > len then\n\t\treturn false, \"truncated buffer\"\n\tend\n",
                );
                let _ = writeln!(
                    read_lines,
                    "\tlocal raw_{fname} = buffer.readu8(buf, offset)"
                );
                read_lines.push_str("\toffset += 1\n");
                let _ = writeln!(
                    read_lines,
                    "\tif raw_{fname} ~= 0 and raw_{fname} ~= 1 then\n\t\treturn false, \"invalid bool byte\"\n\tend"
                );
                let _ = writeln!(read_lines, "\tlocal {var} = raw_{fname} == 1");
            }
            WireFieldKind::Num {
                read_op,
                write_op,
                bytes,
                min,
                max,
                integer,
            } => {
                let _ = writeln!(size_lines, "\tsize += {bytes}");
                let _ = writeln!(
                    write_lines,
                    "\tassert(value.{fname} == value.{fname} and math.abs(value.{fname}) ~= math.huge, \"{fname} must be finite\")"
                );
                if integer {
                    let _ = writeln!(
                        write_lines,
                        "\tassert(math.floor(value.{fname}) == value.{fname}, \"{fname} must be an integer\")"
                    );
                }
                if let Some(lo) = min {
                    let _ = writeln!(
                        write_lines,
                        "\tassert(value.{fname} >= {}, \"{fname} < {}\")",
                        luau_number(lo),
                        luau_number(lo)
                    );
                }
                if let Some(hi) = max {
                    let _ = writeln!(
                        write_lines,
                        "\tassert(value.{fname} <= {}, \"{fname} > {}\")",
                        luau_number(hi),
                        luau_number(hi)
                    );
                }
                let _ = writeln!(
                    write_lines,
                    "\tbuffer.{write_op}(buf, offset, value.{fname})"
                );
                let _ = writeln!(write_lines, "\toffset += {bytes}");
                let _ = writeln!(
                    read_lines,
                    "\tif offset + {bytes} > len then\n\t\treturn false, \"truncated buffer\"\n\tend"
                );
                let _ = writeln!(read_lines, "\tlocal {var} = buffer.{read_op}(buf, offset)");
                let _ = writeln!(read_lines, "\toffset += {bytes}");
                if !integer {
                    let _ = writeln!(
                        read_lines,
                        "\tif {var} ~= {var} or {var} == math.huge or {var} == -math.huge then\n\t\treturn false, \"non-finite number\"\n\tend"
                    );
                }
                if let Some(lo) = min {
                    let _ = writeln!(
                        read_lines,
                        "\tif {var} < {} then\n\t\treturn false, \"{fname} < {}\"\n\tend",
                        luau_number(lo),
                        luau_number(lo)
                    );
                }
                if let Some(hi) = max {
                    let _ = writeln!(
                        read_lines,
                        "\tif {var} > {} then\n\t\treturn false, \"{fname} > {}\"\n\tend",
                        luau_number(hi),
                        luau_number(hi)
                    );
                }
            }
            WireFieldKind::Str {
                min_len,
                max_len,
                raw_bytes,
                key_pattern,
            } => {
                let _ = writeln!(size_lines, "\tlocal len_{fname} = #value.{fname}");
                if min_len > 0 {
                    let _ = writeln!(
                        size_lines,
                        "\tassert(len_{fname} >= {min_len}, \"{fname} shorter than min length\")"
                    );
                }
                let _ = writeln!(
                    size_lines,
                    "\tassert(len_{fname} <= {max_len}, \"{fname} exceeds max length\")"
                );
                let _ = writeln!(size_lines, "\tsize += 2 + len_{fname}");

                let _ = writeln!(write_lines, "\tbuffer.writeu16(buf, offset, len_{fname})");
                write_lines.push_str("\toffset += 2\n");
                let _ = writeln!(
                    write_lines,
                    "\tbuffer.writestring(buf, offset, value.{fname}, len_{fname})"
                );
                let _ = writeln!(write_lines, "\toffset += len_{fname}");

                read_lines.push_str(
                    "\tif offset + 2 > len then\n\t\treturn false, \"truncated buffer\"\n\tend\n",
                );
                let _ = writeln!(
                    read_lines,
                    "\tlocal len_{fname} = buffer.readu16(buf, offset)"
                );
                read_lines.push_str("\toffset += 2\n");
                if min_len > 0 {
                    let _ = writeln!(
                        read_lines,
                        "\tif len_{fname} < {min_len} then\n\t\treturn false, \"{fname} too short\"\n\tend"
                    );
                }
                let _ = writeln!(
                    read_lines,
                    "\tif len_{fname} > {max_len} or offset + len_{fname} > len then\n\t\treturn false, \"{fname} length out of bounds\"\n\tend"
                );
                let _ = writeln!(
                    read_lines,
                    "\tlocal {var} = buffer.readstring(buf, offset, len_{fname})"
                );
                let _ = writeln!(read_lines, "\toffset += len_{fname}");
                if !raw_bytes {
                    let _ = writeln!(
                        read_lines,
                        "\tif utf8.len({var}) == nil then\n\t\treturn false, \"invalid UTF-8\"\n\tend"
                    );
                }
                if key_pattern {
                    let _ = writeln!(
                        read_lines,
                        "\tif string.match({var}, \"^[%w_%-]+$\") == nil then\n\t\treturn false, \"invalid key\"\n\tend"
                    );
                }
            }
            WireFieldKind::Vec3 { max_magnitude } => {
                size_lines.push_str("\tsize += 12\n");
                let _ = writeln!(
                    write_lines,
                    "\tbuffer.writef32(buf, offset, value.{fname}.X)"
                );
                let _ = writeln!(
                    write_lines,
                    "\tbuffer.writef32(buf, offset + 4, value.{fname}.Y)"
                );
                let _ = writeln!(
                    write_lines,
                    "\tbuffer.writef32(buf, offset + 8, value.{fname}.Z)"
                );
                write_lines.push_str("\toffset += 12\n");

                read_lines.push_str(
                    "\tif offset + 12 > len then\n\t\treturn false, \"truncated buffer\"\n\tend\n",
                );
                let _ = writeln!(
                    read_lines,
                    "\tlocal x_{fname} = buffer.readf32(buf, offset)"
                );
                let _ = writeln!(
                    read_lines,
                    "\tlocal y_{fname} = buffer.readf32(buf, offset + 4)"
                );
                let _ = writeln!(
                    read_lines,
                    "\tlocal z_{fname} = buffer.readf32(buf, offset + 8)"
                );
                read_lines.push_str("\toffset += 12\n");
                let _ = writeln!(
                    read_lines,
                    "\tif x_{fname} ~= x_{fname} or y_{fname} ~= y_{fname} or z_{fname} ~= z_{fname} or math.abs(x_{fname}) == math.huge or math.abs(y_{fname}) == math.huge or math.abs(z_{fname}) == math.huge then\n\t\treturn false, \"non-finite Vector3\"\n\tend"
                );
                let _ = writeln!(
                    read_lines,
                    "\tlocal {var} = Vector3.new(x_{fname}, y_{fname}, z_{fname})"
                );
                if let Some(mag) = max_magnitude {
                    let _ = writeln!(
                        read_lines,
                        "\tif {var}.Magnitude > {} then\n\t\treturn false, \"{fname} magnitude exceeded\"\n\tend",
                        luau_number(mag)
                    );
                }
            }
            WireFieldKind::Bytes { min_len, max_len } => {
                let _ = writeln!(
                    size_lines,
                    "\tlocal len_{fname} = buffer.len(value.{fname})"
                );
                if min_len > 0 {
                    let _ = writeln!(
                        size_lines,
                        "\tassert(len_{fname} >= {min_len}, \"{fname} shorter than min bytes\")"
                    );
                }
                let _ = writeln!(
                    size_lines,
                    "\tassert(len_{fname} <= {max_len}, \"{fname} exceeds max bytes\")"
                );
                let _ = writeln!(size_lines, "\tsize += 2 + len_{fname}");

                let _ = writeln!(write_lines, "\tbuffer.writeu16(buf, offset, len_{fname})");
                write_lines.push_str("\toffset += 2\n");
                let _ = writeln!(
                    write_lines,
                    "\tbuffer.copy(buf, offset, value.{fname}, 0, len_{fname})"
                );
                let _ = writeln!(write_lines, "\toffset += len_{fname}");

                read_lines.push_str(
                    "\tif offset + 2 > len then\n\t\treturn false, \"truncated buffer\"\n\tend\n",
                );
                let _ = writeln!(
                    read_lines,
                    "\tlocal len_{fname} = buffer.readu16(buf, offset)"
                );
                read_lines.push_str("\toffset += 2\n");
                if min_len > 0 {
                    let _ = writeln!(
                        read_lines,
                        "\tif len_{fname} < {min_len} then\n\t\treturn false, \"{fname} too short\"\n\tend"
                    );
                }
                let _ = writeln!(
                    read_lines,
                    "\tif len_{fname} > {max_len} or offset + len_{fname} > len then\n\t\treturn false, \"{fname} length out of bounds\"\n\tend"
                );
                let _ = writeln!(read_lines, "\tlocal {var} = buffer.create(len_{fname})");
                let _ = writeln!(
                    read_lines,
                    "\tbuffer.copy({var}, 0, buf, offset, len_{fname})"
                );
                let _ = writeln!(read_lines, "\toffset += len_{fname}");
            }
        }
        let _ = writeln!(result_fields, "\t\t{fname} = {var},");
    }

    let mut encode_fn = String::new();
    let _ = writeln!(
        encode_fn,
        "local function {encode_name}(value: {type_name}): buffer"
    );
    encode_fn.push_str("\tlocal size = 0\n");
    encode_fn.push_str(&size_lines);
    encode_fn.push_str("\tlocal buf = buffer.create(size)\n");
    encode_fn.push_str("\tlocal offset = 0\n");
    encode_fn.push_str(&write_lines);
    encode_fn.push_str("\treturn buf\n");
    encode_fn.push_str("end\n");

    let mut decode_fn = String::new();
    let _ = writeln!(
        decode_fn,
        "local function {decode_name}(buf: buffer): (boolean, {type_name} | string)"
    );
    decode_fn.push_str("\tlocal len = buffer.len(buf)\n");
    decode_fn.push_str("\tlocal offset = 0\n");
    decode_fn.push_str(&read_lines);
    decode_fn.push_str("\tif offset ~= len then\n\t\treturn false, \"trailing bytes\"\n\tend\n");
    decode_fn.push_str("\treturn true, {\n");
    decode_fn.push_str(&result_fields);
    decode_fn.push_str("\t}\n");
    decode_fn.push_str("end\n");

    Ok((encode_fn, decode_fn, min_bytes, max_bytes))
}

struct WireFieldSpec {
    kind: WireFieldKind,
    min_bytes: u32,
    max_bytes: Option<u32>,
}

enum WireFieldKind {
    Bool,
    Num {
        read_op: &'static str,
        write_op: &'static str,
        bytes: u32,
        min: Option<f64>,
        max: Option<f64>,
        integer: bool,
    },
    Str {
        min_len: u32,
        max_len: u32,
        raw_bytes: bool,
        key_pattern: bool,
    },
    Vec3 {
        max_magnitude: Option<f64>,
    },
    Bytes {
        min_len: u32,
        max_len: u32,
    },
}

#[expect(
    clippy::as_conversions,
    clippy::cast_precision_loss,
    reason = "i64 range bounds rendered as Luau f64 numbers"
)]
fn i64_to_f64(v: i64) -> f64 {
    v as f64
}

#[expect(
    clippy::too_many_lines,
    reason = "exhaustive field-to-wire descriptor mapping"
)]
fn classify_wire_field(field: &StructField, path: &Path) -> Result<WireFieldSpec, CliError> {
    match &field.ty {
        TypeExpr::Bool => Ok(WireFieldSpec {
            kind: WireFieldKind::Bool,
            min_bytes: 1,
            max_bytes: Some(1),
        }),
        TypeExpr::Number => {
            let spec = match field.hint.as_ref() {
                Some(FieldHint::U8) => WireFieldSpec {
                    kind: WireFieldKind::Num {
                        read_op: "readu8",
                        write_op: "writeu8",
                        bytes: 1,
                        min: Some(0.0),
                        max: Some(255.0),
                        integer: true,
                    },
                    min_bytes: 1,
                    max_bytes: Some(1),
                },
                Some(FieldHint::U16) => WireFieldSpec {
                    kind: WireFieldKind::Num {
                        read_op: "readu16",
                        write_op: "writeu16",
                        bytes: 2,
                        min: Some(0.0),
                        max: Some(65535.0),
                        integer: true,
                    },
                    min_bytes: 2,
                    max_bytes: Some(2),
                },
                Some(FieldHint::U32) => WireFieldSpec {
                    kind: WireFieldKind::Num {
                        read_op: "readu32",
                        write_op: "writeu32",
                        bytes: 4,
                        min: Some(0.0),
                        max: Some(4_294_967_295.0),
                        integer: true,
                    },
                    min_bytes: 4,
                    max_bytes: Some(4),
                },
                Some(FieldHint::I32) => WireFieldSpec {
                    kind: WireFieldKind::Num {
                        read_op: "readi32",
                        write_op: "writei32",
                        bytes: 4,
                        min: Some(-2_147_483_648.0),
                        max: Some(2_147_483_647.0),
                        integer: true,
                    },
                    min_bytes: 4,
                    max_bytes: Some(4),
                },
                Some(FieldHint::Int { min, max }) => {
                    if let Some(lo) = min
                        && (*lo < i64::from(i32::MIN) || *lo > i64::from(i32::MAX))
                    {
                        return Err(CliError::Validation {
                            path: path.to_path_buf(),
                            message: format!(
                                "buffer codec int field '{}' min {lo} outside i32 range (use @truss u32 or f64)",
                                field.name
                            ),
                        });
                    }
                    if let Some(hi) = max
                        && (*hi < i64::from(i32::MIN) || *hi > i64::from(i32::MAX))
                    {
                        return Err(CliError::Validation {
                            path: path.to_path_buf(),
                            message: format!(
                                "buffer codec int field '{}' max {hi} outside i32 range (use @truss u32 or f64)",
                                field.name
                            ),
                        });
                    }
                    WireFieldSpec {
                        kind: WireFieldKind::Num {
                            read_op: "readi32",
                            write_op: "writei32",
                            bytes: 4,
                            min: Some(min.map_or(-2_147_483_648.0, i64_to_f64)),
                            max: Some(max.map_or(2_147_483_647.0, i64_to_f64)),
                            integer: true,
                        },
                        min_bytes: 4,
                        max_bytes: Some(4),
                    }
                }
                Some(FieldHint::F32) => WireFieldSpec {
                    kind: WireFieldKind::Num {
                        read_op: "readf32",
                        write_op: "writef32",
                        bytes: 4,
                        min: None,
                        max: None,
                        integer: false,
                    },
                    min_bytes: 4,
                    max_bytes: Some(4),
                },
                Some(FieldHint::Number { min, max }) => WireFieldSpec {
                    kind: WireFieldKind::Num {
                        read_op: "readf64",
                        write_op: "writef64",
                        bytes: 8,
                        min: *min,
                        max: *max,
                        integer: false,
                    },
                    min_bytes: 8,
                    max_bytes: Some(8),
                },
                None | Some(FieldHint::F64) => WireFieldSpec {
                    kind: WireFieldKind::Num {
                        read_op: "readf64",
                        write_op: "writef64",
                        bytes: 8,
                        min: None,
                        max: None,
                        integer: false,
                    },
                    min_bytes: 8,
                    max_bytes: Some(8),
                },
                Some(_) => {
                    return Err(CliError::Validation {
                        path: path.to_path_buf(),
                        message: format!(
                            "incompatible hint on buffer codec number field '{}'",
                            field.name
                        ),
                    });
                }
            };
            Ok(spec)
        }
        TypeExpr::String => {
            let (min_len, max_len, raw_bytes, key_pattern) = match field.hint.as_ref() {
                None => (0, DEFAULT_STRING_MAX, false, false),
                Some(FieldHint::Key) => (1, 32, false, true),
                Some(FieldHint::String {
                    min,
                    max,
                    raw_bytes,
                }) => (
                    min.unwrap_or(0),
                    max.unwrap_or(DEFAULT_STRING_MAX),
                    *raw_bytes,
                    false,
                ),
                Some(_) => {
                    return Err(CliError::Validation {
                        path: path.to_path_buf(),
                        message: format!(
                            "incompatible hint on buffer codec string field '{}'",
                            field.name
                        ),
                    });
                }
            };
            if min_len > max_len {
                return Err(CliError::Validation {
                    path: path.to_path_buf(),
                    message: format!(
                        "buffer codec string field '{}' min length {min_len} exceeds max length {max_len}",
                        field.name
                    ),
                });
            }
            if max_len > u32::from(u16::MAX) {
                return Err(CliError::Validation {
                    path: path.to_path_buf(),
                    message: format!(
                        "buffer codec string field '{}' max length {max_len} exceeds u16::MAX",
                        field.name
                    ),
                });
            }
            Ok(WireFieldSpec {
                kind: WireFieldKind::Str {
                    min_len,
                    max_len,
                    raw_bytes,
                    key_pattern,
                },
                min_bytes: 2 + min_len,
                max_bytes: Some(2 + max_len),
            })
        }
        TypeExpr::Vector3 => {
            let max_magnitude = match field.hint.as_ref() {
                None => None,
                Some(FieldHint::Vec3 { max_magnitude }) => *max_magnitude,
                Some(_) => {
                    return Err(CliError::Validation {
                        path: path.to_path_buf(),
                        message: format!(
                            "incompatible hint on buffer codec Vector3 field '{}'",
                            field.name
                        ),
                    });
                }
            };
            Ok(WireFieldSpec {
                kind: WireFieldKind::Vec3 { max_magnitude },
                min_bytes: 12,
                max_bytes: Some(12),
            })
        }
        TypeExpr::Buffer => {
            let (min_len, max_len) = match field.hint.as_ref() {
                None => (0, DEFAULT_ARRAY_MAX),
                Some(FieldHint::Buffer { min, max }) => {
                    (min.unwrap_or(0), max.unwrap_or(DEFAULT_ARRAY_MAX))
                }
                Some(_) => {
                    return Err(CliError::Validation {
                        path: path.to_path_buf(),
                        message: format!(
                            "incompatible hint on buffer codec buffer field '{}'",
                            field.name
                        ),
                    });
                }
            };
            if min_len > max_len {
                return Err(CliError::Validation {
                    path: path.to_path_buf(),
                    message: format!(
                        "buffer codec field '{}' min length {min_len} exceeds max length {max_len}",
                        field.name
                    ),
                });
            }
            if max_len > u32::from(u16::MAX) {
                return Err(CliError::Validation {
                    path: path.to_path_buf(),
                    message: format!(
                        "buffer codec field '{}' max length {max_len} exceeds u16::MAX",
                        field.name
                    ),
                });
            }
            Ok(WireFieldSpec {
                kind: WireFieldKind::Bytes { min_len, max_len },
                min_bytes: 2 + min_len,
                max_bytes: Some(2 + max_len),
            })
        }
        _ => Err(CliError::Validation {
            path: path.to_path_buf(),
            message: format!(
                "buffer codec field '{}' has unsupported type (supported: boolean, number, string, Vector3, buffer)",
                field.name
            ),
        }),
    }
}
