--!strict

-- Runs every static, build, budget, and test verification check for truss.

local fs = require("@lune/fs")
local process = require("@lune/process")

type Step = {
	label: string,
	program: string,
	args: { string },
}

if not fs.isFile("globalTypes.d.luau") then
	print("[fail] missing globalTypes.d.luau (see AGENTS.md section 5)")
	process.exit(1)
end

local STEPS: { Step } = {
	{ label = "stylua --check", program = "stylua", args = { "--check", "packages", "scripts", "tests" } },
	{ label = "selene", program = "selene", args = { "packages", "scripts" } },
	{ label = "budget", program = "lune", args = { "run", "scripts/budget.luau" } },
	{
		label = "wally manifest (core)",
		program = "wally",
		args = { "manifest-to-json", "--project-path", "packages/core" },
	},
	{
		label = "wally manifest (test)",
		program = "wally",
		args = { "manifest-to-json", "--project-path", "packages/test" },
	},
	{
		label = "wally manifest (sim)",
		program = "wally",
		args = { "manifest-to-json", "--project-path", "packages/sim" },
	},
	{
		label = "wally manifest (replay)",
		program = "wally",
		args = { "manifest-to-json", "--project-path", "packages/replay" },
	},
	{
		label = "rojo sourcemap",
		program = "rojo",
		args = { "sourcemap", "default.project.json", "-o", "sourcemap.json" },
	},
	{
		label = "luau-lsp analyze (Solver V2)",
		program = "luau-lsp",
		args = {
			"analyze",
			"--settings=.vscode/settings.json",
			"--definitions=globalTypes.d.luau",
			"--sourcemap=sourcemap.json",
			"packages",
		},
	},
	{ label = "rojo build (core)", program = "rojo", args = { "build", "-o", "build.rbxm" } },
	{
		label = "rojo build (test)",
		program = "rojo",
		args = { "build", "packages/test/default.project.json", "-o", "build.test.rbxm" },
	},
	{
		label = "rojo build (sim)",
		program = "rojo",
		args = { "build", "packages/sim/default.project.json", "-o", "build.sim.rbxm" },
	},
	{
		label = "rojo build (replay)",
		program = "rojo",
		args = { "build", "packages/replay/default.project.json", "-o", "build.replay.rbxm" },
	},
	{ label = "lune run tests", program = "lune", args = { "run", "tests" } },
}

for _, step in STEPS do
	print(`[run]  {step.label}`)
	local res = process.exec(step.program, step.args)
	if not res.ok then
		if #res.stdout > 0 then
			print(res.stdout)
		end
		if #res.stderr > 0 then
			print(res.stderr)
		end
		print(`[fail] {step.label} (exit {res.code})`)
		process.exit(if res.code ~= 0 then res.code else 1)
	end
	if step.label == "budget" or step.label == "lune run tests" then
		local out = string.gsub(res.stdout, "%s+$", "")
		if #out > 0 then
			print(out)
		end
	end
end

print("[pass] All truss checks passed")
