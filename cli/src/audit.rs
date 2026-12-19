//! Static security auditor (`truss-cli audit`) for Luau source files.
//!
//! Conservative, single-file, intra-procedural AST checks (inline remote handler callbacks):
//! - `TRUSS001` (`forbidden-api`): `InvokeClient` (method, dot, or bracket index),
//!   `Instance.new("RemoteFunction")`, `_G`, `shared`, `getfenv`, `setfenv`, `loadstring`.
//! - `TRUSS002` (`unchecked-instance`): `Instance`-typed or `Instance`-used parameters
//!   in server remote handlers lacking an `:IsDescendantOf(...)` check.
//! - `TRUSS003` (`yield-toctou`): state check (`if` guard) -> known yielding call ->
//!   state write inside the same server remote handler (branch-isolated, recurses into loops).

use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::path::{Path, PathBuf};

use full_moon::ast::luau::TypeInfo;
use full_moon::ast::{
    Assignment, Ast, Block, Call, CompoundAssignment, Expression, FunctionArgs, FunctionBody,
    FunctionCall, Index, Parameter, Prefix, Stmt, Suffix, Var, VarExpression,
};
use full_moon::node::Node;
use full_moon::tokenizer::TokenType;
use full_moon::visitors::{Visit, Visitor};

use crate::error::CliError;
use crate::io::read_bounded_utf8;
use crate::model::{AuditFinding, Severity};
use crate::parse::parse_luau;

const FORBIDDEN_GLOBALS: &[&str] = &["_G", "shared", "getfenv", "setfenv", "loadstring"];

const INSTANCE_TYPE_NAMES: &[&str] = &[
    "Instance",
    "BasePart",
    "Part",
    "MeshPart",
    "UnionOperation",
    "Model",
    "Tool",
    "Humanoid",
    "Folder",
    "Attachment",
    "ProximityPrompt",
    "ClickDetector",
    "GuiObject",
    "TextButton",
    "ImageButton",
    "RemoteEvent",
    "Script",
    "LocalScript",
    "ModuleScript",
];

const INSTANCE_METHODS: &[&str] = &[
    "Destroy",
    "Clone",
    "IsA",
    "FindFirstChild",
    "WaitForChild",
    "GetAttribute",
    "SetAttribute",
    "GetChildren",
    "GetDescendants",
];

const YIELDING_METHODS: &[&str] = &[
    "GetAsync",
    "SetAsync",
    "UpdateAsync",
    "IncrementAsync",
    "RemoveAsync",
    "RequestAsync",
    "PostAsync",
    "InvokeServer",
    "WaitForChild",
    "GetProductInfo",
    "UserOwnsGamePassAsync",
    "PlayerOwnsAsset",
    "LoadCharacter",
    "call",
];

const YIELDING_FREE_CALLS: &[&str] = &["task.wait", "wait", "coroutine.yield"];

const MUTATING_METHODS: &[&str] = &[
    "SetAttribute",
    "SetAsync",
    "UpdateAsync",
    "IncrementAsync",
    "RemoveAsync",
    "set",
    "write",
    "Destroy",
];

/// Configuration options for `truss-cli audit`.
#[derive(Debug, Clone, Default)]
pub struct AuditOptions {
    /// Additional function or method names treated as yielding calls for `TRUSS003`.
    pub extra_yield_fns: Vec<String>,
}

/// Output format for `truss-cli audit`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum AuditFormat {
    #[default]
    Text,
    Json,
}

/// Audit a list of `.luau` files and return deterministic sorted findings.
pub fn audit_files(
    files: &[PathBuf],
    options: &AuditOptions,
) -> Result<Vec<AuditFinding>, CliError> {
    let mut findings = Vec::new();
    for path in files {
        let source = read_bounded_utf8(path)?;
        audit_source(path, &source, options, &mut findings)?;
    }
    findings.sort_by(|a, b| {
        a.path
            .cmp(&b.path)
            .then_with(|| a.line.cmp(&b.line))
            .then_with(|| a.rule_id.cmp(b.rule_id))
            .then_with(|| a.message.cmp(&b.message))
    });
    Ok(findings)
}

/// Audit a single Luau source string.
pub fn audit_source(
    path: &Path,
    source: &str,
    options: &AuditOptions,
    out: &mut Vec<AuditFinding>,
) -> Result<(), CliError> {
    let ast = parse_luau(source, path)?;
    let suppressions = collect_suppressions_from_ast(&ast);
    let extra_yields: BTreeSet<String> = options.extra_yield_fns.iter().cloned().collect();

    let mut visitor = AuditVisitor {
        path: path.to_path_buf(),
        suppressions,
        extra_yields,
        findings: Vec::new(),
    };
    visitor.visit_ast(&ast);
    out.extend(visitor.findings);
    Ok(())
}

/// Format audit findings as human-readable text or JSON.
pub fn format_findings(findings: &[AuditFinding], format: AuditFormat) -> String {
    match format {
        AuditFormat::Text => {
            if findings.is_empty() {
                return String::from("truss audit: 0 findings\n");
            }
            let mut out = String::new();
            for finding in findings {
                let _ = writeln!(
                    out,
                    "[{}] {} ({}) {}:{} - {}\n  hint: {}",
                    finding.severity.as_str(),
                    finding.rule_id,
                    finding.rule_name,
                    finding.path.display(),
                    finding.line,
                    finding.message,
                    finding.hint,
                );
            }
            out
        }
        AuditFormat::Json => {
            let mut out = String::from("[\n");
            for (idx, finding) in findings.iter().enumerate() {
                let comma = if idx + 1 < findings.len() { "," } else { "" };
                let _ = writeln!(
                    out,
                    "  {{\"rule_id\":{},\"rule_name\":{},\"severity\":{},\"path\":{},\"line\":{},\"message\":{},\"hint\":{}}}{comma}",
                    json_str(finding.rule_id),
                    json_str(finding.rule_name),
                    json_str(finding.severity.as_str()),
                    json_str(&finding.path.display().to_string()),
                    finding.line,
                    json_str(&finding.message),
                    json_str(&finding.hint),
                );
            }
            out.push_str("]\n");
            out
        }
    }
}

struct AuditVisitor {
    path: PathBuf,
    suppressions: BTreeMap<usize, BTreeSet<String>>,
    extra_yields: BTreeSet<String>,
    findings: Vec<AuditFinding>,
}

impl AuditVisitor {
    fn is_suppressed(&self, line: usize, rule_name: &str) -> bool {
        let prev = line.saturating_sub(1);
        self.suppressions
            .get(&line)
            .is_some_and(|set| set.contains(rule_name))
            || self
                .suppressions
                .get(&prev)
                .is_some_and(|set| set.contains(rule_name))
    }

    fn emit(
        &mut self,
        rule_id: &'static str,
        rule_name: &'static str,
        severity: Severity,
        line: usize,
        message: String,
        hint: &str,
    ) {
        if self.is_suppressed(line, rule_name) {
            return;
        }
        self.findings.push(AuditFinding {
            rule_id,
            rule_name,
            severity,
            path: self.path.clone(),
            line,
            message,
            hint: hint.to_string(),
        });
    }

    fn inspect_remote_handler(&mut self, body: &FunctionBody, handler_line: usize) {
        self.check_unchecked_instances(body, handler_line);
        self.check_yield_toctou(body);
    }

    fn check_unchecked_instances(&mut self, body: &FunctionBody, handler_line: usize) {
        let mut params: Vec<(String, Option<String>)> = Vec::new();
        let type_specs: Vec<Option<&full_moon::ast::luau::TypeSpecifier>> =
            body.type_specifiers().collect();

        for (idx, param) in body.parameters().iter().enumerate() {
            if let Parameter::Name(tok) = param {
                let name = tok.token().to_string();
                let ty_name = type_specs
                    .get(idx)
                    .and_then(|spec| *spec)
                    .and_then(|spec| extract_basic_type_name(spec.type_info()));
                params.push((name, ty_name));
            }
        }

        // First parameter on server remote handlers is `player`; inspect parameters 1..N.
        if params.len() <= 1 {
            return;
        }

        let mut body_inspector = HandlerBodyInspector::default();
        body.block().visit(&mut body_inspector);

        for (param_name, ty_name) in params.iter().skip(1) {
            let typed_as_instance = ty_name
                .as_deref()
                .is_some_and(|ty| INSTANCE_TYPE_NAMES.contains(&ty));
            let used_as_instance = body_inspector.instance_used_vars.contains(param_name);

            // Only ignore `_`-prefixed parameters when they are truly unused as Instances.
            if param_name.starts_with('_') && !used_as_instance {
                continue;
            }

            if (typed_as_instance || used_as_instance)
                && !body_inspector.descendant_checked_vars.contains(param_name)
            {
                self.emit(
                    "TRUSS002",
                    "unchecked-instance",
                    Severity::Error,
                    handler_line,
                    format!(
                        "server remote handler parameter '{param_name}' is used or typed as an Instance without an :IsDescendantOf(...) ancestry check"
                    ),
                    "Validate the Instance with Schema.instance(className, root) or check param:IsDescendantOf(allowedRoot) before mutating or reading it.",
                );
            }
        }
    }

    fn check_yield_toctou(&mut self, body: &FunctionBody) {
        let mut hits = Vec::new();
        let _ = scan_block_toctou(
            body.block(),
            &self.extra_yields,
            ToctouPhase::Start,
            &mut hits,
        );
        let mut reported_lines = BTreeSet::new();
        for (check_line, yield_line, write_line) in hits {
            if self.is_suppressed(write_line, "yield-toctou") {
                continue;
            }
            if reported_lines.insert(write_line) {
                self.emit(
                    "TRUSS003",
                    "yield-toctou",
                    Severity::Error,
                    write_line,
                    format!(
                        "state write at line {write_line} follows a yielding call at line {yield_line} after a guard check at line {check_line} (TOCTOU/double-spend risk)"
                    ),
                    "Set `inFlight = true` on the Net endpoint, deduct/commit state before yielding, or re-validate after the yield (suppress with `-- truss-audit-allow: yield-toctou` if already locked).",
                );
            }
        }
    }

    fn check_forbidden_name(&mut self, name: &str, line: usize) {
        if FORBIDDEN_GLOBALS.contains(&name) {
            self.emit(
                "TRUSS001",
                "forbidden-api",
                Severity::Error,
                line,
                format!("forbidden runtime API '{name}'"),
                "Use explicit module require() and dependency injection instead of dynamic globals.",
            );
        }
    }
}

impl Visitor for AuditVisitor {
    fn visit_function_call(&mut self, call: &FunctionCall) {
        let line = node_line(call);

        // TRUSS001: `:InvokeClient(...)`, `.InvokeClient`, or `["InvokeClient"]`
        for suffix in call.suffixes() {
            match suffix {
                Suffix::Call(Call::MethodCall(method))
                    if method.name().token().to_string() == "InvokeClient" =>
                {
                    self.emit(
                        "TRUSS001",
                        "forbidden-api",
                        Severity::Error,
                        line,
                        String::from("forbidden call to ':InvokeClient(...)'"),
                        "Use Truss Net.s2c or Net.rpc over RemoteEvent instead of InvokeClient.",
                    );
                }
                Suffix::Index(Index::Dot { name, .. })
                    if name.token().to_string() == "InvokeClient" =>
                {
                    self.emit(
                        "TRUSS001",
                        "forbidden-api",
                        Severity::Error,
                        line,
                        String::from("forbidden reference to '.InvokeClient'"),
                        "Use Truss Net.s2c or Net.rpc over RemoteEvent instead of InvokeClient.",
                    );
                }
                Suffix::Index(Index::Brackets { expression, .. })
                    if extract_string_literal(expression).as_deref() == Some("InvokeClient") =>
                {
                    self.emit(
                        "TRUSS001",
                        "forbidden-api",
                        Severity::Error,
                        line,
                        String::from("forbidden bracket reference to '[\"InvokeClient\"]'"),
                        "Use Truss Net.s2c or Net.rpc over RemoteEvent instead of InvokeClient.",
                    );
                }
                _ => {}
            }
        }

        // TRUSS001: `Instance.new("RemoteFunction")` / `Instance.new "RemoteFunction"`
        if is_instance_new_remote_function(call) {
            self.emit(
                "TRUSS001",
                "forbidden-api",
                Severity::Error,
                line,
                String::from("forbidden Instance.new(\"RemoteFunction\")"),
                "Use Truss Net.rpc over RemoteEvent instead of RemoteFunction.",
            );
        }

        // TRUSS002 / TRUSS003: Server remote handler callbacks.
        if let Some((handler_body, handler_line)) = extract_server_handler_callback(call) {
            self.inspect_remote_handler(handler_body, handler_line);
        }
    }

    fn visit_assignment(&mut self, assignment: &Assignment) {
        // Check `remote.OnServerInvoke = function(player, ...)`
        let lhs_has_on_server_invoke = assignment.variables().iter().any(|var| {
            if let Var::Expression(expr) = var {
                expr.suffixes().any(|suffix| {
                    matches!(
                        suffix,
                        Suffix::Index(Index::Dot { name, .. })
                            if name.token().to_string() == "OnServerInvoke"
                    )
                })
            } else {
                false
            }
        });

        if lhs_has_on_server_invoke {
            for expr in assignment.expressions() {
                if let Expression::Function(func) = expr {
                    self.inspect_remote_handler(func.body(), node_line(func));
                }
            }
        }
    }

    fn visit_prefix(&mut self, prefix: &Prefix) {
        if let Prefix::Name(tok) = prefix {
            let name = tok.token().to_string();
            let line = tok
                .start_position()
                .map_or(1, full_moon::tokenizer::Position::line);
            self.check_forbidden_name(&name, line);
        }
    }

    fn visit_var(&mut self, var: &Var) {
        if let Var::Name(tok) = var {
            let name = tok.token().to_string();
            let line = tok
                .start_position()
                .map_or(1, full_moon::tokenizer::Position::line);
            self.check_forbidden_name(&name, line);
        }
    }
}

#[derive(Default)]
struct HandlerBodyInspector {
    instance_used_vars: BTreeSet<String>,
    descendant_checked_vars: BTreeSet<String>,
}

impl Visitor for HandlerBodyInspector {
    fn visit_function_call(&mut self, call: &FunctionCall) {
        let Prefix::Name(root_tok) = call.prefix() else {
            return;
        };
        let var_name = root_tok.token().to_string();
        for suffix in call.suffixes() {
            if let Suffix::Call(Call::MethodCall(method)) = suffix {
                let method_name = method.name().token().to_string();
                if method_name == "IsDescendantOf" {
                    self.descendant_checked_vars.insert(var_name.clone());
                } else if INSTANCE_METHODS.contains(&method_name.as_str()) {
                    self.instance_used_vars.insert(var_name.clone());
                }
            }
        }
    }

    fn visit_var_expression(&mut self, var_expr: &VarExpression) {
        let Prefix::Name(root_tok) = var_expr.prefix() else {
            return;
        };
        let var_name = root_tok.token().to_string();
        for suffix in var_expr.suffixes() {
            if let Suffix::Index(Index::Dot { name, .. }) = suffix
                && name.token().to_string() == "Parent"
            {
                self.instance_used_vars.insert(var_name.clone());
            }
        }
    }
}

#[derive(Debug, Clone, Copy)]
enum ToctouPhase {
    Start,
    Checked {
        check_line: usize,
    },
    YieldedAfterCheck {
        check_line: usize,
        yield_line: usize,
    },
}

impl ToctouPhase {
    fn join(self, other: Self) -> Self {
        match (self, other) {
            (y @ Self::YieldedAfterCheck { .. }, _) | (_, y @ Self::YieldedAfterCheck { .. }) => y,
            (c @ Self::Checked { .. }, _) | (_, c @ Self::Checked { .. }) => c,
            (Self::Start, Self::Start) => Self::Start,
        }
    }
}

fn scan_block_toctou(
    block: &Block,
    extra_yields: &BTreeSet<String>,
    mut phase: ToctouPhase,
    hits: &mut Vec<(usize, usize, usize)>,
) -> ToctouPhase {
    for stmt in block.stmts() {
        phase = scan_stmt_toctou(stmt, extra_yields, phase, hits);
    }
    phase
}

#[expect(
    clippy::too_many_lines,
    reason = "exhaustive statement dispatch for TRUSS003 TOCTOU state machine"
)]
fn scan_stmt_toctou(
    stmt: &Stmt,
    extra_yields: &BTreeSet<String>,
    mut phase: ToctouPhase,
    hits: &mut Vec<(usize, usize, usize)>,
) -> ToctouPhase {
    match stmt {
        Stmt::If(if_stmt) => {
            let mut cond_phase = phase;
            if matches!(cond_phase, ToctouPhase::Start) && expr_reads_state(if_stmt.condition()) {
                cond_phase = ToctouPhase::Checked {
                    check_line: node_line(if_stmt),
                };
            }
            if let ToctouPhase::Checked { check_line } = cond_phase
                && let Some(yield_line) = find_yield_in_expr(if_stmt.condition(), extra_yields)
            {
                cond_phase = ToctouPhase::YieldedAfterCheck {
                    check_line,
                    yield_line,
                };
            }

            // Isolate mutually exclusive branches: each starts from `cond_phase`
            // (not from the end of a sibling branch).
            let mut joined = scan_block_toctou(if_stmt.block(), extra_yields, cond_phase, hits);

            if let Some(else_ifs) = if_stmt.else_if() {
                for branch in else_ifs {
                    let mut branch_phase = cond_phase;
                    if matches!(branch_phase, ToctouPhase::Start)
                        && expr_reads_state(branch.condition())
                    {
                        branch_phase = ToctouPhase::Checked {
                            check_line: node_line(branch),
                        };
                    }
                    if let ToctouPhase::Checked { check_line } = branch_phase
                        && let Some(yield_line) =
                            find_yield_in_expr(branch.condition(), extra_yields)
                    {
                        branch_phase = ToctouPhase::YieldedAfterCheck {
                            check_line,
                            yield_line,
                        };
                    }
                    let out_phase =
                        scan_block_toctou(branch.block(), extra_yields, branch_phase, hits);
                    joined = joined.join(out_phase);
                }
            }

            if let Some(else_block) = if_stmt.else_block() {
                let out_phase = scan_block_toctou(else_block, extra_yields, cond_phase, hits);
                joined = joined.join(out_phase);
            } else {
                joined = joined.join(cond_phase);
            }

            joined
        }
        Stmt::Do(do_stmt) => scan_block_toctou(do_stmt.block(), extra_yields, phase, hits),
        Stmt::NumericFor(for_stmt) => {
            scan_block_toctou(for_stmt.block(), extra_yields, phase, hits)
        }
        Stmt::GenericFor(for_stmt) => {
            scan_block_toctou(for_stmt.block(), extra_yields, phase, hits)
        }
        Stmt::While(while_stmt) => {
            if matches!(phase, ToctouPhase::Start) && expr_reads_state(while_stmt.condition()) {
                phase = ToctouPhase::Checked {
                    check_line: node_line(while_stmt),
                };
            }
            scan_block_toctou(while_stmt.block(), extra_yields, phase, hits)
        }
        Stmt::Repeat(repeat_stmt) => {
            scan_block_toctou(repeat_stmt.block(), extra_yields, phase, hits)
        }
        Stmt::LocalAssignment(local_assign) => {
            for expr in local_assign.expressions() {
                if let ToctouPhase::Checked { check_line } = phase
                    && let Some(yield_line) = find_yield_in_expr(expr, extra_yields)
                {
                    phase = ToctouPhase::YieldedAfterCheck {
                        check_line,
                        yield_line,
                    };
                }
            }
            phase
        }
        Stmt::Assignment(assign) => {
            let line = node_line(assign);
            for expr in assign.expressions() {
                if let ToctouPhase::Checked { check_line } = phase
                    && let Some(yield_line) = find_yield_in_expr(expr, extra_yields)
                {
                    phase = ToctouPhase::YieldedAfterCheck {
                        check_line,
                        yield_line,
                    };
                }
            }
            if let ToctouPhase::YieldedAfterCheck {
                check_line,
                yield_line,
            } = phase
                && assign.variables().iter().any(is_state_write_var)
            {
                hits.push((check_line, yield_line, line));
            }
            phase
        }
        Stmt::CompoundAssignment(compound) => {
            handle_compound_toctou(compound, extra_yields, phase, hits)
        }
        Stmt::FunctionCall(call) => {
            let line = node_line(call);
            if let ToctouPhase::YieldedAfterCheck {
                check_line,
                yield_line,
            } = phase
                && is_mutating_call(call)
            {
                hits.push((check_line, yield_line, line));
                return phase;
            }
            if let ToctouPhase::Checked { check_line } = phase
                && is_yielding_call(call, extra_yields)
            {
                phase = ToctouPhase::YieldedAfterCheck {
                    check_line,
                    yield_line: line,
                };
            }
            phase
        }
        _ => phase,
    }
}

fn handle_compound_toctou(
    compound: &CompoundAssignment,
    extra_yields: &BTreeSet<String>,
    mut phase: ToctouPhase,
    hits: &mut Vec<(usize, usize, usize)>,
) -> ToctouPhase {
    let line = node_line(compound);
    if let ToctouPhase::Checked { check_line } = phase
        && let Some(yield_line) = find_yield_in_expr(compound.rhs(), extra_yields)
    {
        phase = ToctouPhase::YieldedAfterCheck {
            check_line,
            yield_line,
        };
    }
    if let ToctouPhase::YieldedAfterCheck {
        check_line,
        yield_line,
    } = phase
        && is_state_write_var(compound.lhs())
    {
        hits.push((check_line, yield_line, line));
    }
    phase
}

fn expr_reads_state(expr: &Expression) -> bool {
    struct ReadFinder(bool);
    impl Visitor for ReadFinder {
        fn visit_var_expression(&mut self, var_expr: &VarExpression) {
            if var_expr.suffixes().next().is_some() {
                self.0 = true;
            }
        }
        fn visit_function_call(&mut self, call: &FunctionCall) {
            for suffix in call.suffixes() {
                if let Suffix::Call(Call::MethodCall(method)) = suffix {
                    let name = method.name().token().to_string();
                    if matches!(name.as_str(), "GetAttribute" | "get" | "read" | "GetAsync") {
                        self.0 = true;
                    }
                }
            }
        }
    }
    let mut finder = ReadFinder(false);
    expr.visit(&mut finder);
    finder.0
}

fn find_yield_in_expr(expr: &Expression, extra_yields: &BTreeSet<String>) -> Option<usize> {
    struct YieldFinder<'a> {
        extra: &'a BTreeSet<String>,
        found: Option<usize>,
    }
    impl Visitor for YieldFinder<'_> {
        fn visit_function_call(&mut self, call: &FunctionCall) {
            if self.found.is_none() && is_yielding_call(call, self.extra) {
                self.found = Some(node_line(call));
            }
        }
    }
    let mut finder = YieldFinder {
        extra: extra_yields,
        found: None,
    };
    expr.visit(&mut finder);
    finder.found
}

fn is_yielding_call(call: &FunctionCall, extra_yields: &BTreeSet<String>) -> bool {
    let call_path = extract_call_name(call);
    if YIELDING_FREE_CALLS.contains(&call_path.as_str()) || extra_yields.contains(&call_path) {
        return true;
    }
    for suffix in call.suffixes() {
        if let Suffix::Call(Call::MethodCall(method)) = suffix {
            let name = method.name().token().to_string();
            if YIELDING_METHODS.contains(&name.as_str()) || extra_yields.contains(&name) {
                return true;
            }
        }
    }
    false
}

fn is_mutating_call(call: &FunctionCall) -> bool {
    let path = extract_call_name(call);
    if matches!(
        path.as_str(),
        "table.insert" | "table.remove" | "table.clear"
    ) {
        return true;
    }
    for suffix in call.suffixes() {
        if let Suffix::Call(Call::MethodCall(method)) = suffix {
            let name = method.name().token().to_string();
            if MUTATING_METHODS.contains(&name.as_str()) {
                return true;
            }
        }
    }
    false
}

fn is_state_write_var(var: &Var) -> bool {
    matches!(var, Var::Expression(var_expr) if var_expr.suffixes().next().is_some())
}

fn extract_server_handler_callback(call: &FunctionCall) -> Option<(&FunctionBody, usize)> {
    let suffixes: Vec<&Suffix> = call.suffixes().collect();
    let last = suffixes.last()?;
    let Suffix::Call(Call::MethodCall(method)) = last else {
        return None;
    };
    let method_name = method.name().token().to_string();
    let is_on_server_event = matches!(method_name.as_str(), "Connect" | "Once")
        && suffixes.iter().any(|s| {
            matches!(
                s,
                Suffix::Index(Index::Dot { name, .. })
                    if name.token().to_string() == "OnServerEvent"
            )
        });
    let is_truss_server_handler = matches!(method_name.as_str(), "on" | "handle");

    if !is_on_server_event && !is_truss_server_handler {
        return None;
    }

    let FunctionArgs::Parentheses { arguments, .. } = method.args() else {
        return None;
    };

    // For `:Connect(fn)`/`:Once(fn)`, handler is arg 0; for `server:on(ep, fn)`/`server:handle(ep, fn)`, arg 1.
    let target_idx = usize::from(is_truss_server_handler);
    let arg = arguments.iter().nth(target_idx)?;
    if let Expression::Function(func) = arg {
        Some((func.body(), node_line(func)))
    } else {
        None
    }
}

fn is_instance_new_remote_function(call: &FunctionCall) -> bool {
    if extract_call_name(call) != "Instance.new" {
        return false;
    }
    for suffix in call.suffixes() {
        if let Suffix::Call(Call::AnonymousCall(args_box)) = suffix {
            match args_box.as_ref() {
                FunctionArgs::Parentheses { arguments, .. } => {
                    if let Some(first) = arguments.iter().next()
                        && extract_string_literal(first).as_deref() == Some("RemoteFunction")
                    {
                        return true;
                    }
                }
                FunctionArgs::String(tok)
                    if unquote_luau_literal(&tok.token().to_string()).as_deref()
                        == Some("RemoteFunction") =>
                {
                    return true;
                }
                _ => {}
            }
        }
    }
    false
}

fn extract_string_literal(expr: &Expression) -> Option<String> {
    if let Expression::String(tok) = expr {
        unquote_luau_literal(&tok.token().to_string())
    } else {
        None
    }
}

fn unquote_luau_literal(raw: &str) -> Option<String> {
    if raw.len() >= 2
        && ((raw.starts_with('"') && raw.ends_with('"'))
            || (raw.starts_with('\'') && raw.ends_with('\'')))
    {
        return Some(raw[1..raw.len() - 1].to_string());
    }
    if let Some(after_open) = raw.strip_prefix('[') {
        let eq_count = after_open.bytes().take_while(|b| *b == b'=').count();
        let open_len = 2 + eq_count;
        if after_open.as_bytes().get(eq_count) == Some(&b'[') && raw.len() >= open_len * 2 {
            let mut body = &raw[open_len..raw.len() - open_len];
            if let Some(stripped) = body.strip_prefix('\n') {
                body = stripped;
            }
            return Some(body.to_string());
        }
    }
    None
}

fn extract_call_name(call: &FunctionCall) -> String {
    let mut parts = Vec::new();
    if let Prefix::Name(tok) = call.prefix() {
        parts.push(tok.token().to_string());
    }
    for suffix in call.suffixes() {
        if let Suffix::Index(Index::Dot { name, .. }) = suffix {
            parts.push(name.token().to_string());
        } else {
            break;
        }
    }
    parts.join(".")
}

fn extract_basic_type_name(type_info: &TypeInfo) -> Option<String> {
    match type_info {
        TypeInfo::Basic(tok) => Some(tok.token().to_string()),
        TypeInfo::Optional { base, .. } => extract_basic_type_name(base),
        _ => None,
    }
}

fn node_line<N: Node>(node: &N) -> usize {
    node.start_position()
        .map_or(1, full_moon::tokenizer::Position::line)
}

fn collect_suppressions_from_ast(ast: &Ast) -> BTreeMap<usize, BTreeSet<String>> {
    let mut map: BTreeMap<usize, BTreeSet<String>> = BTreeMap::new();
    for token in ast.tokens() {
        for trivia in token.leading_trivia().chain(token.trailing_trivia()) {
            if let TokenType::SingleLineComment { comment } = trivia.token_type() {
                let trimmed = comment.trim();
                if let Some(rest) = trimmed.strip_prefix("truss-audit-allow:") {
                    let rule = rest
                        .trim()
                        .split(|c: char| c.is_whitespace() || c == '(' || c == ',')
                        .next()
                        .unwrap_or("");
                    if !rule.is_empty() {
                        let line = trivia.start_position().line();
                        map.entry(line).or_default().insert(rule.to_string());
                    }
                }
            }
        }
    }
    map
}

fn json_str(input: &str) -> String {
    let mut out = String::with_capacity(input.len() + 2);
    out.push('"');
    for ch in input.chars() {
        match ch {
            '\\' => out.push_str("\\\\"),
            '"' => out.push_str("\\\""),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if c.is_control() => {
                let _ = write!(out, "\\u{:04x}", u32::from(c));
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}
