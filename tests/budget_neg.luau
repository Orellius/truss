--!strict

local fs = require("@lune/fs")
local process = require("@lune/process")

local TMP = ".truss_budget_test_tmp"
local BUDGET_SRC = fs.readFile("scripts/budget.luau")

local function withSandbox(files: { [string]: string }, fn: (code: number, out: string) -> ())
	if fs.isDir(TMP) then
		fs.removeDir(TMP)
	end
	fs.writeDir(`{TMP}/scripts`)
	fs.writeFile(`{TMP}/scripts/budget.luau`, BUDGET_SRC)
	for rel, content in files do
		local full = `{TMP}/{rel}`
		local dir = string.match(full, "^(.+)/[^/]+$")
		if dir ~= nil and not fs.isDir(dir) then
			fs.writeDir(dir)
		end
		fs.writeFile(full, content)
	end
	local ok, err = pcall(function()
		local res = process.exec("lune", { "run", "scripts/budget.luau" }, { cwd = TMP })
		fn(res.code, res.stdout .. res.stderr)
	end)
	if fs.isDir(TMP) then
		fs.removeDir(TMP)
	end
	if not ok then
		error(err, 0)
	end
end

return function(test: (string, () -> ()) -> ())
	test("budget exits 0 on valid tiny package and ignores strings/comments/blank lines", function()
		local paddedComments = "--!strict\n"
			.. string.rep("\n-- documentation comment mentioning any and _G\n", 400)
			.. "--[[\nblock comment with any and RemoteFunction\n]]\n"
			.. "export type Big = {\n\tread a: number,\n\tread b: string,\n}\n"
			.. "export type SplitUnion = {\n\tread ok: true,\n}\n| {\n\tread ok: false,\n}\n"
			.. "type function Id(t: type): type\n\tlocal r = if t:is('table') then t else types.never\n\tif true then\n\t\treturn r\n\tend\n\treturn t\nend\n"
			.. 'local _msg = "any value with -- inside string"\n'
			.. "local _long = [[hello any _G.a]]\n"
			.. "return {}\n"
		withSandbox({
			["packages/core/src/init.luau"] = paddedComments,
			["packages/core/src/Schema.luau"] = "--!strict\nlocal _x: any = nil -- truss-any: test\nreturn {}\n",
			["packages/test/src/init.luau"] = "--!strict\nreturn {}\n",
		}, function(code, out)
			assert(code == 0, out)
			assert(string.find(out, "5/2000 SLOC", 1, true) ~= nil, out)
			assert(string.find(out, "any count: 1/4", 1, true) ~= nil, out)
		end)
	end)

	test("budget exits 1 on missing --!strict header", function()
		withSandbox({
			["packages/core/src/init.luau"] = "return {}\n",
		}, function(code, out)
			assert(code == 1 and string.find(out, "--!strict", 1, true) ~= nil, out)
		end)
	end)

	test("budget exits 1 on unallowed any outside Schema/Net including generics", function()
		withSandbox({
			["packages/core/src/App.luau"] = "--!strict\ntype Bad = { any } -- truss-any: nope\nreturn {}\n",
		}, function(code, out)
			assert(code == 1 and string.find(out, "outside Schema.luau or Net.luau", 1, true) ~= nil, out)
		end)
	end)

	test("budget exits 1 on Schema<any> without -- truss-any reason", function()
		withSandbox({
			["packages/core/src/Schema.luau"] = "--!strict\ntype Box<T> = { v: T }\ntype X = Box<any>\nreturn {}\n",
		}, function(code, out)
			assert(code == 1 and string.find(out, "without '-- truss-any:'", 1, true) ~= nil, out)
		end)
	end)

	test("budget counts multiple any occurrences on one line and enforces cap 4", function()
		withSandbox({
			["packages/core/src/Schema.luau"] = "--!strict\n" .. "type Pair = (any, any) -> any -- truss-any: 3\n",
			["packages/core/src/Net.luau"] = "--!strict\n" .. "type Pair2 = any | any -- truss-any: 2\n",
		}, function(code, out)
			assert(code == 1 and string.find(out, "is 5 (cap 4)", 1, true) ~= nil, out)
		end)
	end)

	test("budget exits 1 on :: unknown :: double-casts", function()
		for _, snippet in
			{
				"local _ = (x :: unknown) :: number",
				"local _ = x :: unknown :: number",
				"local _ = ((x :: unknown)) :: string",
				"local _ = (1 :: (unknown)) :: number",
				"local _ = (\n1 :: unknown)\n\t:: number",
			}
		do
			withSandbox({
				["packages/core/src/init.luau"] = "--!strict\nlocal x: any = 1\n" .. snippet .. "\nreturn {}\n",
			}, function(code, out)
				assert(code == 1 and string.find(out, "double-cast", 1, true) ~= nil, `{snippet}: {out}`)
			end)
		end
	end)

	test("budget exits 1 on forbidden API token including shared['x']", function()
		for _, snippet in
			{
				"x:InvokeClient()",
				"RemoteFunction",
				"_G.a = 1",
				"shared.a = 1",
				'shared["a"] = 1',
				"getfenv()",
				"setfenv()",
				"loadstring('')",
				'loadstring "return 1"',
				'Instance.new("RemoteFunction")',
				'Instance.new("InvokeClient")',
				"shared",
			}
		do
			withSandbox({
				["packages/core/src/init.luau"] = "--!strict\nlocal _ = " .. snippet .. "\n",
			}, function(code, out)
				assert(code == 1 and string.find(out, "forbidden", 1, true) ~= nil, `{snippet}: {out}`)
			end)
		end
	end)

	test("budget exits 1 on SLOC cap violation", function()
		withSandbox({
			["packages/replay/src/init.luau"] = "--!strict\n" .. string.rep("local _ = 1\n", 701),
		}, function(code, out)
			assert(code == 1 and string.find(out, "701 SLOC (cap 700)", 1, true) ~= nil, out)
		end)
	end)

	test("budget exits 1 on file cap violation including test package", function()
		local files: { [string]: string } = {}
		for i = 1, 6 do
			files[`packages/test/src/f{i}.luau`] = "--!strict\nreturn {}\n"
		end
		withSandbox(files, function(code, out)
			assert(code == 1 and string.find(out, "cap 5", 1, true) ~= nil, out)
		end)
	end)

	test("budget catches interpolated strings, long-bracket comment tricks, and type function if-exprs", function()
		withSandbox({
			["packages/core/src/init.luau"] = "--!strict\nlocal _ = `{_G.a :: any}`\nreturn {}\n",
		}, function(code, out)
			assert(
				code == 1 and string.find(out, "_G", 1, true) ~= nil and string.find(out, "any", 1, true) ~= nil,
				out
			)
		end)

		withSandbox({
			["packages/core/src/init.luau"] = "--!strict\nlocal _ = `{(1 :: unknown) :: number}`\nreturn {}\n",
		}, function(code, out)
			assert(code == 1 and string.find(out, "double-cast", 1, true) ~= nil, out)
		end)

		withSandbox({
			["packages/core/src/init.luau"] = "--!strict\nlocal _ = [=[ --[[ ]=]\nlocal _b = _G.a\nreturn {}\n",
		}, function(code, out)
			assert(code == 1 and string.find(out, "_G", 1, true) ~= nil, out)
		end)

		withSandbox({
			["packages/core/src/init.luau"] = "--!strict\nlocal _ = `a\n` .. tostring(_G.a)\nreturn {}\n",
		}, function(code, out)
			assert(code == 1 and string.find(out, "_G", 1, true) ~= nil, out)
		end)

		withSandbox({
			["packages/replay/src/init.luau"] = "--!strict\ntype function F(t: type): type\n\treturn if t:is('table') then t else types.never\nend\n"
				.. string.rep("local _ = 1\n", 701),
		}, function(code, out)
			assert(code == 1 and string.find(out, "701 SLOC (cap 700)", 1, true) ~= nil, out)
		end)

		withSandbox({
			["packages/core/src/init.luau"] = "--!strict\r\nreturn {}\r\n",
		}, function(code, out)
			assert(code == 0, out)
		end)

		-- Wrapped if-expression and multi-line for..do inside type function still count trailing SLOC
		withSandbox({
			["packages/replay/src/init.luau"] = "--!strict\n"
				.. "type function F(t: type): type\n"
				.. "\tlocal r =\n\t\tif t:is('table') then t else types.never\n"
				.. "\tfor _ in\n\t\tt:properties()\n\tdo\n\tend\n"
				.. "\treturn r\nend\n"
				.. string.rep("local _ = 1\n", 701),
		}, function(code, out)
			assert(code == 1 and string.find(out, "701 SLOC (cap 700)", 1, true) ~= nil, out)
		end)

		-- Optional unknown double-cast and backslash-continued forbidden literal are rejected
		withSandbox({
			["packages/core/src/init.luau"] = "--!strict\nlocal x: any = 1\nlocal _ = (x :: unknown?) :: number\nreturn {}\n",
		}, function(code, out)
			assert(code == 1 and string.find(out, "double-cast", 1, true) ~= nil, out)
		end)

		withSandbox({
			["packages/core/src/init.luau"] = '--!strict\nlocal _ = Instance.new("Remote\\\nFunction")\nreturn {}\n',
		}, function(code, out)
			assert(code == 1 and string.find(out, "forbidden", 1, true) ~= nil, out)
		end)

		-- Unbalanced type block fails closed at EOF
		withSandbox({
			["packages/core/src/init.luau"] = "--!strict\ntype function F(t: type): type\n\treturn t\n",
		}, function(code, out)
			assert(code == 1 and string.find(out, "unbalanced type declaration", 1, true) ~= nil, out)
		end)
	end)
end
