--!strict

-- Hard repository guard enforcing package executable SLOC caps (excluding blank
-- lines, comments, and `type` / `export type` / `type function` declarations),
-- file caps, strict headers, `any` and double-cast ceilings, and forbidden APIs.

local fs = require("@lune/fs")
local process = require("@lune/process")

type PackageLimit = {
	name: string,
	maxSloc: number,
	maxFiles: number,
}

type ForbiddenRule = {
	label: string,
	pattern: string,
}

type LexState = {
	blockCommentLevel: number?,
	longStringLevel: number?,
	quote: string?,
	interpBraces: { number },
	pendingLiteral: string?,
}

local LIMITS: { PackageLimit } = {
	{ name = "core", maxSloc = 2000, maxFiles = 9 },
	{ name = "test", maxSloc = 600, maxFiles = 5 },
	{ name = "sim", maxSloc = 900, maxFiles = 6 },
	{ name = "replay", maxSloc = 700, maxFiles = 5 },
}

local ANY_ALLOWLIST: { [string]: boolean } = {
	["Schema.luau"] = true,
	["Net.luau"] = true,
}

local MAX_ANY_TOTAL = 4

local FORBIDDEN_PATTERNS: { ForbiddenRule } = {
	{ label = "InvokeClient", pattern = "InvokeClient" },
	{ label = "RemoteFunction", pattern = "RemoteFunction" },
	{ label = "_G", pattern = "[^%w_%.%:]_G[^%w_]" },
	{ label = "shared", pattern = "[^%w_%.%:]shared[^%w_]" },
	{ label = "getfenv", pattern = "[^%w_%.%:]getfenv[^%w_]" },
	{ label = "setfenv", pattern = "[^%w_%.%:]setfenv[^%w_]" },
	{ label = "loadstring", pattern = "[^%w_%.%:]loadstring[^%w_]" },
}

local FORBIDDEN_LITERALS: { string } = {
	"RemoteFunction",
	"InvokeClient",
}

local function collectLuauFiles(dir: string, out: { string })
	local entries = fs.readDir(dir)
	table.sort(entries)
	for _, entry in entries do
		local full = `{dir}/{entry}`
		if fs.isDir(full) then
			collectLuauFiles(full, out)
		elseif string.sub(entry, -5) == ".luau" then
			table.insert(out, full)
		end
	end
end

local function baseName(path: string): string
	return string.match(path, "([^/]+)$") or path
end

local function matchLongBracket(line: string, startIndex: number): number?
	if string.sub(line, startIndex, startIndex) ~= "[" then
		return nil
	end
	local eqEnd = startIndex + 1
	while string.sub(line, eqEnd, eqEnd) == "=" do
		eqEnd += 1
	end
	if string.sub(line, eqEnd, eqEnd) == "[" then
		return eqEnd - startIndex - 1
	end
	return nil
end

-- Strips comments and quoted/long-bracket string literals while keeping
-- `{expr}` segments inside backtick interpolated strings visible for scanning,
-- and returns collected raw string literal contents for forbidden-API checks.
local function scanLine(line: string, state: LexState): (string, { string })
	local parts: { string } = {}
	local literals: { string } = {}
	local len = #line
	local i = 1

	local function flushLiteral(chunk: string)
		if state.pendingLiteral ~= nil then
			table.insert(literals, state.pendingLiteral .. chunk)
			state.pendingLiteral = nil
		else
			table.insert(literals, chunk)
		end
	end

	local function readQuoted(quote: string)
		local litStart = i
		while i <= len do
			local cur = string.sub(line, i, i)
			if cur == "\\" then
				if i == len then
					local chunk = string.sub(line, litStart, i - 1)
					state.pendingLiteral = (state.pendingLiteral or "") .. chunk
					i += 1
					return
				end
				i += 2
			elseif quote == "`" and cur == "{" then
				flushLiteral(string.sub(line, litStart, i - 1))
				table.insert(parts, " ")
				table.insert(state.interpBraces, 1)
				state.quote = nil
				i += 1
				return
			elseif cur == quote then
				flushLiteral(string.sub(line, litStart, i - 1))
				state.quote = nil
				i += 1
				return
			else
				i += 1
			end
		end
		local chunk = string.sub(line, litStart, len)
		state.pendingLiteral = (state.pendingLiteral or "") .. chunk .. "\n"
	end

	while i <= len do
		if state.blockCommentLevel ~= nil then
			local closer = "]" .. string.rep("=", state.blockCommentLevel) .. "]"
			local _, closeEnd = string.find(line, closer, i, true)
			if closeEnd == nil then
				return table.concat(parts), literals
			end
			state.blockCommentLevel = nil
			i = closeEnd + 1
		elseif state.longStringLevel ~= nil then
			local closer = "]" .. string.rep("=", state.longStringLevel) .. "]"
			local closeStart, closeEnd = string.find(line, closer, i, true)
			if closeStart == nil or closeEnd == nil then
				table.insert(literals, string.sub(line, i, len))
				return table.concat(parts), literals
			end
			table.insert(literals, string.sub(line, i, closeStart - 1))
			state.longStringLevel = nil
			i = closeEnd + 1
		elseif state.quote ~= nil then
			readQuoted(state.quote)
		else
			local ch = string.sub(line, i, i)
			if ch == "-" and string.sub(line, i + 1, i + 1) == "-" then
				local openLevel = matchLongBracket(line, i + 2)
				if openLevel ~= nil then
					state.blockCommentLevel = openLevel
					i += 4 + openLevel
				else
					break
				end
			elseif ch == "[" then
				local openLevel = matchLongBracket(line, i)
				if openLevel ~= nil then
					table.insert(parts, '""')
					state.longStringLevel = openLevel
					i += 2 + openLevel
				else
					table.insert(parts, ch)
					i += 1
				end
			elseif ch == '"' or ch == "'" or ch == "`" then
				table.insert(parts, '""')
				state.quote = ch
				i += 1
				readQuoted(ch)
			elseif ch == "{" and #state.interpBraces > 0 then
				state.interpBraces[#state.interpBraces] += 1
				table.insert(parts, ch)
				i += 1
			elseif ch == "}" and #state.interpBraces > 0 then
				local top = state.interpBraces[#state.interpBraces] - 1
				if top == 0 then
					table.remove(state.interpBraces)
					table.insert(parts, " ")
					state.quote = "`"
					i += 1
					readQuoted("`")
				else
					state.interpBraces[#state.interpBraces] = top
					table.insert(parts, ch)
					i += 1
				end
			else
				table.insert(parts, ch)
				i += 1
			end
		end
	end

	return table.concat(parts), literals
end

local function countWord(code: string, word: string): number
	local padded = ` {code} `
	local pattern = `[^%w_]{word}[^%w_]`
	local count = 0
	local pos = 1
	while true do
		local _, matchEnd = string.find(padded, pattern, pos)
		if matchEnd == nil then
			break
		end
		count += 1
		pos = matchEnd
	end
	return count
end

local function countChar(code: string, target: string): number
	local count = 0
	for i = 1, #code do
		if string.sub(code, i, i) == target then
			count += 1
		end
	end
	return count
end

local function endsWithExprPrefix(trimmed: string): boolean
	if trimmed == "" then
		return false
	end
	if string.find(trimmed, "[=,(%[{]$") ~= nil or string.find(trimmed, "%.%.$") ~= nil then
		return true
	end
	return string.find(` {trimmed}`, "[^%w_]return$") ~= nil
		or string.find(` {trimmed}`, "[^%w_]and$") ~= nil
		or string.find(` {trimmed}`, "[^%w_]or$") ~= nil
		or string.find(` {trimmed}`, "[^%w_]not$") ~= nil
end

-- Counts `if` only when starting a statement (not `if ... then ... else ...`
-- expressions, including StyLua-wrapped lines after `=` or `return`).
local function countStatementIfs(trimmed: string, prevWasExprPrefix: boolean): number
	local count = 0
	local segIndex = 0
	for segment in string.gmatch(trimmed, "[^;]+") do
		segIndex += 1
		local clean = string.match(segment, "^%s*(.-)%s*$") or ""
		if (segIndex > 1 or not prevWasExprPrefix) and (string.match(clean, "^if[^%w_]") ~= nil or clean == "if") then
			count += 1
		end
	end
	return count
end

local function updateTypeFunctionDepth(
	trimmed: string,
	prevWasExprPrefix: boolean,
	awaitingLoopDo: number
): (number, number)
	local loops = countWord(trimmed, "for") + countWord(trimmed, "while")
	local dos = countWord(trimmed, "do")
	local totalAwaiting = awaitingLoopDo + loops
	local matchedLoopDos = math.min(totalAwaiting, dos)
	local standaloneDos = dos - matchedLoopDos
	local opens = countWord(trimmed, "function") + countStatementIfs(trimmed, prevWasExprPrefix) + loops + standaloneDos
	return opens - countWord(trimmed, "end"), totalAwaiting - matchedLoopDos
end

local function typeAliasContinues(trimmed: string, braceDepth: number, parenDepth: number): boolean
	if braceDepth > 0 or parenDepth > 0 then
		return true
	end
	local lastChar = string.sub(trimmed, -1)
	return lastChar == "=" or lastChar == "|" or lastChar == "&"
end

local failures: { string } = {}
local totalAny = 0

for _, limit in LIMITS do
	local srcDir = `packages/{limit.name}/src`
	if not fs.isDir(srcDir) then
		print(`[skip] {srcDir} (not created yet)`)
		continue
	end

	local files: { string } = {}
	collectLuauFiles(srcDir, files)

	local pkgSloc = 0
	local pkgTypeLines = 0
	local pkgLines = 0
	for _, path in files do
		local content = fs.readFile(path)
		local fileName = baseName(path)
		local lex: LexState = {
			blockCommentLevel = nil,
			longStringLevel = nil,
			quote = nil,
			interpBraces = {},
			pendingLiteral = nil,
		}
		local typeMode: ("alias" | "func")? = nil
		local typeBraceDepth = 0
		local typeParenDepth = 0
		local typeFuncDepth = 0
		local awaitingLoopDo = 0
		local prevTrimmed = ""
		local lastWasTypeAlias = false
		local strippedLines: { string } = {}
		local reportedDoubleCast = false
		local lineNo = 0

		for rawLine in string.gmatch(content .. "\n", "(.-)\n") do
			local cleanLine = string.gsub(rawLine, "\r$", "")
			lineNo += 1
			if lineNo == 1 and cleanLine == "" and content == "" then
				lineNo = 0
				break
			end
			if lineNo == 1 and cleanLine ~= "--!strict" then
				table.insert(failures, `{path}:1 must start with '--!strict'`)
			end

			local stripped, literals = scanLine(cleanLine, lex)
			table.insert(strippedLines, stripped)
			local trimmed = string.match(stripped, "^%s*(.-)%s*$") or ""

			if trimmed ~= "" then
				local isTypeLine = false
				local firstChar = string.sub(trimmed, 1, 1)

				if typeMode == nil then
					if
						string.match(trimmed, "^export%s+type%s+function%s+") ~= nil
						or string.match(trimmed, "^type%s+function%s+") ~= nil
					then
						isTypeLine = true
						lastWasTypeAlias = false
						typeFuncDepth, awaitingLoopDo = updateTypeFunctionDepth(trimmed, false, 0)
						if typeFuncDepth > 0 then
							typeMode = "func"
						end
					elseif
						string.match(trimmed, "^export%s+type%s+[%a_]") ~= nil
						or string.match(trimmed, "^type%s+[%a_]") ~= nil
						or (lastWasTypeAlias and (firstChar == "|" or firstChar == "&"))
					then
						isTypeLine = true
						typeBraceDepth = countChar(trimmed, "{") - countChar(trimmed, "}")
						typeParenDepth = countChar(trimmed, "(") - countChar(trimmed, ")")
						if typeAliasContinues(trimmed, typeBraceDepth, typeParenDepth) then
							typeMode = "alias"
							lastWasTypeAlias = false
						else
							lastWasTypeAlias = true
						end
					else
						lastWasTypeAlias = false
					end
				elseif typeMode == "func" then
					isTypeLine = true
					local delta: number
					delta, awaitingLoopDo =
						updateTypeFunctionDepth(trimmed, endsWithExprPrefix(prevTrimmed), awaitingLoopDo)
					typeFuncDepth += delta
					if typeFuncDepth <= 0 then
						typeMode = nil
						awaitingLoopDo = 0
					end
				else
					isTypeLine = true
					typeBraceDepth += countChar(trimmed, "{") - countChar(trimmed, "}")
					typeParenDepth += countChar(trimmed, "(") - countChar(trimmed, ")")
					if not typeAliasContinues(trimmed, typeBraceDepth, typeParenDepth) then
						typeMode = nil
						lastWasTypeAlias = true
					end
				end

				if isTypeLine then
					pkgTypeLines += 1
				else
					pkgSloc += 1
				end
				prevTrimmed = trimmed
			end

			local padded = ` {stripped} `
			local anyHits = countWord(stripped, "any")
			if anyHits > 0 then
				totalAny += anyHits
				if not ANY_ALLOWLIST[fileName] then
					table.insert(failures, `{path}:{lineNo} uses 'any' outside Schema.luau or Net.luau`)
				elseif string.find(cleanLine, "-- truss-any:", 1, true) == nil then
					table.insert(failures, `{path}:{lineNo} uses 'any' without '-- truss-any:' reason`)
				end
			end

			if string.find(padded, "::[%s%(]*unknown[%s%?%)]*::") ~= nil then
				reportedDoubleCast = true
				table.insert(failures, `{path}:{lineNo} contains forbidden ':: unknown ::' double-cast`)
			end

			for _, rule in FORBIDDEN_PATTERNS do
				if string.find(padded, rule.pattern) ~= nil then
					table.insert(failures, `{path}:{lineNo} contains forbidden token '{rule.label}'`)
				end
			end

			for _, literal in literals do
				for _, forbidden in FORBIDDEN_LITERALS do
					if string.find(literal, forbidden, 1, true) ~= nil then
						table.insert(failures, `{path}:{lineNo} contains forbidden string '{forbidden}'`)
					end
				end
			end
		end

		if not reportedDoubleCast then
			local joined = table.concat(strippedLines, "\n")
			if string.find(joined, "::[%s%(]*unknown[%s%?%)]*::") ~= nil then
				table.insert(failures, `{path} contains forbidden multi-line ':: unknown ::' double-cast`)
			end
		end

		if lex.pendingLiteral ~= nil then
			for _, forbidden in FORBIDDEN_LITERALS do
				if string.find(lex.pendingLiteral, forbidden, 1, true) ~= nil then
					table.insert(failures, `{path} contains forbidden string '{forbidden}'`)
				end
			end
		end

		if typeMode ~= nil or typeFuncDepth > 0 or awaitingLoopDo > 0 then
			table.insert(failures, `{path} has unbalanced type declaration at EOF (cannot bypass SLOC check)`)
		end

		if lineNo == 0 then
			table.insert(failures, `{path}:1 must start with '--!strict'`)
		end
		if string.sub(content, -1) == "\n" then
			lineNo -= 1
		end
		pkgLines += lineNo
	end

	local overCap = pkgSloc > limit.maxSloc or #files > limit.maxFiles
	local tag = if overCap then "fail" else "ok"
	print(
		`[{tag}]   {srcDir}: {pkgSloc}/{limit.maxSloc} SLOC ({pkgTypeLines} type, {pkgLines} total), {#files}/{limit.maxFiles} files`
	)
	if pkgSloc > limit.maxSloc then
		table.insert(failures, `{srcDir} has {pkgSloc} SLOC (cap {limit.maxSloc})`)
	end
	if #files > limit.maxFiles then
		table.insert(failures, `{srcDir} has {#files} files (cap {limit.maxFiles})`)
	end
end

if totalAny > MAX_ANY_TOTAL then
	table.insert(failures, `total 'any' count is {totalAny} (cap {MAX_ANY_TOTAL})`)
else
	print(`[ok]   any count: {totalAny}/{MAX_ANY_TOTAL}`)
end

if #failures > 0 then
	print("")
	for _, msg in failures do
		print(`[fail] {msg}`)
	end
	process.exit(1)
end

print("[pass] Truss budget check passed")
