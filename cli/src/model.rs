//! Domain IR models for parsed Luau types, contracts, state layouts, services, and audits.

use std::collections::BTreeMap;
use std::path::PathBuf;

/// Parsed rate limit specification for a `c2s` or `rpc` endpoint.
#[derive(Debug, Clone, PartialEq)]
pub enum RateSpec {
    /// Explicit token bucket (`burst`, `perSec`).
    Bucket { burst: f64, per_sec: f64 },
    /// Explicit `Net.UNLIMITED` sentinel.
    Unlimited,
}

/// Wire encoding mode for a `Net` endpoint payload.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum WireCodec {
    /// Standard Luau table/primitive `Schema`.
    #[default]
    Schema,
    /// Compact binary `buffer` codec via `Schema.codec`.
    Buffer,
}

/// Endpoint direction/kind in a `Net` contract.
#[derive(Debug, Clone, PartialEq)]
pub enum EndpointKind {
    C2s {
        rate: RateSpec,
        unreliable: bool,
        max_bytes: Option<u32>,
        ordered: bool,
        in_flight: bool,
    },
    S2c {
        unreliable: bool,
        max_bytes: Option<u32>,
        ordered: bool,
    },
    Rpc {
        rate: RateSpec,
        timeout: Option<f64>,
        in_flight: bool,
    },
}

/// A single endpoint declared inside a `-- @truss net` `export type`.
#[derive(Debug, Clone, PartialEq)]
pub struct EndpointDef {
    pub field_name: String,
    pub wire_name: Option<String>,
    pub kind: EndpointKind,
    pub codec: WireCodec,
    pub request: TypeExpr,
    pub response: Option<TypeExpr>,
    pub line: usize,
}

/// A parsed `-- @truss net` contract.
#[derive(Debug, Clone, PartialEq)]
pub struct NetContractDef {
    pub type_name: String,
    pub folder_name: Option<String>,
    pub endpoints: Vec<EndpointDef>,
    pub source_path: PathBuf,
}

/// A parsed `-- @truss codec` standalone binary codec declaration.
#[derive(Debug, Clone, PartialEq)]
pub struct CodecDef {
    pub type_name: String,
    pub ty: TypeExpr,
    pub source_path: PathBuf,
}

/// Bit-packed or direct field specification for `-- @truss state`.
#[derive(Debug, Clone, PartialEq)]
pub enum StateFieldKind {
    Bool {
        default: Option<bool>,
    },
    Uint {
        bits: u8,
        default: Option<u32>,
    },
    Int {
        bits: u8,
        default: Option<i64>,
    },
    Fixed {
        bits: u8,
        scale: f64,
        default: Option<f64>,
    },
    Number {
        default: Option<f64>,
    },
    String {
        max_bytes: u8,
        default: Option<String>,
    },
    Vec3,
    CFrame,
}

/// A single field in a `-- @truss state` definition.
#[derive(Debug, Clone, PartialEq)]
pub struct StateFieldDef {
    pub name: String,
    pub kind: StateFieldKind,
    pub line: usize,
}

/// A parsed `-- @truss state` definition.
#[derive(Debug, Clone, PartialEq)]
pub struct StateDef {
    pub type_name: String,
    pub prefix: String,
    pub fields: Vec<StateFieldDef>,
    pub source_path: PathBuf,
}

/// A parsed `-- @truss service` module header for `boot.luau`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ServiceDef {
    pub name: String,
    pub module_stem: String,
    pub relative_require: String,
    pub factory: String,
    pub deps: Vec<String>,
    pub order: i32,
    pub source_path: PathBuf,
}

/// Field-level schema/codec constraint parsed from `-- @truss ...` comments.
#[derive(Debug, Clone, PartialEq)]
pub enum FieldHint {
    Key,
    Int {
        min: Option<i64>,
        max: Option<i64>,
    },
    U8,
    U16,
    U32,
    I32,
    F32,
    F64,
    Number {
        min: Option<f64>,
        max: Option<f64>,
    },
    String {
        min: Option<u32>,
        max: Option<u32>,
        raw_bytes: bool,
    },
    Vec3 {
        max_magnitude: Option<f64>,
    },
    CFrame {
        max_position: Option<f64>,
    },
    Buffer {
        min: Option<u32>,
        max: Option<u32>,
    },
    Instance {
        class_name: String,
    },
    Array {
        min: Option<u32>,
        max: Option<u32>,
    },
    Map {
        min: Option<u32>,
        max: Option<u32>,
    },
}

/// A struct field inside a Luau table type.
#[derive(Debug, Clone, PartialEq)]
pub struct StructField {
    pub name: String,
    pub ty: TypeExpr,
    pub hint: Option<FieldHint>,
    pub line: usize,
}

/// Supported Luau type expressions for code generation.
#[derive(Debug, Clone, PartialEq)]
pub enum TypeExpr {
    Void,
    Bool,
    Number,
    String,
    Vector3,
    CFrame,
    Buffer,
    Instance,
    LiteralString(String),
    LiteralBool(bool),
    Optional(Box<TypeExpr>),
    Array(Box<TypeExpr>),
    Map {
        key: Box<TypeExpr>,
        value: Box<TypeExpr>,
    },
    Struct(Vec<StructField>),
    Union(Vec<TypeExpr>),
    Named(String),
}

/// Parsed project IR collected from all input `.luau` files.
#[derive(Debug, Default)]
pub struct ParsedProject {
    pub exported_types: BTreeMap<String, (PathBuf, TypeExpr)>,
    pub net_contracts: Vec<NetContractDef>,
    pub codecs: Vec<CodecDef>,
    pub states: Vec<StateDef>,
    pub services: Vec<ServiceDef>,
}

/// Severity level for `truss-cli audit` findings.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Severity {
    Warning,
    Error,
}

impl Severity {
    /// Lowercase string label for text and JSON output.
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Warning => "warning",
            Self::Error => "error",
        }
    }
}

/// A single finding emitted by `truss-cli audit`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AuditFinding {
    pub rule_id: &'static str,
    pub rule_name: &'static str,
    pub severity: Severity,
    pub path: PathBuf,
    pub line: usize,
    pub message: String,
    pub hint: String,
}
