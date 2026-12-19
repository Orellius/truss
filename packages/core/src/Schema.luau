--!strict

-- Composable runtime validation schemas with automatic Luau New Type Solver
-- inference via user-defined type functions (`Infer`, `InferStruct`,
-- `InferUnion`). Intentionally exposes no untyped `anyTable` combinator.

local Runtime = require("./Runtime")

export type State = {
	depth: number,
	nodes: number,
	maxDepth: number,
	maxNodes: number,
}

export type Schema<T> = {
	read kind: string,
	read check: (value: unknown) -> (boolean, T | string),
	read encode: ((value: T) -> unknown)?,
	read _check: (value: unknown, state: State?) -> (boolean, T | string),
	read _type: (value: T) -> T,
}

export type AnySchema = Schema<any> -- truss-any: heterogeneous field and variant collections

export type NumberOptions = {
	read min: number?,
	read max: number?,
	read allowNonFinite: boolean?,
}

export type StringOptions = {
	read min: number?,
	read max: number?,
	read rawBytes: boolean?,
	read pattern: string?,
}

export type Vector3Options = {
	read maxMagnitude: number?,
	read allowNonFinite: boolean?,
}

export type CFrameOptions = {
	read maxPosition: number?,
	read allowNonFinite: boolean?,
}

export type BufferOptions = {
	read min: number?,
	read max: number?,
}

export type DepthOptions = {
	read maxDepth: number?,
	read maxNodes: number?,
}

export type SequenceOptions = {
	read min: number?,
	read max: number?,
	read maxDepth: number?,
	read maxNodes: number?,
}

type UnknownMap = { [unknown]: unknown }

-- Extracts the validated output type `T` from a `Schema<T>`.
-- Example: `export type Buy = Schema.Infer<typeof(BuySchema)>`
-- selene: allow(undefined_variable)
export type function Infer(schemaType: type): type
	if schemaType:is("table") then
		local carrier = schemaType:readproperty(types.singleton("_type"))
		if carrier and carrier:is("function") then
			local head = carrier:returns().head
			if head and head[1] then
				return head[1]
			end
		end
	end
	return types.never
end

-- Infers a read-only struct type from a map of `{ [field]: Schema<T> }`.
-- selene: allow(undefined_variable)
export type function InferStruct(fieldsType: type): type
	if fieldsType:is("generic") then
		return types.never
	end
	if not fieldsType:is("table") then
		error("Schema.struct: expected a table mapping field names to Schemas")
	end
	if fieldsType:indexer() ~= nil then
		error("Schema.struct: fields must use named string keys")
	end
	local output = types.newtable()
	for key, prop in fieldsType:properties() do
		local fieldSchema = prop.read
		if fieldSchema and fieldSchema:is("table") then
			local carrier = fieldSchema:readproperty(types.singleton("_type"))
			if carrier and carrier:is("function") then
				local head = carrier:returns().head
				if head and head[1] then
					output:setreadproperty(key, head[1])
					continue
				end
			end
		end
		error("Schema.struct: every field must be a Schema")
	end
	return output
end

-- Infers the union of output types from an array of `Schema<T>` variants.
-- selene: allow(undefined_variable)
export type function InferUnion(variantsType: type): type
	if variantsType:is("generic") then
		return types.never
	end
	if not variantsType:is("table") then
		error("Schema.union: expected a non-empty array of Schemas")
	end
	local members: { type } = {}

	local function collect(node: type)
		if node:is("union") then
			for _, component in node:components() do
				collect(component)
			end
			return
		end
		if node:is("table") then
			local carrier = node:readproperty(types.singleton("_type"))
			if carrier and carrier:is("function") then
				local head = carrier:returns().head
				if head and head[1] then
					table.insert(members, head[1])
					return
				end
			end
		end
		error("Schema.union: every variant must be a Schema")
	end

	if next(variantsType:properties()) ~= nil then
		error("Schema.union: variants must be an array without named keys")
	end
	local indexer = variantsType:indexer()
	if indexer then
		collect(indexer.readresult)
	end

	if #members == 0 then
		error("Schema.union: expected a non-empty array of Schemas")
	end
	return types.unionof(table.unpack(members))
end

local DEFAULT_STRING_MAX_BYTES = 256
local DEFAULT_MAX_DEPTH = 8
local DEFAULT_MAX_NODES = 256

local function checkRange(value: number, min: number?, max: number?, label: string): string?
	if min ~= nil and (value ~= value or value < min) then
		return `{label} < {min}`
	end
	if max ~= nil and (value ~= value or value > max) then
		return `{label} > {max}`
	end
	return nil
end

local function makeSchema<T>(
	kind: string,
	check: (value: unknown, state: State?) -> (boolean, T | string),
	encode: ((value: T) -> unknown)?
): Schema<T>
	local function publicCheck(value: unknown): (boolean, T | string)
		return check(value, nil)
	end
	local function carrier(value: T): T
		return value
	end
	return table.freeze({
		kind = kind,
		check = publicCheck,
		encode = encode,
		_check = check,
		_type = carrier,
	})
end

local function makeFromError<T>(kind: string, validate: (value: unknown) -> string?): Schema<T>
	return makeSchema(kind, function(value: unknown): (boolean, T | string)
		local err = validate(value)
		if err ~= nil then
			return false, err
		end
		return true, value :: T
	end)
end

local function makePredicate<T>(kind: string, test: (value: unknown) -> boolean, errorMessage: string): Schema<T>
	return makeFromError(kind, function(value: unknown): string?
		if test(value) then
			return nil
		end
		return errorMessage
	end)
end

local function makeTableSchema<T>(
	kind: string,
	options: DepthOptions?,
	validateTable: (tbl: UnknownMap, state: State) -> (boolean, T | string)
): Schema<T>
	local optionDepth = if options ~= nil then options.maxDepth else nil
	local optionNodes = if options ~= nil then options.maxNodes else nil

	return makeSchema(kind, function(value: unknown, parentState: State?): (boolean, T | string)
		if type(value) ~= "table" or getmetatable(value :: UnknownMap) ~= nil then
			return false, "expected plain table"
		end

		local state: State = parentState
			or {
				depth = 0,
				nodes = 0,
				maxDepth = optionDepth or DEFAULT_MAX_DEPTH,
				maxNodes = optionNodes or DEFAULT_MAX_NODES,
			}

		local prevDepth = state.depth
		local prevMaxDepth = state.maxDepth
		local prevMaxNodes = state.maxNodes

		state.depth = prevDepth + 1
		state.nodes += 1
		if optionDepth ~= nil then
			state.maxDepth = math.min(prevMaxDepth, optionDepth)
		end
		if optionNodes ~= nil then
			state.maxNodes = math.min(prevMaxNodes, optionNodes)
		end

		local ok: boolean
		local result: T | string
		if state.depth > state.maxDepth then
			ok, result = false, "maxDepth exceeded"
		elseif state.nodes > state.maxNodes then
			ok, result = false, "maxNodes exceeded"
		else
			ok, result = validateTable(value :: UnknownMap, state)
		end

		state.depth = prevDepth
		state.maxDepth = prevMaxDepth
		state.maxNodes = prevMaxNodes
		return ok, result
	end)
end

local function checkContainerChild(
	childSchema: AnySchema,
	rawValue: unknown,
	state: State,
	copy: UnknownMap?,
	source: UnknownMap,
	key: unknown
): (string?, UnknownMap?)
	state.nodes += 1
	if state.nodes > state.maxNodes then
		return "maxNodes exceeded", copy
	end

	local ok, parsed = childSchema._check(rawValue, state)
	if not ok then
		return `[{key}]: {parsed}`, copy
	end

	if parsed ~= rawValue then
		local target = copy or table.clone(source)
		target[key] = parsed
		return nil, target
	end

	return nil, copy
end

local Schema = {}

-- Matches `nil` only.
function Schema.void(): Schema<nil>
	return makePredicate("void", function(value: unknown): boolean
		return value == nil
	end, "expected nil") :: Schema<nil>
end

-- Matches booleans (`true` or `false`).
function Schema.bool(): Schema<boolean>
	return makePredicate("bool", function(value: unknown): boolean
		return type(value) == "boolean"
	end, "expected boolean") :: Schema<boolean>
end

-- Matches finite numbers by default; set `allowNonFinite = true` to permit NaN/inf.
function Schema.number(options: NumberOptions?): Schema<number>
	local allowNonFinite = options ~= nil and options.allowNonFinite == true
	local min = if options ~= nil then options.min else nil
	local max = if options ~= nil then options.max else nil

	return makeFromError("number", function(value: unknown): string?
		if type(value) ~= "number" then
			return "expected finite number"
		end
		if not allowNonFinite and not Runtime.isFiniteNumber(value) then
			return "expected finite number"
		end
		return checkRange(value, min, max, "number")
	end) :: Schema<number>
end

-- Matches finite integers optionally bounded to `[min, max]`.
function Schema.int(min: number?, max: number?): Schema<number>
	return makeFromError("int", function(value: unknown): string?
		if not Runtime.isFiniteNumber(value) then
			return "expected int"
		end
		local num = value :: number
		if math.floor(num) ~= num then
			return "expected int"
		end
		return checkRange(num, min, max, "int")
	end) :: Schema<number>
end

-- Matches strings up to a mandatory finite `max` byte length (default 256).
-- Validates UTF-8 via `utf8.len` unless `rawBytes = true`.
function Schema.string(options: StringOptions?): Schema<string>
	local min = if options ~= nil then options.min else nil
	local maxLength = if options ~= nil and options.max ~= nil then options.max else DEFAULT_STRING_MAX_BYTES
	local rawBytes = options ~= nil and options.rawBytes == true
	local pattern = if options ~= nil then options.pattern else nil

	assert(Runtime.isFiniteNonNegative(maxLength), "Schema.string: max must be finite >= 0")

	return makeFromError("string", function(value: unknown): string?
		if type(value) ~= "string" then
			return "expected string"
		end
		local lengthErr = checkRange(#value, min, maxLength, "len")
		if lengthErr ~= nil then
			return lengthErr
		end
		if not rawBytes and utf8.len(value) == nil then
			return "invalid UTF-8"
		end
		if pattern ~= nil and string.match(value, pattern) == nil then
			return "pattern mismatch"
		end
		return nil
	end) :: Schema<string>
end

-- Matches identifier keys of length 1..32 matching `^[%w_%-]+$`.
function Schema.key(): Schema<string>
	return Schema.string({ min = 1, max = 32, pattern = "^[%w_%-]+$" })
end

-- Matches a single exact value (`==`). `NaN` is rejected at definition time.
function Schema.literal<T>(expected: T): Schema<T>
	assert(expected == expected, "Schema.literal: NaN unsupported")
	return makePredicate("literal", function(value: unknown): boolean
		return value == expected
	end, "literal mismatch") :: Schema<T>
end

-- Matches any value present in `values`.
function Schema.oneOf<T>(values: { T }): Schema<T>
	local lookup: { [unknown]: boolean } = {}
	for _, entry in values do
		lookup[entry] = true
	end
	return makePredicate("oneOf", function(value: unknown): boolean
		return value ~= nil and lookup[value] == true
	end, "value not in set") :: Schema<T>
end

-- Matches `Vector3` values, rejecting NaN/inf components by default.
function Schema.vec3(options: Vector3Options?): Schema<Vector3>
	local maxMagnitude = if options ~= nil then options.maxMagnitude else nil
	local allowNonFinite = options ~= nil and options.allowNonFinite == true

	return makePredicate("vec3", function(value: unknown): boolean
		if typeof(value) ~= "Vector3" then
			return false
		end
		if not allowNonFinite then
			if
				not (
					Runtime.isFiniteNumber(value.X)
					and Runtime.isFiniteNumber(value.Y)
					and Runtime.isFiniteNumber(value.Z)
				)
			then
				return false
			end
		end
		return maxMagnitude == nil or value.Magnitude <= maxMagnitude
	end, "invalid Vector3") :: Schema<Vector3>
end

-- Matches `CFrame` values, rejecting NaN/inf components by default.
function Schema.cframe(options: CFrameOptions?): Schema<CFrame>
	local maxPosition = if options ~= nil then options.maxPosition else nil
	local allowNonFinite = options ~= nil and options.allowNonFinite == true

	return makePredicate("cframe", function(value: unknown): boolean
		if typeof(value) ~= "CFrame" then
			return false
		end
		if not allowNonFinite then
			for _, component in { value:GetComponents() } do
				if not Runtime.isFiniteNumber(component) then
					return false
				end
			end
		end
		return maxPosition == nil or value.Position.Magnitude <= maxPosition
	end, "invalid CFrame") :: Schema<CFrame>
end

-- Matches `buffer` values optionally bounded by byte length.
function Schema.buffer(options: BufferOptions?): Schema<buffer>
	local min = if options ~= nil then options.min else nil
	local max = if options ~= nil then options.max else nil

	return makeFromError("buffer", function(value: unknown): string?
		if typeof(value) ~= "buffer" then
			return "expected buffer"
		end
		return checkRange(buffer.len(value), min, max, "buf")
	end) :: Schema<buffer>
end

-- Matches Roblox `Instance` values inheriting from `className` (and optionally
-- descending from `root`).
function Schema.instance(className: string, root: Instance?): Schema<Instance>
	return makePredicate("instance", function(value: unknown): boolean
		if typeof(value) ~= "Instance" then
			return false
		end
		if not value:IsA(className) then
			return false
		end
		return root == nil or value:IsDescendantOf(root)
	end, `expected {className}`) :: Schema<Instance>
end

-- Accepts `nil` in addition to `inner`. Preserves `inner.encode` when present.
function Schema.optional<T>(inner: Schema<T>): Schema<T?>
	local innerEncode = inner.encode
	local encode: ((value: T?) -> unknown)? = nil
	if innerEncode ~= nil then
		encode = function(value: T?): unknown
			if value == nil then
				return nil
			end
			return innerEncode(value)
		end
	end

	return makeSchema("optional", function(value: unknown, state: State?): (boolean, T? | string)
		if value == nil then
			return true, nil
		end
		return inner._check(value, state)
	end, encode) :: Schema<T?>
end

-- Alias of `Schema.optional`.
Schema.nullable = Schema.optional

-- Matches dense, 1-indexed arrays with no metatable.
function Schema.array<T>(itemSchema: Schema<T>, options: SequenceOptions?): Schema<{ T }>
	local min = if options ~= nil then options.min else nil
	local max = if options ~= nil then options.max else nil

	return makeTableSchema(
			"array",
			options,
			function(tbl: UnknownMap, state: State): (boolean, { T } | string)
				local length = #(tbl :: { unknown })
				local cap = math.min(state.maxNodes - state.nodes, max or math.huge)
				if length > cap then
					return false, "sparse or oversized array"
				end

				local count = 0
				for key in tbl do
					if type(key) ~= "number" or key < 1 or key > length or key % 1 ~= 0 or count >= cap then
						return false, "sparse or oversized array"
					end
					count += 1
				end

				if count ~= length then
					return false, "sparse array"
				end

				local lengthErr = checkRange(length, min, max, "len")
				if lengthErr ~= nil then
					return false, lengthErr
				end

				local copy: UnknownMap? = nil
				for index = 1, length do
					local childErr: string?
					childErr, copy = checkContainerChild(itemSchema, tbl[index], state, copy, tbl, index)
					if childErr ~= nil then
						return false, childErr
					end
				end

				return true, (copy or tbl) :: { T }
			end
		) :: Schema<{ T }>
end

-- Matches plain-table maps, decoding keys and values into a fresh table so
-- overlapping key codecs cannot clobber entries. Rejects `nil`, `NaN`, and
-- duplicate decoded keys.
function Schema.map<K, V>(keySchema: Schema<K>, valueSchema: Schema<V>, options: SequenceOptions?): Schema<{ [K]: V }>
	local min = if options ~= nil then options.min else nil
	local max = if options ~= nil then options.max else nil
	local limit = max or math.huge

	return makeTableSchema(
			"map",
			options,
			function(tbl: UnknownMap, state: State): (boolean, { [K]: V } | string)
				local output: UnknownMap = {}
				local seenKeys: { [unknown]: boolean } = {}
				local count = 0

				for rawKey, rawValue in tbl do
					count += 1
					state.nodes += 1
					if count > limit then
						return false, `len > {limit}`
					end
					if state.nodes > state.maxNodes then
						return false, "maxNodes exceeded"
					end

					local keyOk, parsedKey = keySchema._check(rawKey, state)
					if not keyOk then
						return false, `key: {parsedKey}`
					end
					if parsedKey == nil or parsedKey ~= parsedKey or seenKeys[parsedKey] then
						return false, "key: invalid or duplicate"
					end

					local valueOk, parsedValue = valueSchema._check(rawValue, state)
					if not valueOk then
						return false, `value: {parsedValue}`
					end

					seenKeys[parsedKey] = true
					output[parsedKey] = parsedValue
				end

				local lengthErr = checkRange(count, min, max, "len")
				if lengthErr ~= nil then
					return false, lengthErr
				end

				return true, output :: { [K]: V }
			end
		) :: Schema<{ [K]: V }>
end

local function isSchemaObject(value: unknown): boolean
	return type(value) == "table" and type((value :: { [string]: unknown })._check) == "function"
end

-- Matches closed plain-table records (rejects unknown keys and metatables).
-- Output field types are inferred automatically via `InferStruct<Fields>`.
function Schema.struct<Fields>(fields: Fields, options: DepthOptions?): Schema<InferStruct<Fields>>
	assert(type(fields) == "table", "Schema.struct: fields must be a table")
	local fieldMap = table.clone(fields :: { [string]: AnySchema })
	local sortedKeys: { string } = {}
	for key, fieldSchema in fieldMap do
		assert(type(key) == "string" and isSchemaObject(fieldSchema), `Schema.struct: invalid field '{key}'`)
		table.insert(sortedKeys, key)
	end
	table.sort(sortedKeys)

	return makeTableSchema(
		"struct",
		options,
		function(tbl: UnknownMap, state: State): (boolean, InferStruct<Fields> | string)
			for key in tbl do
				if type(key) ~= "string" or fieldMap[key] == nil then
					return false, `unknown key '{key}'`
				end
			end

			local copy: UnknownMap? = nil
			for _, key in sortedKeys do
				local childErr: string?
				childErr, copy = checkContainerChild(fieldMap[key], tbl[key], state, copy, tbl, key)
				if childErr ~= nil then
					return false, childErr
				end
			end

			return true, (copy or tbl) :: any -- truss-any: validated struct matches InferStruct<Fields>
		end
	)
end

-- Matches the first variant schema that succeeds.
-- Output union type is inferred automatically via `InferUnion<Variants>`.
function Schema.union<Variants>(variants: Variants): Schema<InferUnion<Variants>>
	assert(type(variants) == "table", "Schema.union: variants must be a table")
	local variantList = table.clone(variants :: { AnySchema })
	local count = 0
	for index, variant in variantList do
		assert(
			type(index) == "number" and index >= 1 and index <= #variantList and index % 1 == 0,
			`Schema.union: invalid key '{index}'`
		)
		assert(isSchemaObject(variant), `Schema.union: invalid variant #{index}`)
		count += 1
	end
	assert(count > 0 and count == #variantList, "Schema.union: variants must be a non-empty dense array")
	return makeSchema("union", function(value: unknown, state: State?): (boolean, InferUnion<Variants> | string)
		for _, variant in variantList do
			local ok, result = variant._check(value, state)
			if ok then
				return true, result
			end
		end
		return false, "no union variant matched"
	end)
end

-- Applies an extra predicate after `inner` succeeds. Preserves `inner.encode`.
function Schema.refine<T>(inner: Schema<T>, predicate: (value: T) -> boolean, errorMessage: string?): Schema<T>
	local message = errorMessage or "refinement failed"
	return makeSchema("refine", function(value: unknown, state: State?): (boolean, T | string)
		local ok, result = inner._check(value, state)
		if not ok then
			return false, result :: string
		end
		if not predicate(result :: T) then
			return false, message
		end
		return true, result
	end, inner.encode) :: Schema<T>
end

-- Transforms between a validated wire representation `W` and domain type `T`.
function Schema.codec<W, T>(wire: Schema<W>, decode: (raw: W) -> (boolean, T | string), encode: (value: T) -> W): Schema<T>
	local function encodeAndVerify(value: T): unknown
		local raw = encode(value)
		local ok, reason = wire.check(raw)
		assert(ok, `Schema.codec: invalid wire: {reason}`)
		return raw
	end

	return makeSchema("codec", function(value: unknown, state: State?): (boolean, T | string)
		local ok, raw = wire._check(value, state)
		if not ok then
			return false, raw :: string
		end
		return decode(raw :: W)
	end, encodeAndVerify) :: Schema<T>
end

return table.freeze(Schema)
