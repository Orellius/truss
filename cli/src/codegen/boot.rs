//! Emits explicit `boot.gen.luau` Composition Root wiring for `-- @truss service` modules.

use std::collections::{BTreeMap, BTreeSet};
use std::fmt::Write as _;
use std::path::PathBuf;

use crate::codegen::{GenOptions, GeneratedFile, file_header, luau_string};
use crate::error::CliError;
use crate::model::ServiceDef;

/// Generate `boot.gen.luau` wiring all `-- @truss service` modules in topological order.
pub fn generate_boot_module(
    services: &[ServiceDef],
    options: &GenOptions,
) -> Result<GeneratedFile, CliError> {
    let ordered = topo_sort_services(services)?;

    let app_import = format!("{}/App", options.truss_import.trim_end_matches('/'));
    let mut out = file_header();
    let _ = writeln!(out, "local App = require({})\n", luau_string(&app_import));

    for svc in &ordered {
        let req_path = match &options.services_prefix {
            Some(prefix) => {
                let trimmed_prefix = prefix.trim_end_matches('/');
                let trimmed_rel = svc.relative_require.trim_start_matches("./");
                format!("{trimmed_prefix}/{trimmed_rel}")
            }
            None => svc.relative_require.clone(),
        };
        let _ = writeln!(
            out,
            "local {}Module = require({})",
            pascal_ident(&svc.name),
            luau_string(&req_path)
        );
    }

    out.push_str("\nlocal function create(options: App.AppOptions?): App.App\n");
    out.push_str("\tlocal app = App.new(options)\n");

    for svc in &ordered {
        let mod_var = format!("{}Module", pascal_ident(&svc.name));
        let inst_var = format!("svc_{}", svc.name);
        if svc.deps.is_empty() {
            let _ = writeln!(out, "\tlocal {inst_var} = {mod_var}.{}()", svc.factory);
        } else {
            let mut unique_deps = Vec::new();
            let mut seen = BTreeSet::new();
            for dep in &svc.deps {
                if seen.insert(dep.as_str()) {
                    unique_deps.push(format!("{dep} = svc_{dep}"));
                }
            }
            let _ = writeln!(
                out,
                "\tlocal {inst_var} = {mod_var}.{}({{ {} }})",
                svc.factory,
                unique_deps.join(", ")
            );
        }
        let _ = writeln!(out, "\tapp:add({}, {inst_var})", luau_string(&svc.name));
    }

    out.push_str("\treturn app\n");
    out.push_str("end\n\n");
    out.push_str("local function start(options: App.AppOptions?): App.App\n");
    out.push_str("\tlocal app = create(options)\n");
    out.push_str("\tapp:start()\n");
    out.push_str("\treturn app\n");
    out.push_str("end\n\n");
    out.push_str("return table.freeze({\n");
    out.push_str("\tcreate = create,\n");
    out.push_str("\tstart = start,\n");
    out.push_str("})\n");

    Ok(GeneratedFile {
        rel_path: PathBuf::from("boot.gen.luau"),
        content: out,
    })
}

fn topo_sort_services(services: &[ServiceDef]) -> Result<Vec<&ServiceDef>, CliError> {
    let mut by_name: BTreeMap<&str, &ServiceDef> = BTreeMap::new();
    let mut by_pascal: BTreeSet<String> = BTreeSet::new();
    for svc in services {
        if by_name.insert(svc.name.as_str(), svc).is_some() {
            return Err(CliError::Validation {
                path: svc.source_path.clone(),
                message: format!("duplicate @truss service name '{}'", svc.name),
            });
        }
        let pascal = pascal_ident(&svc.name);
        if !by_pascal.insert(pascal.clone()) {
            return Err(CliError::Validation {
                path: svc.source_path.clone(),
                message: format!(
                    "@truss service '{}' collides with another service's PascalCase module binding '{pascal}Module'",
                    svc.name
                ),
            });
        }
    }

    let mut indegree: BTreeMap<&str, usize> = BTreeMap::new();
    let mut dependents: BTreeMap<&str, Vec<&str>> = BTreeMap::new();

    for svc in services {
        indegree.entry(svc.name.as_str()).or_insert(0);
        let mut seen_deps = BTreeSet::new();
        for dep in &svc.deps {
            if !by_name.contains_key(dep.as_str()) {
                return Err(CliError::Validation {
                    path: svc.source_path.clone(),
                    message: format!(
                        "@truss service '{}' depends on unknown service '{dep}'",
                        svc.name
                    ),
                });
            }
            if seen_deps.insert(dep.as_str()) {
                *indegree.entry(svc.name.as_str()).or_insert(0) += 1;
                dependents
                    .entry(dep.as_str())
                    .or_default()
                    .push(svc.name.as_str());
            }
        }
    }

    let mut ready: BTreeSet<(i32, &str)> = BTreeSet::new();
    for (name, deg) in &indegree {
        if *deg == 0 {
            let svc = by_name[name];
            ready.insert((svc.order, *name));
        }
    }

    let mut ordered = Vec::with_capacity(services.len());
    while let Some((_, name)) = ready.pop_first() {
        ordered.push(by_name[name]);
        if let Some(children) = dependents.get(name) {
            for child in children {
                let deg = indegree.get_mut(child).expect("child exists in indegree");
                *deg -= 1;
                if *deg == 0 {
                    let child_svc = by_name[child];
                    ready.insert((child_svc.order, *child));
                }
            }
        }
    }

    if ordered.len() != services.len() {
        let first = services.first().expect("non-empty services");
        return Err(CliError::Validation {
            path: first.source_path.clone(),
            message: String::from("cyclic @truss service dependency graph detected"),
        });
    }

    Ok(ordered)
}

fn pascal_ident(name: &str) -> String {
    let mut out = String::with_capacity(name.len());
    let mut upper_next = true;
    for ch in name.chars() {
        if ch == '_' || ch == '-' {
            upper_next = true;
        } else if upper_next {
            out.push(ch.to_ascii_uppercase());
            upper_next = false;
        } else {
            out.push(ch);
        }
    }
    if out.is_empty() {
        String::from("Service")
    } else {
        out
    }
}
