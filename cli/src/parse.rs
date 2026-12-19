//! `full_moon` Luau AST parser and `@truss` IR extractor.

use std::path::Path;

use full_moon::ast::luau::{ExportedTypeDeclaration, TypeField, TypeFieldKey, TypeInfo};
use full_moon::ast::{Ast, Stmt};
use full_moon::node::Node;
use full_moon::tokenizer::{TokenReference, TokenType};
use full_moon::{LuaVersion, parse_fallible};

use crate::annotation::{
    TypeAnnotation, extract_truss_directives, parse_endpoint_annotation, parse_field_hint,
    parse_service_annotation, parse_state_field_hint, parse_type_annotation,
};
use crate::error::CliError;
use crate::io::read_bounded_utf8;
use crate::model::{
    CodecDef, EndpointDef, EndpointKind, NetContractDef, ParsedProject, ServiceDef, StateDef,
    StateFieldDef, StateFieldKind, StructField, TypeExpr,
};

/// Parse a Luau source string with `full_moon` using Luau syntax.
pub fn parse_luau(source: &str, path: &Path) -> Result<Ast, CliError> {
    let result = parse_fallible(source, LuaVersion::luau());
    let errors = result.errors();
    if errors.is_empty() {
        Ok(result.into_ast())
    } else {
        let message = errors
            .iter()
            .map(ToString::to_string)
            .collect::<Vec<_>>()
            .join("; ");
        Err(CliError::ParseLuau {
            path: path.to_path_buf(),
            message,
        })
    }
}

/// Parse a set of `.luau` files under `input_root` into a [`ParsedProject`].
pub fn parse_project(
    input_root: &Path,
    files: &[std::path::PathBuf],
) -> Result<ParsedProject, CliError> {
    let canonical_input =
        std::fs::canonicalize(input_root).unwrap_or_else(|_| input_root.to_path_buf());
    let canonical_root = if canonical_input.is_file() {
        canonical_input
            .parent()
            .unwrap_or(&canonical_input)
            .to_path_buf()
    } else {
        canonical_input
    };

    let mut project = ParsedProject::default();
    for path in files {
        let source = read_bounded_utf8(path)?;
        parse_file_into(&canonical_root, path, &source, &mut project)?;
    }

    Ok(project)
}

fn parse_file_into(
    root: &Path,
    path: &Path,
    source: &str,
    project: &mut ParsedProject,
) -> Result<(), CliError> {
    // 1. Check module header comments for `-- @truss service ...`.
    let header_comments = collect_header_comments(source);
    for (line, directive) in extract_truss_directives(&header_comments) {
        if let Some(svc) = parse_service_annotation(&directive, path, line)? {
            let rel_require = compute_relative_require(root, path);
            let module_stem = path
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or(&svc.name)
                .to_string();
            project.services.push(ServiceDef {
                name: svc.name,
                module_stem,
                relative_require: rel_require,
                factory: svc.factory,
                deps: svc.deps,
                order: svc.order,
                source_path: path.to_path_buf(),
            });
        }
    }

    // 2. Parse full Luau AST and inspect exported type declarations.
    let ast = parse_luau(source, path)?;
    for stmt in ast.nodes().stmts() {
        if let Stmt::ExportedTypeDeclaration(exported) = stmt {
            process_exported_type(exported, path, project)?;
        }
    }

    Ok(())
}

fn process_exported_type(
    exported: &ExportedTypeDeclaration,
    path: &Path,
    project: &mut ParsedProject,
) -> Result<(), CliError> {
    let decl = exported.type_declaration();
    let type_name = decl.type_name().token().to_string();
    let decl_line = token_line(exported.export_token());

    let leading_comments = collect_leading_comments(exported.export_token());
    let directives = extract_truss_directives(&leading_comments);

    let type_annotation = if directives.is_empty() {
        None
    } else if directives.len() == 1 {
        let (line, dir) = &directives[0];
        // Ignore `@truss service` if it happened to be attached to the first export type token.
        if dir.starts_with("service ") || dir == "service" {
            None
        } else {
            Some(parse_type_annotation(dir, path, *line)?)
        }
    } else {
        let filtered: Vec<_> = directives
            .into_iter()
            .filter(|(_, d)| !d.starts_with("service ") && d != "service")
            .collect();
        if filtered.len() > 1 {
            return Err(CliError::Annotation {
                path: path.to_path_buf(),
                line: filtered[1].0,
                message: format!("multiple @truss annotations on export type '{type_name}'"),
            });
        }
        match filtered.into_iter().next() {
            Some((line, dir)) => Some(parse_type_annotation(&dir, path, line)?),
            None => None,
        }
    };

    if decl.generics().is_some() {
        if type_annotation.is_some() {
            return Err(CliError::Validation {
                path: path.to_path_buf(),
                message: format!(
                    "annotated export type '{type_name}' at line {decl_line} cannot have generic parameters"
                ),
            });
        }
        return Ok(());
    }

    match type_annotation {
        Some(TypeAnnotation::Net { folder_name }) => {
            let contract = parse_net_contract(
                &type_name,
                folder_name,
                decl.type_definition(),
                path,
                decl_line,
            )?;
            project.net_contracts.push(contract);
        }
        Some(TypeAnnotation::State { prefix }) => {
            let state =
                parse_state_def(&type_name, prefix, decl.type_definition(), path, decl_line)?;
            project.states.push(state);
        }
        Some(TypeAnnotation::Codec) => {
            let ty = parse_type_info(decl.type_definition(), path, decl_line)?;
            if project
                .exported_types
                .insert(type_name.clone(), (path.to_path_buf(), ty.clone()))
                .is_some()
            {
                return Err(CliError::Validation {
                    path: path.to_path_buf(),
                    message: format!("duplicate export type '{type_name}' at line {decl_line}"),
                });
            }
            project.codecs.push(CodecDef {
                type_name,
                ty,
                source_path: path.to_path_buf(),
            });
        }
        None => {
            // Plain `export type` may be referenced by a Net contract or Codec.
            // Ignore unannotated types that use unsupported constructs (e.g. callbacks/typeof)
            // unless actually referenced later.
            if let Ok(ty) = parse_type_info(decl.type_definition(), path, decl_line)
                && project
                    .exported_types
                    .insert(type_name.clone(), (path.to_path_buf(), ty))
                    .is_some()
            {
                return Err(CliError::Validation {
                    path: path.to_path_buf(),
                    message: format!("duplicate export type '{type_name}' at line {decl_line}"),
                });
            }
        }
    }

    Ok(())
}

fn parse_net_contract(
    type_name: &str,
    folder_name: Option<String>,
    type_info: &TypeInfo,
    path: &Path,
    decl_line: usize,
) -> Result<NetContractDef, CliError> {
    let TypeInfo::Table { fields, .. } = type_info else {
        return Err(CliError::Validation {
            path: path.to_path_buf(),
            message: format!(
                "@truss net export type '{type_name}' at line {decl_line} must be a table type"
            ),
        });
    };

    let mut endpoints = Vec::new();
    for pair in fields.pairs() {
        let field = pair.value();
        let line = field_line(field);
        let field_name = match field.key() {
            TypeFieldKey::Name(tok) => tok.token().to_string(),
            TypeFieldKey::IndexSignature { .. } => {
                return Err(CliError::Validation {
                    path: path.to_path_buf(),
                    message: format!(
                        "@truss net '{type_name}' at line {line} cannot use index signatures"
                    ),
                });
            }
            _ => {
                return Err(CliError::Validation {
                    path: path.to_path_buf(),
                    message: format!(
                        "unsupported field key in @truss net '{type_name}' at line {line}"
                    ),
                });
            }
        };

        let comments = collect_field_comments(field, pair.punctuation());
        let directives = extract_truss_directives(&comments);
        if directives.len() != 1 {
            return Err(CliError::Annotation {
                path: path.to_path_buf(),
                line,
                message: format!(
                    "endpoint '{field_name}' in @truss net '{type_name}' requires exactly one @truss c2s|s2c|rpc annotation"
                ),
            });
        }

        let ann = parse_endpoint_annotation(&directives[0].1, path, directives[0].0)?;
        let (request, response) = match &ann.kind {
            EndpointKind::Rpc { .. } => {
                parse_rpc_signature(field.value(), &field_name, path, line)?
            }
            EndpointKind::C2s { .. } | EndpointKind::S2c { .. } => {
                (parse_type_info(field.value(), path, line)?, None)
            }
        };

        endpoints.push(EndpointDef {
            field_name,
            wire_name: ann.wire_name,
            kind: ann.kind,
            codec: ann.codec,
            request,
            response,
            line,
        });
    }

    if endpoints.is_empty() {
        return Err(CliError::Validation {
            path: path.to_path_buf(),
            message: format!("@truss net '{type_name}' must declare at least one endpoint"),
        });
    }

    Ok(NetContractDef {
        type_name: type_name.to_string(),
        folder_name,
        endpoints,
        source_path: path.to_path_buf(),
    })
}

fn parse_rpc_signature(
    type_info: &TypeInfo,
    field_name: &str,
    path: &Path,
    line: usize,
) -> Result<(TypeExpr, Option<TypeExpr>), CliError> {
    let TypeInfo::Callback {
        arguments,
        return_type,
        ..
    } = type_info
    else {
        return Err(CliError::Validation {
            path: path.to_path_buf(),
            message: format!(
                "rpc endpoint '{field_name}' at line {line} must have a function type `(Req) -> Res`"
            ),
        });
    };

    let req = if arguments.is_empty() {
        TypeExpr::Void
    } else if arguments.len() == 1 {
        let arg = arguments.iter().next().expect("len == 1");
        parse_type_info(arg.type_info(), path, line)?
    } else {
        return Err(CliError::Validation {
            path: path.to_path_buf(),
            message: format!(
                "rpc endpoint '{field_name}' at line {line} accepts at most 1 request argument"
            ),
        });
    };

    let res = parse_type_info(return_type, path, line)?;
    Ok((req, Some(res)))
}

fn parse_state_def(
    type_name: &str,
    prefix: String,
    type_info: &TypeInfo,
    path: &Path,
    decl_line: usize,
) -> Result<StateDef, CliError> {
    let TypeInfo::Table { fields, .. } = type_info else {
        return Err(CliError::Validation {
            path: path.to_path_buf(),
            message: format!(
                "@truss state export type '{type_name}' at line {decl_line} must be a table type"
            ),
        });
    };

    let mut state_fields = Vec::new();
    for pair in fields.pairs() {
        let field = pair.value();
        let line = field_line(field);
        let name = match field.key() {
            TypeFieldKey::Name(tok) => tok.token().to_string(),
            _ => {
                return Err(CliError::Validation {
                    path: path.to_path_buf(),
                    message: format!(
                        "@truss state '{type_name}' at line {line} requires named fields"
                    ),
                });
            }
        };

        let comments = collect_field_comments(field, pair.punctuation());
        let directives = extract_truss_directives(&comments);
        if directives.len() > 1 {
            return Err(CliError::Annotation {
                path: path.to_path_buf(),
                line,
                message: format!("multiple @truss annotations on state field '{name}'"),
            });
        }

        let base_ty = parse_type_info(field.value(), path, line)?;
        let kind = if let Some((ann_line, dir)) = directives.first() {
            let parsed = parse_state_field_hint(dir, path, *ann_line)?;
            validate_state_field_type(&name, &base_ty, &parsed, path, line)?;
            parsed
        } else {
            default_state_field_kind(&name, &base_ty, path, line)?
        };

        state_fields.push(StateFieldDef { name, kind, line });
    }

    if state_fields.is_empty() {
        return Err(CliError::Validation {
            path: path.to_path_buf(),
            message: format!("@truss state '{type_name}' must declare at least one field"),
        });
    }

    Ok(StateDef {
        type_name: type_name.to_string(),
        prefix,
        fields: state_fields,
        source_path: path.to_path_buf(),
    })
}

fn default_state_field_kind(
    name: &str,
    ty: &TypeExpr,
    path: &Path,
    line: usize,
) -> Result<StateFieldKind, CliError> {
    match ty {
        TypeExpr::Bool => Ok(StateFieldKind::Bool { default: None }),
        TypeExpr::Number => Ok(StateFieldKind::Number { default: None }),
        TypeExpr::String => Ok(StateFieldKind::String {
            max_bytes: 50,
            default: None,
        }),
        TypeExpr::Vector3 => Ok(StateFieldKind::Vec3),
        TypeExpr::CFrame => Ok(StateFieldKind::CFrame),
        TypeExpr::Buffer => Err(CliError::Validation {
            path: path.to_path_buf(),
            message: format!(
                "state field '{name}' at line {line} cannot use 'buffer' (unsupported by Roblox Attributes)"
            ),
        }),
        _ => Err(CliError::Validation {
            path: path.to_path_buf(),
            message: format!(
                "state field '{name}' at line {line} has unsupported type (allowed: boolean, number, string, Vector3, CFrame)"
            ),
        }),
    }
}

fn validate_state_field_type(
    name: &str,
    ty: &TypeExpr,
    kind: &StateFieldKind,
    path: &Path,
    line: usize,
) -> Result<(), CliError> {
    let ok = matches!(
        (ty, kind),
        (TypeExpr::Bool, StateFieldKind::Bool { .. })
            | (
                TypeExpr::Number,
                StateFieldKind::Uint { .. }
                    | StateFieldKind::Int { .. }
                    | StateFieldKind::Fixed { .. }
                    | StateFieldKind::Number { .. }
            )
            | (TypeExpr::String, StateFieldKind::String { .. })
            | (TypeExpr::Vector3, StateFieldKind::Vec3)
            | (TypeExpr::CFrame, StateFieldKind::CFrame)
    );
    if !ok {
        return Err(CliError::Validation {
            path: path.to_path_buf(),
            message: format!(
                "state field '{name}' at line {line} annotation does not match its Luau type"
            ),
        });
    }
    Ok(())
}

fn parse_type_info(type_info: &TypeInfo, path: &Path, line: usize) -> Result<TypeExpr, CliError> {
    match type_info {
        TypeInfo::Basic(tok) => {
            let name = tok.token().to_string();
            match name.as_str() {
                "nil" => Ok(TypeExpr::Void),
                "boolean" => Ok(TypeExpr::Bool),
                "number" => Ok(TypeExpr::Number),
                "string" => Ok(TypeExpr::String),
                "Vector3" => Ok(TypeExpr::Vector3),
                "CFrame" => Ok(TypeExpr::CFrame),
                "buffer" => Ok(TypeExpr::Buffer),
                "Instance" => Ok(TypeExpr::Instance),
                "any" | "unknown" => Err(CliError::Validation {
                    path: path.to_path_buf(),
                    message: format!("forbidden untyped '{name}' at line {line}"),
                }),
                other => Ok(TypeExpr::Named(other.to_string())),
            }
        }
        TypeInfo::String(tok) => {
            let raw = tok.token().to_string();
            let unquoted = unquote_luau_string(&raw);
            Ok(TypeExpr::LiteralString(unquoted))
        }
        TypeInfo::Boolean(tok) => Ok(TypeExpr::LiteralBool(tok.token().to_string() == "true")),
        TypeInfo::Optional { base, .. } => Ok(TypeExpr::Optional(Box::new(parse_type_info(
            base, path, line,
        )?))),
        TypeInfo::Array { type_info, .. } => Ok(TypeExpr::Array(Box::new(parse_type_info(
            type_info, path, line,
        )?))),
        TypeInfo::Tuple { types, .. } => {
            if types.is_empty() {
                Ok(TypeExpr::Void)
            } else if types.len() == 1 {
                let first = types.iter().next().expect("len == 1");
                parse_type_info(first, path, line)
            } else {
                Err(CliError::Validation {
                    path: path.to_path_buf(),
                    message: format!("multi-value tuple types are not supported at line {line}"),
                })
            }
        }
        TypeInfo::Union(union) => {
            let mut members = Vec::new();
            let mut optional = false;
            for item in union.types() {
                let parsed = parse_type_info(item, path, line)?;
                if matches!(parsed, TypeExpr::Void) {
                    optional = true;
                } else {
                    members.push(parsed);
                }
            }
            if members.is_empty() {
                return Ok(TypeExpr::Void);
            }
            let base = if members.len() == 1 {
                members.remove(0)
            } else {
                TypeExpr::Union(members)
            };
            if optional {
                Ok(TypeExpr::Optional(Box::new(base)))
            } else {
                Ok(base)
            }
        }
        TypeInfo::Table { fields, .. } => parse_table_type(fields, path, line),
        _ => Err(CliError::Validation {
            path: path.to_path_buf(),
            message: format!("unsupported Luau type construct at line {line}"),
        }),
    }
}

fn parse_table_type(
    fields: &full_moon::ast::punctuated::Punctuated<TypeField>,
    path: &Path,
    line: usize,
) -> Result<TypeExpr, CliError> {
    // Check for `{ [K]: V }` map or `{ [number]: T }` array indexer.
    if fields.len() == 1 {
        let first = fields.iter().next().expect("len == 1");
        if let TypeFieldKey::IndexSignature { inner, .. } = first.key() {
            let key_ty = parse_type_info(inner, path, line)?;
            let val_ty = parse_type_info(first.value(), path, line)?;
            if matches!(key_ty, TypeExpr::Number) {
                return Ok(TypeExpr::Array(Box::new(val_ty)));
            }
            return Ok(TypeExpr::Map {
                key: Box::new(key_ty),
                value: Box::new(val_ty),
            });
        }
    }

    let mut struct_fields = Vec::new();
    for pair in fields.pairs() {
        let field = pair.value();
        let f_line = field_line(field);
        let name = match field.key() {
            TypeFieldKey::Name(tok) => tok.token().to_string(),
            TypeFieldKey::IndexSignature { .. } => {
                return Err(CliError::Validation {
                    path: path.to_path_buf(),
                    message: format!(
                        "cannot mix index signatures and named fields in struct at line {f_line}"
                    ),
                });
            }
            _ => {
                return Err(CliError::Validation {
                    path: path.to_path_buf(),
                    message: format!("unsupported table key at line {f_line}"),
                });
            }
        };

        let comments = collect_field_comments(field, pair.punctuation());
        let directives = extract_truss_directives(&comments);
        if directives.len() > 1 {
            return Err(CliError::Annotation {
                path: path.to_path_buf(),
                line: f_line,
                message: format!("multiple @truss hints on field '{name}'"),
            });
        }

        let hint = match directives.first() {
            Some((ann_line, dir)) => Some(parse_field_hint(dir, path, *ann_line)?),
            None => None,
        };
        let ty = parse_type_info(field.value(), path, f_line)?;

        struct_fields.push(StructField {
            name,
            ty,
            hint,
            line: f_line,
        });
    }

    Ok(TypeExpr::Struct(struct_fields))
}

fn collect_header_comments(source: &str) -> Vec<(usize, String)> {
    let mut out = Vec::new();
    for (idx, line) in source.lines().enumerate() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if trimmed.starts_with("--") {
            out.push((idx + 1, trimmed.to_string()));
        } else {
            break;
        }
    }
    out
}

fn collect_leading_comments(token: &TokenReference) -> Vec<(usize, String)> {
    let mut out = Vec::new();
    for trivia in token.leading_trivia() {
        if matches!(
            trivia.token_type(),
            TokenType::SingleLineComment { .. } | TokenType::MultiLineComment { .. }
        ) {
            out.push((trivia.start_position().line(), trivia.to_string()));
        }
    }
    out
}

fn collect_trailing_comments(token: &TokenReference) -> Vec<(usize, String)> {
    let mut out = Vec::new();
    for trivia in token.trailing_trivia() {
        if matches!(
            trivia.token_type(),
            TokenType::SingleLineComment { .. } | TokenType::MultiLineComment { .. }
        ) {
            out.push((trivia.start_position().line(), trivia.to_string()));
        }
    }
    out
}

fn collect_field_comments(
    field: &TypeField,
    punctuation: Option<&TokenReference>,
) -> Vec<(usize, String)> {
    let mut out = Vec::new();
    if let Some(first) = field.tokens().next() {
        out.extend(collect_leading_comments(first));
    }
    if let Some(punct) = punctuation {
        out.extend(collect_trailing_comments(punct));
    } else if let Some(last) = field.tokens().last() {
        out.extend(collect_trailing_comments(last));
    }
    out
}

fn token_line(token: &TokenReference) -> usize {
    token
        .start_position()
        .map_or(1, full_moon::tokenizer::Position::line)
}

fn field_line(field: &TypeField) -> usize {
    field.tokens().next().map_or(1, token_line)
}

fn compute_relative_require(root: &Path, file: &Path) -> String {
    let rel = file.strip_prefix(root).unwrap_or(file);
    let mut parts: Vec<String> = rel
        .components()
        .map(|c| c.as_os_str().to_string_lossy().into_owned())
        .collect();
    if let Some(last) = parts.last_mut()
        && let Some(stem) = last.strip_suffix(".luau")
    {
        *last = stem.to_string();
    }
    if parts.last().map(String::as_str) == Some("init") && parts.len() > 1 {
        parts.pop();
    }
    format!("./{}", parts.join("/"))
}

fn unquote_luau_string(raw: &str) -> String {
    if raw.len() >= 2
        && ((raw.starts_with('"') && raw.ends_with('"'))
            || (raw.starts_with('\'') && raw.ends_with('\'')))
    {
        raw[1..raw.len() - 1].to_string()
    } else {
        raw.to_string()
    }
}
