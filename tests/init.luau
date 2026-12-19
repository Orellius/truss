--!strict

local process = require("@lune/process")

local suites: { { name: string, run: (test: (string, () -> ()) -> ()) -> () } } = {
	{ name = "core_primitives", run = require("@self/core_primitives") },
	{ name = "schema", run = require("@self/schema") },
	{ name = "net", run = require("@self/net") },
	{ name = "sim", run = require("@self/sim") },
	{ name = "replay", run = require("@self/replay") },
	{ name = "budget_neg", run = require("@self/budget_neg") },
}

local passed, failed = 0, 0

for _, suite in suites do
	suite.run(function(name: string, fn: () -> ())
		local ok, err = xpcall(fn, debug.traceback)
		if ok then
			passed += 1
		else
			failed += 1
			print(`[FAIL] {suite.name} :: {name}\n{err}`)
		end
	end)
end

print(`[tests] {passed} passed, {failed} failed`)
if failed > 0 then
	process.exit(1)
end
