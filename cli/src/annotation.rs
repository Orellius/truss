//! Strict parser for `-- @truss ...` Luau comment annotations.

use std::path::Path;

use crate::error::CliError;
use crate::model::{EndpointKind, FieldHint, RateSpec, StateFieldKind, WireCodec};

/// Type-level `-- @truss` annotation attached to an `export type` declaration.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TypeAnnotation {
    Net { folder_name: Option<String> },
    Codec,
    State { prefix: String },
}

/// Parsed endpoint annotation on a field of a `-- @truss net` table type.
#[derive(Debug, Clone, PartialEq)]
pub struct EndpointAnnotation {
    pub kind: EndpointKind,
    pub codec: WireCodec,
    pub wire_name: Option<String>,
}

/// Parsed module-level `-- @truss service` annotation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServiceAnnotation {
    pub name: String,
    pub factory: String,
    pub deps: Vec<String>,
    pub order: i32,
}

/// Extract trimmed `@truss ...` payloads from comment strings.
pub fn extract_truss_directives(comments: &[(usize, String)]) -> Vec<(usize, String)> {
    let mut out = Vec::new();
    for (line, raw) in comments {
        let trimmed = raw.trim();
        let body = trimmed.strip_prefix("--").unwrap_or(trimmed).trim();
        if let Some(rest) = body.strip_prefix("@truss") {
            let directive = rest.trim();
            if !directive.is_empty() {
                out.push((*line, directive.to_string()));
            }
        }
    }
    out
}

/// Parse a type-level annotation (`net`, `codec`, or `state`).
pub fn parse_type_annotation(
    directive: &str,
    path: &Path,
    line: usize,
) -> Result<TypeAnnotation, CliError> {
    let mut tokens = split_tokens(directive);
    if tokens.is_empty() {
        return Err(ann_err(path, line, "empty @truss directive"));
    }
    let head = tokens.remove(0);
    match head.as_str() {
        "net" => {
            let mut folder_name = None;
            for tok in tokens {
                let (k, v) = split_kv(&tok, path, line)?;
                match k {
                    "name" => {
                        let unquoted = strip_quotes(v);
                        validate_non_empty(unquoted, "name", path, line)?;
                        folder_name = Some(unquoted.to_string());
                    }
                    other => {
                        return Err(ann_err(
                            path,
                            line,
                            &format!("unknown @truss net option '{other}'"),
                        ));
                    }
                }
            }
            Ok(TypeAnnotation::Net { folder_name })
        }
        "codec" => {
            if !tokens.is_empty() {
                return Err(ann_err(
                    path,
                    line,
                    &format!("unexpected @truss codec option '{}'", tokens[0]),
                ));
            }
            Ok(TypeAnnotation::Codec)
        }
        "state" => {
            let mut prefix = String::from("s_");
            for tok in tokens {
                let (k, v) = split_kv(&tok, path, line)?;
                match k {
                    "prefix" => {
                        prefix = strip_quotes(v).to_string();
                    }
                    other => {
                        return Err(ann_err(
                            path,
                            line,
                            &format!("unknown @truss state option '{other}'"),
                        ));
                    }
                }
            }
            Ok(TypeAnnotation::State { prefix })
        }
        other => Err(ann_err(
            path,
            line,
            &format!("unknown type-level @truss directive '{other}'"),
        )),
    }
}

/// Parse a module-level `-- @truss service <name> ...` directive.
pub fn parse_service_annotation(
    directive: &str,
    path: &Path,
    line: usize,
) -> Result<Option<ServiceAnnotation>, CliError> {
    let mut tokens = split_tokens(directive);
    if tokens.first().map(String::as_str) != Some("service") {
        return Ok(None);
    }
    tokens.remove(0);
    if tokens.is_empty() {
        return Err(ann_err(
            path,
            line,
            "@truss service requires a service name",
        ));
    }
    let name = strip_quotes(&tokens.remove(0)).to_string();
    validate_ident(&name, "service name", path, line)?;

    let mut factory = String::from("create");
    let mut deps = Vec::new();
    let mut order = 0i32;

    for tok in tokens {
        let (k, v) = split_kv(&tok, path, line)?;
        match k {
            "factory" => {
                let val = strip_quotes(v);
                validate_ident(val, "factory", path, line)?;
                factory = val.to_string();
            }
            "deps" => {
                for dep in strip_quotes(v).split(',').filter(|s| !s.trim().is_empty()) {
                    let trimmed = dep.trim();
                    validate_ident(trimmed, "dep", path, line)?;
                    deps.push(trimmed.to_string());
                }
            }
            "order" => {
                order = v.parse::<i32>().map_err(|_| {
                    ann_err(path, line, &format!("invalid integer for order: '{v}'"))
                })?;
            }
            other => {
                return Err(ann_err(
                    path,
                    line,
                    &format!("unknown @truss service option '{other}'"),
                ));
            }
        }
    }

    Ok(Some(ServiceAnnotation {
        name,
        factory,
        deps,
        order,
    }))
}

/// Parse an endpoint-level annotation (`c2s`, `s2c`, or `rpc`).
#[expect(
    clippy::too_many_lines,
    reason = "single flat parser for all endpoint directive options"
)]
pub fn parse_endpoint_annotation(
    directive: &str,
    path: &Path,
    line: usize,
) -> Result<EndpointAnnotation, CliError> {
    let mut tokens = split_tokens(directive);
    if tokens.is_empty() {
        return Err(ann_err(path, line, "empty endpoint @truss directive"));
    }
    let head = tokens.remove(0);
    let mut rate: Option<RateSpec> = None;
    let mut unreliable = false;
    let mut max_bytes: Option<u32> = None;
    let mut ordered = false;
    let mut in_flight = false;
    let mut timeout: Option<f64> = None;
    let mut codec = WireCodec::Schema;
    let mut wire_name: Option<String> = None;

    for tok in tokens {
        match tok.as_str() {
            "unreliable" => unreliable = true,
            "ordered" => ordered = true,
            "inFlight" => in_flight = true,
            _ => {
                let (k, v) = split_kv(&tok, path, line)?;
                match k {
                    "rate" => rate = Some(parse_rate(v, path, line)?),
                    "maxBytes" => {
                        let parsed = v
                            .parse::<u32>()
                            .map_err(|_| ann_err(path, line, &format!("invalid maxBytes '{v}'")))?;
                        max_bytes = Some(parsed);
                    }
                    "timeout" => {
                        let parsed = parse_finite_f64(v, "timeout", path, line)?;
                        if parsed <= 0.0 {
                            return Err(ann_err(path, line, "timeout must be > 0"));
                        }
                        timeout = Some(parsed);
                    }
                    "codec" => match strip_quotes(v) {
                        "buffer" => codec = WireCodec::Buffer,
                        "schema" => codec = WireCodec::Schema,
                        other => {
                            return Err(ann_err(
                                path,
                                line,
                                &format!(
                                    "unsupported codec '{other}' (expected 'buffer' or 'schema')"
                                ),
                            ));
                        }
                    },
                    "name" => {
                        let val = strip_quotes(v);
                        validate_non_empty(val, "name", path, line)?;
                        wire_name = Some(val.to_string());
                    }
                    other => {
                        return Err(ann_err(
                            path,
                            line,
                            &format!("unknown endpoint option '{other}'"),
                        ));
                    }
                }
            }
        }
    }

    if let Some(bytes) = max_bytes
        && (!unreliable || bytes > 900)
    {
        return Err(ann_err(
            path,
            line,
            "maxBytes requires 'unreliable' and must be <= 900",
        ));
    }

    let kind = match head.as_str() {
        "c2s" => {
            if timeout.is_some() {
                return Err(ann_err(
                    path,
                    line,
                    "timeout is only valid on rpc endpoints",
                ));
            }
            let rate = rate.ok_or_else(|| {
                ann_err(
                    path,
                    line,
                    "c2s endpoint requires rate=<burst>/<perSec> or rate=unlimited",
                )
            })?;
            EndpointKind::C2s {
                rate,
                unreliable,
                max_bytes,
                ordered,
                in_flight,
            }
        }
        "s2c" => {
            if rate.is_some() || in_flight || timeout.is_some() {
                return Err(ann_err(
                    path,
                    line,
                    "s2c endpoint does not accept rate, inFlight, or timeout",
                ));
            }
            EndpointKind::S2c {
                unreliable,
                max_bytes,
                ordered,
            }
        }
        "rpc" => {
            if unreliable || ordered || max_bytes.is_some() {
                return Err(ann_err(
                    path,
                    line,
                    "rpc endpoint does not support unreliable, ordered, or maxBytes",
                ));
            }
            let rate = rate.ok_or_else(|| {
                ann_err(
                    path,
                    line,
                    "rpc endpoint requires rate=<burst>/<perSec> or rate=unlimited",
                )
            })?;
            EndpointKind::Rpc {
                rate,
                timeout,
                in_flight,
            }
        }
        other => {
            return Err(ann_err(
                path,
                line,
                &format!("unknown endpoint kind '{other}' (expected c2s, s2c, or rpc)"),
            ));
        }
    };

    Ok(EndpointAnnotation {
        kind,
        codec,
        wire_name,
    })
}

/// Parse a field-level hint for `Schema` / `buffer` codec fields.
pub fn parse_field_hint(directive: &str, path: &Path, line: usize) -> Result<FieldHint, CliError> {
    let trimmed = directive.trim();
    let (name, args) = split_call_syntax(trimmed, path, line)?;

    match name {
        "key" => {
            expect_no_args(name, &args, path, line)?;
            Ok(FieldHint::Key)
        }
        "u8" => {
            expect_no_args(name, &args, path, line)?;
            Ok(FieldHint::U8)
        }
        "u16" => {
            expect_no_args(name, &args, path, line)?;
            Ok(FieldHint::U16)
        }
        "u32" => {
            expect_no_args(name, &args, path, line)?;
            Ok(FieldHint::U32)
        }
        "i32" => {
            expect_no_args(name, &args, path, line)?;
            Ok(FieldHint::I32)
        }
        "f32" => {
            expect_no_args(name, &args, path, line)?;
            Ok(FieldHint::F32)
        }
        "f64" => {
            expect_no_args(name, &args, path, line)?;
            Ok(FieldHint::F64)
        }
        "int" => parse_int_hint(&args, path, line),
        "number" => parse_number_hint(&args, path, line),
        "string" => parse_string_hint(&args, path, line),
        "vec3" => parse_vec3_hint(&args, path, line),
        "cframe" => parse_cframe_hint(&args, path, line),
        "buffer" => parse_buffer_hint(&args, path, line),
        "instance" => parse_instance_hint(&args, path, line),
        "array" => {
            parse_seq_hint(&args, path, line).map(|(min, max)| FieldHint::Array { min, max })
        }
        "map" => parse_seq_hint(&args, path, line).map(|(min, max)| FieldHint::Map { min, max }),
        other => Err(ann_err(
            path,
            line,
            &format!("unknown field hint '@truss {other}'"),
        )),
    }
}

/// Parse a field-level `-- @truss ...` directive inside a `-- @truss state` type.
#[expect(
    clippy::too_many_lines,
    reason = "flat dispatch over State field descriptor variants"
)]
pub fn parse_state_field_hint(
    directive: &str,
    path: &Path,
    line: usize,
) -> Result<StateFieldKind, CliError> {
    let (name, args) = split_call_syntax(directive.trim(), path, line)?;
    match name {
        "bool" => {
            let mut default = None;
            for arg in args {
                if let Some((k, v)) = arg.split_once('=') {
                    if k.trim() != "default" {
                        return Err(ann_err(path, line, &format!("unknown bool option '{k}'")));
                    }
                    default = Some(parse_bool(v.trim(), path, line)?);
                } else {
                    default = Some(parse_bool(&arg, path, line)?);
                }
            }
            Ok(StateFieldKind::Bool { default })
        }
        "uint" => {
            if args.is_empty() || args.len() > 2 {
                return Err(ann_err(path, line, "uint expects (bits[, default])"));
            }
            let bits = parse_bits(&args[0], 1, path, line)?;
            let default = if args.len() == 2 {
                Some(args[1].parse::<u32>().map_err(|_| {
                    ann_err(path, line, &format!("invalid uint default '{}'", args[1]))
                })?)
            } else {
                None
            };
            Ok(StateFieldKind::Uint { bits, default })
        }
        "int" => {
            if args.is_empty() || args.len() > 2 {
                return Err(ann_err(path, line, "int expects (bits[, default])"));
            }
            let bits = parse_bits(&args[0], 2, path, line)?;
            let default = if args.len() == 2 {
                Some(args[1].parse::<i64>().map_err(|_| {
                    ann_err(path, line, &format!("invalid int default '{}'", args[1]))
                })?)
            } else {
                None
            };
            Ok(StateFieldKind::Int { bits, default })
        }
        "fixed" => {
            if args.len() < 2 || args.len() > 3 {
                return Err(ann_err(
                    path,
                    line,
                    "fixed expects (bits, scale[, default])",
                ));
            }
            let bits = parse_bits(&args[0], 2, path, line)?;
            let scale = parse_finite_f64(&args[1], "scale", path, line)?;
            if scale <= 0.0 {
                return Err(ann_err(path, line, "fixed scale must be > 0"));
            }
            let default = if args.len() == 3 {
                Some(parse_finite_f64(&args[2], "default", path, line)?)
            } else {
                None
            };
            Ok(StateFieldKind::Fixed {
                bits,
                scale,
                default,
            })
        }
        "number" => {
            let mut default = None;
            for arg in args {
                let raw = arg.split_once('=').map_or(arg.as_str(), |(k, v)| {
                    if k.trim() == "default" { v.trim() } else { "" }
                });
                if raw.is_empty() {
                    return Err(ann_err(
                        path,
                        line,
                        &format!("unknown number option '{arg}'"),
                    ));
                }
                default = Some(parse_finite_f64(raw, "default", path, line)?);
            }
            Ok(StateFieldKind::Number { default })
        }
        "string" => {
            let mut max_bytes = 50u8;
            let mut default = None;
            for arg in args {
                if let Some((k, v)) = arg.split_once('=') {
                    match k.trim() {
                        "max" | "maxBytes" => {
                            max_bytes = parse_state_max_bytes(v.trim(), path, line)?;
                        }
                        "default" => {
                            default = Some(strip_quotes(v.trim()).to_string());
                        }
                        other => {
                            return Err(ann_err(
                                path,
                                line,
                                &format!("unknown state string option '{other}'"),
                            ));
                        }
                    }
                } else {
                    max_bytes = parse_state_max_bytes(&arg, path, line)?;
                }
            }
            Ok(StateFieldKind::String { max_bytes, default })
        }
        other => Err(ann_err(
            path,
            line,
            &format!("unknown state field annotation '@truss {other}'"),
        )),
    }
}

fn parse_int_hint(args: &[String], path: &Path, line: usize) -> Result<FieldHint, CliError> {
    match args.len() {
        0 => Ok(FieldHint::Int {
            min: None,
            max: None,
        }),
        1 => {
            let (min, max) = if let Some((k, v)) = args[0].split_once('=') {
                let val = v
                    .trim()
                    .parse::<i64>()
                    .map_err(|_| ann_err(path, line, &format!("invalid int bound '{v}'")))?;
                match k.trim() {
                    "min" => (Some(val), None),
                    "max" => (None, Some(val)),
                    other => {
                        return Err(ann_err(
                            path,
                            line,
                            &format!("unknown int option '{other}'"),
                        ));
                    }
                }
            } else {
                let val = args[0]
                    .parse::<i64>()
                    .map_err(|_| ann_err(path, line, &format!("invalid int min '{}'", args[0])))?;
                (Some(val), None)
            };
            Ok(FieldHint::Int { min, max })
        }
        2 => {
            let min = parse_opt_i64(&args[0], "min", path, line)?;
            let max = parse_opt_i64(&args[1], "max", path, line)?;
            if let (Some(lo), Some(hi)) = (min, max)
                && lo > hi
            {
                return Err(ann_err(path, line, "int min must be <= max"));
            }
            Ok(FieldHint::Int { min, max })
        }
        _ => Err(ann_err(
            path,
            line,
            "int accepts at most 2 arguments (min, max)",
        )),
    }
}

fn parse_number_hint(args: &[String], path: &Path, line: usize) -> Result<FieldHint, CliError> {
    let mut min = None;
    let mut max = None;
    for arg in args {
        let (k, v) = split_kv(arg, path, line)?;
        match k {
            "min" => min = Some(parse_finite_f64(v, "min", path, line)?),
            "max" => max = Some(parse_finite_f64(v, "max", path, line)?),
            other => {
                return Err(ann_err(
                    path,
                    line,
                    &format!("unknown number option '{other}'"),
                ));
            }
        }
    }
    if let (Some(lo), Some(hi)) = (min, max)
        && lo > hi
    {
        return Err(ann_err(path, line, "number min must be <= max"));
    }
    Ok(FieldHint::Number { min, max })
}

fn parse_string_hint(args: &[String], path: &Path, line: usize) -> Result<FieldHint, CliError> {
    let mut min = None;
    let mut max = None;
    let mut raw_bytes = false;
    for arg in args {
        if arg == "rawBytes" {
            raw_bytes = true;
            continue;
        }
        let (k, v) = split_kv(arg, path, line)?;
        match k {
            "min" => {
                min = Some(
                    v.parse::<u32>()
                        .map_err(|_| ann_err(path, line, &format!("invalid string min '{v}'")))?,
                );
            }
            "max" => {
                max = Some(
                    v.parse::<u32>()
                        .map_err(|_| ann_err(path, line, &format!("invalid string max '{v}'")))?,
                );
            }
            "rawBytes" => raw_bytes = parse_bool(v, path, line)?,
            other => {
                return Err(ann_err(
                    path,
                    line,
                    &format!("unknown string option '{other}'"),
                ));
            }
        }
    }
    if let (Some(lo), Some(hi)) = (min, max)
        && lo > hi
    {
        return Err(ann_err(path, line, "string min must be <= max"));
    }
    Ok(FieldHint::String {
        min,
        max,
        raw_bytes,
    })
}

fn parse_vec3_hint(args: &[String], path: &Path, line: usize) -> Result<FieldHint, CliError> {
    let mut max_magnitude = None;
    for arg in args {
        let (k, v) = split_kv(arg, path, line)?;
        if k == "maxMagnitude" {
            let val = parse_finite_f64(v, "maxMagnitude", path, line)?;
            if val < 0.0 {
                return Err(ann_err(path, line, "maxMagnitude must be >= 0"));
            }
            max_magnitude = Some(val);
        } else {
            return Err(ann_err(path, line, &format!("unknown vec3 option '{k}'")));
        }
    }
    Ok(FieldHint::Vec3 { max_magnitude })
}

fn parse_cframe_hint(args: &[String], path: &Path, line: usize) -> Result<FieldHint, CliError> {
    let mut max_position = None;
    for arg in args {
        let (k, v) = split_kv(arg, path, line)?;
        if k == "maxPosition" {
            let val = parse_finite_f64(v, "maxPosition", path, line)?;
            if val < 0.0 {
                return Err(ann_err(path, line, "maxPosition must be >= 0"));
            }
            max_position = Some(val);
        } else {
            return Err(ann_err(path, line, &format!("unknown cframe option '{k}'")));
        }
    }
    Ok(FieldHint::CFrame { max_position })
}

fn parse_buffer_hint(args: &[String], path: &Path, line: usize) -> Result<FieldHint, CliError> {
    let (min, max) = parse_seq_hint(args, path, line)?;
    Ok(FieldHint::Buffer { min, max })
}

fn parse_instance_hint(args: &[String], path: &Path, line: usize) -> Result<FieldHint, CliError> {
    if args.len() != 1 {
        return Err(ann_err(
            path,
            line,
            "instance requires exactly 1 argument (ClassName)",
        ));
    }
    let class_name = strip_quotes(&args[0]);
    validate_ident(class_name, "Instance className", path, line)?;
    Ok(FieldHint::Instance {
        class_name: class_name.to_string(),
    })
}

fn parse_seq_hint(
    args: &[String],
    path: &Path,
    line: usize,
) -> Result<(Option<u32>, Option<u32>), CliError> {
    let mut min = None;
    let mut max = None;
    for arg in args {
        let (k, v) = split_kv(arg, path, line)?;
        match k {
            "min" => {
                min = Some(
                    v.parse::<u32>()
                        .map_err(|_| ann_err(path, line, &format!("invalid min '{v}'")))?,
                );
            }
            "max" => {
                max = Some(
                    v.parse::<u32>()
                        .map_err(|_| ann_err(path, line, &format!("invalid max '{v}'")))?,
                );
            }
            other => return Err(ann_err(path, line, &format!("unknown option '{other}'"))),
        }
    }
    if let (Some(lo), Some(hi)) = (min, max)
        && lo > hi
    {
        return Err(ann_err(path, line, "min must be <= max"));
    }
    Ok((min, max))
}

fn parse_rate(raw: &str, path: &Path, line: usize) -> Result<RateSpec, CliError> {
    if raw.eq_ignore_ascii_case("unlimited") {
        return Ok(RateSpec::Unlimited);
    }
    let (burst_s, per_sec_s) = raw.split_once('/').ok_or_else(|| {
        ann_err(
            path,
            line,
            &format!("invalid rate '{raw}' (expected <burst>/<perSec> or unlimited)"),
        )
    })?;
    let burst = parse_finite_f64(burst_s, "rate burst", path, line)?;
    let per_sec = parse_finite_f64(per_sec_s, "rate perSec", path, line)?;
    if burst < 0.0 || per_sec < 0.0 {
        return Err(ann_err(path, line, "rate burst and perSec must be >= 0"));
    }
    Ok(RateSpec::Bucket { burst, per_sec })
}

fn parse_bits(raw: &str, min_bits: u8, path: &Path, line: usize) -> Result<u8, CliError> {
    let bits = raw
        .parse::<u8>()
        .map_err(|_| ann_err(path, line, &format!("invalid bit width '{raw}'")))?;
    if bits < min_bits || bits > 32 {
        return Err(ann_err(
            path,
            line,
            &format!("bit width {bits} out of range {min_bits}..32"),
        ));
    }
    Ok(bits)
}

fn parse_state_max_bytes(raw: &str, path: &Path, line: usize) -> Result<u8, CliError> {
    let val = raw.parse::<u8>().map_err(|_| {
        ann_err(
            path,
            line,
            &format!("invalid state string maxBytes '{raw}'"),
        )
    })?;
    if val > 50 {
        return Err(ann_err(
            path,
            line,
            "State.string maxBytes cannot exceed 50 (Studio 0.751 limit)",
        ));
    }
    Ok(val)
}

fn parse_opt_i64(raw: &str, key: &str, path: &Path, line: usize) -> Result<Option<i64>, CliError> {
    let val_str = if let Some((k, v)) = raw.split_once('=') {
        if k.trim() != key {
            return Err(ann_err(
                path,
                line,
                &format!("expected '{key}=<int>', got '{raw}'"),
            ));
        }
        v.trim()
    } else {
        raw
    };
    if val_str == "_" || val_str == "nil" {
        return Ok(None);
    }
    let parsed = val_str
        .parse::<i64>()
        .map_err(|_| ann_err(path, line, &format!("invalid integer '{val_str}'")))?;
    Ok(Some(parsed))
}

fn parse_finite_f64(raw: &str, label: &str, path: &Path, line: usize) -> Result<f64, CliError> {
    let val = raw
        .parse::<f64>()
        .map_err(|_| ann_err(path, line, &format!("invalid number for {label}: '{raw}'")))?;
    if !val.is_finite() {
        return Err(ann_err(path, line, &format!("{label} must be finite")));
    }
    Ok(val)
}

fn parse_bool(raw: &str, path: &Path, line: usize) -> Result<bool, CliError> {
    match raw {
        "true" => Ok(true),
        "false" => Ok(false),
        other => Err(ann_err(
            path,
            line,
            &format!("expected boolean (true|false), got '{other}'"),
        )),
    }
}

fn split_call_syntax<'a>(
    input: &'a str,
    path: &Path,
    line: usize,
) -> Result<(&'a str, Vec<String>), CliError> {
    if let Some((head, rest)) = input.split_once('(') {
        let Some(inner) = rest.strip_suffix(')') else {
            return Err(ann_err(path, line, "missing closing ')' in annotation"));
        };
        let args = split_quote_aware(inner, ',');
        Ok((head.trim(), args))
    } else {
        let parts = split_tokens(input);
        if parts.is_empty() {
            return Err(ann_err(path, line, "empty annotation"));
        }
        let head = input
            .split_whitespace()
            .next()
            .expect("non-empty parts implies non-empty head");
        let args = parts[1..].to_vec();
        Ok((head, args))
    }
}

fn expect_no_args(name: &str, args: &[String], path: &Path, line: usize) -> Result<(), CliError> {
    if !args.is_empty() {
        return Err(ann_err(
            path,
            line,
            &format!("@truss {name} does not take arguments"),
        ));
    }
    Ok(())
}

fn split_tokens(input: &str) -> Vec<String> {
    let mut tokens = Vec::new();
    let mut current = String::new();
    let mut quote: Option<char> = None;

    for ch in input.chars() {
        if let Some(q) = quote {
            current.push(ch);
            if ch == q {
                quote = None;
            }
        } else if ch == '"' || ch == '\'' {
            quote = Some(ch);
            current.push(ch);
        } else if ch.is_whitespace() {
            if !current.is_empty() {
                tokens.push(std::mem::take(&mut current));
            }
        } else {
            current.push(ch);
        }
    }
    if !current.is_empty() {
        tokens.push(current);
    }
    tokens
}

fn split_quote_aware(input: &str, sep: char) -> Vec<String> {
    let mut out = Vec::new();
    let mut current = String::new();
    let mut quote: Option<char> = None;

    for ch in input.chars() {
        if let Some(q) = quote {
            current.push(ch);
            if ch == q {
                quote = None;
            }
        } else if ch == '"' || ch == '\'' {
            quote = Some(ch);
            current.push(ch);
        } else if ch == sep {
            let trimmed = current.trim();
            if !trimmed.is_empty() {
                out.push(trimmed.to_string());
            }
            current.clear();
        } else {
            current.push(ch);
        }
    }
    let trimmed = current.trim();
    if !trimmed.is_empty() {
        out.push(trimmed.to_string());
    }
    out
}

fn split_kv<'a>(token: &'a str, path: &Path, line: usize) -> Result<(&'a str, &'a str), CliError> {
    token
        .split_once('=')
        .map(|(k, v)| (k.trim(), v.trim()))
        .ok_or_else(|| {
            ann_err(
                path,
                line,
                &format!("expected key=value option, got '{token}'"),
            )
        })
}

fn strip_quotes(raw: &str) -> &str {
    raw.strip_prefix('"')
        .and_then(|s| s.strip_suffix('"'))
        .or_else(|| raw.strip_prefix('\'').and_then(|s| s.strip_suffix('\'')))
        .unwrap_or(raw)
}

fn validate_non_empty(val: &str, label: &str, path: &Path, line: usize) -> Result<(), CliError> {
    if val.is_empty() {
        return Err(ann_err(path, line, &format!("{label} cannot be empty")));
    }
    Ok(())
}

fn validate_ident(val: &str, label: &str, path: &Path, line: usize) -> Result<(), CliError> {
    let mut chars = val.chars();
    let valid = chars
        .next()
        .is_some_and(|c| c.is_ascii_alphabetic() || c == '_')
        && chars.all(|c| c.is_ascii_alphanumeric() || c == '_');
    if !valid {
        return Err(ann_err(
            path,
            line,
            &format!("{label} '{val}' must be a valid Luau identifier"),
        ));
    }
    Ok(())
}

fn ann_err(path: &Path, line: usize, message: &str) -> CliError {
    CliError::Annotation {
        path: path.to_path_buf(),
        line,
        message: message.to_string(),
    }
}
