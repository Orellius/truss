--!strict

-- Rollback-safe, typed attribute packer calibrated to verified Roblox Server
-- Authority limits (Studio 0.751.0.7511587):
--   - Max 64 attributes per Instance
--   - Max 50 bytes per attribute name
--   - Max 50 bytes per string attribute value (raw byte length, not codepoints)
--   - Max 1024 bytes total serialized attribute payload per Instance
--   - No `buffer` attributes; `number` preserves exact 53-bit integers
--
-- Bit-level fields (`bool`, `uint`, `int`, `fixed`) are packed into 32-bit
-- unsigned `bit32` words stored in `number` attributes (`{prefix}w0`, ...).
-- Remaining fields are stored in compact attributes (`{prefix}a0`, ...).

export type MockAttributeStore = {
	read GetAttribute: (self: MockAttributeStore, name: string) -> unknown,
	read SetAttribute: (self: MockAttributeStore, name: string, value: unknown) -> (),
	read GetAttributes: (self: MockAttributeStore) -> { [string]: unknown },
}

export type AttributeStore = Instance | MockAttributeStore

export type FieldKind = "bool" | "uint" | "int" | "fixed" | "number" | "string" | "vec3" | "cframe"

export type FieldSpec<T> = {
	read _field: true,
	read kind: FieldKind,
	read bits: number?,
	read scale: number?,
	read maxBytes: number?,
	read default: unknown,
	read _type: (value: T) -> T,
}

export type StateOptions = {
	read prefix: string?,
}

export type FieldLayout = {
	read name: string,
	read kind: FieldKind,
	read attribute: string,
	read wordIndex: number?,
	read bitOffset: number?,
	read bits: number?,
	read scale: number?,
	read maxBytes: number?,
	read default: unknown,
}

type RawField = {
	read _field: unknown,
	read kind: unknown,
	read bits: unknown,
	read scale: unknown,
	read maxBytes: unknown,
	read default: unknown,
}

-- Infers the full read-only snapshot type from a `State.define(fields)` map.
-- selene: allow(undefined_variable)
export type function InferState(fieldsType: type): type
	if fieldsType:is("generic") then
		return types.unknown
	end
	if not fieldsType:is("table") then
		error("State.define: fields must be a table of State field descriptors")
	end
	if fieldsType:indexer() ~= nil then
		error("State.define: fields must use named string keys")
	end
	local output = types.newtable()
	for key, prop in fieldsType:properties() do
		local spec = prop.read
		local marker = if spec and spec:is("table") then spec:readproperty(types.singleton("_field")) else nil
		local carrier = if spec and spec:is("table") then spec:readproperty(types.singleton("_type")) else nil
		if marker and marker:is("singleton") and marker:value() == true and carrier and carrier:is("function") then
			local head = carrier:returns().head
			if head and head[1] then
				output:setreadproperty(key, head[1])
				continue
			end
		end
		error("State.define: every field must be created by State.bool/uint/int/fixed/number/string/vec3/cframe")
	end
	return output
end

-- Infers the partial update patch type accepted by `schema.write(target, patch)`.
-- selene: allow(undefined_variable)
export type function PartialState(fieldsType: type): type
	if fieldsType:is("generic") then
		return types.unknown
	end
	if not fieldsType:is("table") then
		error("PartialState: fields must be a table of State field descriptors")
	end
	if fieldsType:indexer() ~= nil then
		error("PartialState: fields must use named string keys")
	end
	local output = types.newtable()
	for key, prop in fieldsType:properties() do
		local spec = prop.read
		local marker = if spec and spec:is("table") then spec:readproperty(types.singleton("_field")) else nil
		local carrier = if spec and spec:is("table") then spec:readproperty(types.singleton("_type")) else nil
		if marker and marker:is("singleton") and marker:value() == true and carrier and carrier:is("function") then
			local head = carrier:returns().head
			if head and head[1] then
				output:setreadproperty(key, types.optional(head[1]))
				continue
			end
		end
		error("PartialState: every field must be created by State.bool/uint/int/fixed/number/string/vec3/cframe")
	end
	return output
end

export type FieldAccessor<T> = {
	read get: (target: AttributeStore) -> T,
	read set: (target: AttributeStore, value: T) -> (),
}

export type BoundFieldAccessor<T> = {
	read get: () -> T,
	read set: (value: T) -> (),
}

-- Infers the O(N) table of typed per-field `{ get, set }` accessors for `schema.fields`.
-- Avoids Solver V2 function-intersection overload limits on large packed schemas.
-- selene: allow(undefined_variable)
export type function StateAccessors(targetType: type, fieldsType: type): type
	if targetType:is("generic") or fieldsType:is("generic") then
		return types.unknown
	end
	if not fieldsType:is("table") then
		error("StateAccessors: fields must be a table of State field descriptors")
	end
	if fieldsType:indexer() ~= nil then
		error("StateAccessors: fields must use named string keys")
	end
	local output = types.newtable()
	local bound = targetType:is("nil")
	for key, prop in fieldsType:properties() do
		local spec = prop.read
		local marker = if spec and spec:is("table") then spec:readproperty(types.singleton("_field")) else nil
		local carrier = if spec and spec:is("table") then spec:readproperty(types.singleton("_type")) else nil
		if marker and marker:is("singleton") and marker:value() == true and carrier and carrier:is("function") then
			local head = carrier:returns().head
			if head and head[1] then
				local accessor = types.newtable()
				local getArgs = if bound then {} else { targetType }
				local setArgs = if bound then { head[1] } else { targetType, head[1] }
				accessor:setreadproperty(
					types.singleton("get"),
					types.newfunction({ head = getArgs }, { head = { head[1] } })
				)
				accessor:setreadproperty(types.singleton("set"), types.newfunction({ head = setArgs }, { head = {} }))
				output:setreadproperty(key, accessor)
				continue
			end
		end
		error("StateAccessors: every field must be created by State.bool/uint/int/fixed/number/string/vec3/cframe")
	end
	return output
end

export type StateView<Fields> = {
	read target: AttributeStore,
	read fields: StateAccessors<nil, Fields>,
	read init: (self: StateView<Fields>) -> (),
	read read: (self: StateView<Fields>) -> InferState<Fields>,
	read write: (self: StateView<Fields>, patch: PartialState<Fields>) -> (),
}

export type StateSchema<Fields> = {
	read attributeCount: number,
	read estimatedBytes: number,
	read wordCount: number,
	read fieldNames: { string },
	read layouts: { [string]: FieldLayout },
	read fields: StateAccessors<AttributeStore, Fields>,
	read attributeOf: (field: string) -> string,
	read init: (target: AttributeStore) -> (),
	read read: (target: AttributeStore) -> InferState<Fields>,
	read write: (target: AttributeStore, patch: PartialState<Fields>) -> (),
	read bind: (target: AttributeStore) -> StateView<Fields>,
}

local MAX_ATTRIBUTES = 64
local MAX_NAME_BYTES = 50
local MAX_STRING_BYTES = 50
local MAX_PAYLOAD_BYTES = 1024
local WORD_BITS = 32
local ATTR_BASE_OVERHEAD = 6
local STRING_LENGTH_OVERHEAD = 4
local NUMBER_BYTES = 8
local VECTOR3_BYTES = 12
local CFRAME_BYTES = 50

local function isFinite(value: unknown): boolean
	return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function isIntInRange(value: unknown, min: number, max: number): boolean
	return isFinite(value)
		and math.floor(value :: number) == value
		and (value :: number) >= min
		and (value :: number) <= max
end

local VALID_FIELDS = setmetatable({} :: { [unknown]: boolean }, { __mode = "k" })

local function makeField<T>(spec: {
	read kind: FieldKind,
	read bits: number?,
	read scale: number?,
	read maxBytes: number?,
	read default: unknown,
}): FieldSpec<T>
	local function carrier(value: T): T
		return value
	end
	local frozen = table.freeze({
		_field = true :: true,
		kind = spec.kind,
		bits = spec.bits,
		scale = spec.scale,
		maxBytes = spec.maxBytes,
		default = spec.default,
		_type = carrier,
	})
	VALID_FIELDS[frozen] = true
	return frozen
end

local function getAttr(target: AttributeStore, name: string): unknown
	if typeof(target) == "Instance" then
		return (target :: Instance):GetAttribute(name)
	end
	return (target :: MockAttributeStore):GetAttribute(name)
end

local function setAttr(target: AttributeStore, name: string, value: unknown)
	if typeof(target) == "Instance" then
		(target :: Instance):SetAttribute(name, value)
		return
	end
	(target :: MockAttributeStore):SetAttribute(name, value)
end

local function encodePackedValue(layout: FieldLayout, value: unknown): number
	local kind = layout.kind
	if kind == "bool" then
		assert(type(value) == "boolean", `State: '{layout.name}' expects boolean`)
		return if value then 1 else 0
	end

	local bits = layout.bits :: number
	local span = 2 ^ bits
	if kind == "uint" then
		assert(isIntInRange(value, 0, span - 1), `State: '{layout.name}' out of uint({bits}) range`)
		return value :: number
	end

	local half = span / 2
	if kind == "int" then
		assert(isIntInRange(value, -half, half - 1), `State: '{layout.name}' out of int({bits}) range`)
		local num = value :: number
		return if num < 0 then num + span else num
	end

	-- `fixed`
	assert(isFinite(value), `State: '{layout.name}' expects finite number`)
	local scale = layout.scale :: number
	local scaled = math.round((value :: number) * scale)
	assert(scaled >= -half and scaled <= half - 1, `State: '{layout.name}' out of fixed({bits}, {scale}) range`)
	return if scaled < 0 then scaled + span else scaled
end

local function decodePackedValue(layout: FieldLayout, raw: number): unknown
	local kind = layout.kind
	if kind == "bool" then
		return raw ~= 0
	end
	if kind == "uint" then
		return raw
	end
	local bits = layout.bits :: number
	local span = 2 ^ bits
	local half = span / 2
	local signed = if raw >= half then raw - span else raw
	if kind == "int" then
		return signed
	end
	return signed / (layout.scale :: number)
end

local function validateDirectValue(layout: FieldLayout, value: unknown)
	local kind = layout.kind
	if kind == "number" then
		assert(type(value) == "number" and value == value, `State: '{layout.name}' expects non-NaN number`)
	elseif kind == "string" then
		local maxBytes = layout.maxBytes :: number
		assert(
			type(value) == "string" and #value <= maxBytes,
			`State: '{layout.name}' expects string <= {maxBytes} bytes`
		)
	elseif kind == "vec3" then
		assert(typeof(value) == "Vector3", `State: '{layout.name}' expects Vector3`)
	elseif kind == "cframe" then
		assert(typeof(value) == "CFrame", `State: '{layout.name}' expects CFrame`)
	end
end

local function readWord(target: AttributeStore, attrName: string, defaultWord: number): number
	local raw = getAttr(target, attrName)
	if type(raw) == "number" then
		return raw
	end
	return defaultWord
end

local function directValueBytes(layout: FieldLayout): number
	if layout.kind == "number" then
		return NUMBER_BYTES
	elseif layout.kind == "string" then
		return STRING_LENGTH_OVERHEAD + (layout.maxBytes :: number)
	elseif layout.kind == "vec3" then
		return VECTOR3_BYTES
	end
	return CFRAME_BYTES
end

local function isPackedKind(kind: FieldKind): boolean
	return kind == "bool" or kind == "uint" or kind == "int" or kind == "fixed"
end

local State = {}

State.MAX_ATTRIBUTES = MAX_ATTRIBUTES
State.MAX_NAME_BYTES = MAX_NAME_BYTES
State.MAX_STRING_BYTES = MAX_STRING_BYTES
State.MAX_PAYLOAD_BYTES = MAX_PAYLOAD_BYTES

-- 1-bit boolean packed into a shared 32-bit word attribute.
function State.bool(default: boolean?): FieldSpec<boolean>
	local val = if default ~= nil then default else false
	assert(type(val) == "boolean", "State.bool: default must be boolean")
	return makeField({ kind = "bool", bits = 1, default = val }) :: FieldSpec<boolean>
end

-- Unsigned integer (`1..32` bits) packed into a shared 32-bit word attribute.
function State.uint(bits: number, default: number?): FieldSpec<number>
	assert(isIntInRange(bits, 1, WORD_BITS), "State.uint: bits must be an integer in 1..32")
	local val = if default ~= nil then default else 0
	assert(isIntInRange(val, 0, 2 ^ bits - 1), `State.uint: default out of uint({bits}) range`)
	return makeField({ kind = "uint", bits = bits, default = val + 0 }) :: FieldSpec<number>
end

-- Signed two's-complement integer (`2..32` bits) packed into a 32-bit word attribute.
function State.int(bits: number, default: number?): FieldSpec<number>
	assert(isIntInRange(bits, 2, WORD_BITS), "State.int: bits must be an integer in 2..32")
	local half = 2 ^ (bits - 1)
	local val = if default ~= nil then default else 0
	assert(isIntInRange(val, -half, half - 1), `State.int: default out of int({bits}) range`)
	return makeField({ kind = "int", bits = bits, default = val + 0 }) :: FieldSpec<number>
end

-- Quantized signed fixed-point number (`2..32` bits, positive `scale`) packed
-- into a 32-bit word attribute. Example: `State.fixed(16, 100, 0)` stores
-- `[-327.68, 327.67]` at `0.01` resolution.
function State.fixed(bits: number, scale: number, default: number?): FieldSpec<number>
	assert(isIntInRange(bits, 2, WORD_BITS), "State.fixed: bits must be an integer in 2..32")
	assert(isFinite(scale) and scale > 0, "State.fixed: scale must be finite > 0")
	local val = if default ~= nil then default else 0
	assert(isFinite(val), "State.fixed: default must be finite number")
	local half = 2 ^ (bits - 1)
	local scaled = math.round(val * scale)
	assert(scaled >= -half and scaled <= half - 1, `State.fixed: default out of fixed({bits}, {scale}) range`)
	return makeField({
		kind = "fixed",
		bits = bits,
		scale = scale,
		default = (scaled / scale) + 0,
	}) :: FieldSpec<number>
end

-- Direct IEEE-754 `f64` attribute (rejects `NaN`).
function State.number(default: number?): FieldSpec<number>
	local val = if default ~= nil then default else 0
	assert(type(val) == "number" and val == val, "State.number: default must be a non-NaN number")
	return makeField({ kind = "number", default = val }) :: FieldSpec<number>
end

-- Direct `string` attribute capped at `maxBytes` (default `50`, max `50` bytes).
function State.string(maxBytes: number?, default: string?): FieldSpec<string>
	local limit = if maxBytes ~= nil then maxBytes else MAX_STRING_BYTES
	assert(isIntInRange(limit, 0, MAX_STRING_BYTES), "State.string: maxBytes must be an integer in 0..50")
	local val = if default ~= nil then default else ""
	assert(type(val) == "string" and #val <= limit, `State.string: default exceeds {limit} bytes`)
	return makeField({ kind = "string", maxBytes = limit, default = val }) :: FieldSpec<string>
end

-- Direct `Vector3` attribute.
function State.vec3(default: Vector3?): FieldSpec<Vector3>
	local val: unknown = default
	if val == nil then
		assert(type(Vector3) ~= "nil", "State.vec3: default required outside Roblox")
		val = Vector3.zero
	else
		assert(typeof(val) == "Vector3", "State.vec3: default must be Vector3")
	end
	return makeField({ kind = "vec3", default = val }) :: FieldSpec<Vector3>
end

-- Direct `CFrame` attribute.
function State.cframe(default: CFrame?): FieldSpec<CFrame>
	local val: unknown = default
	if val == nil then
		assert(type(CFrame) ~= "nil", "State.cframe: default required outside Roblox")
		val = CFrame.identity
	else
		assert(typeof(val) == "CFrame", "State.cframe: default must be CFrame")
	end
	return makeField({ kind = "cframe", default = val }) :: FieldSpec<CFrame>
end

-- Compiles a deterministic packed attribute layout and verifies Roblox Server
-- Authority limits (`<= 64` attributes, `<= 50`-byte names, `<= 1024` bytes).
function State.define<Fields>(fields: Fields, options: StateOptions?): StateSchema<Fields>
	assert(type(fields) == "table", "State.define: fields must be a table")
	assert(options == nil or type(options) == "table", "State.define: options must be a table")
	local prefix = if options ~= nil and options.prefix ~= nil then options.prefix else "s_"
	assert(type(prefix) == "string", "State.define: prefix must be a string")

	local cloned = table.clone(fields :: { [unknown]: unknown })
	local fieldNames: { string } = {}
	for key, raw in cloned do
		assert(type(key) == "string" and #key > 0, `State.define: invalid field name '{key}'`)
		assert(VALID_FIELDS[raw] == true, `State.define: field '{key}' must be a State field descriptor`)
		table.insert(fieldNames, key)
	end
	table.sort(fieldNames)

	local layouts: { [string]: FieldLayout } = {}
	local wordAttrs: { string } = {}
	local wordDefaults: { number } = {}
	local directLayouts: { FieldLayout } = {}
	local currentWord = 0
	local currentBits = 0
	local directCount = 0

	for _, name in fieldNames do
		local raw = cloned[name] :: RawField
		local kind = raw.kind :: FieldKind

		if isPackedKind(kind) then
			local bits = raw.bits :: number
			if currentWord == 0 or currentBits + bits > WORD_BITS then
				currentWord += 1
				currentBits = 0
				local attrName = `{prefix}w{currentWord - 1}`
				assert(#attrName <= MAX_NAME_BYTES, `State.define: attribute name '{attrName}' exceeds 50 bytes`)
				wordAttrs[currentWord] = attrName
				wordDefaults[currentWord] = 0
			end

			local layout: FieldLayout = table.freeze({
				name = name,
				kind = kind,
				attribute = wordAttrs[currentWord],
				wordIndex = currentWord,
				bitOffset = currentBits,
				bits = bits,
				scale = raw.scale :: number?,
				maxBytes = nil,
				default = raw.default,
			})
			local encoded = encodePackedValue(layout, raw.default)
			wordDefaults[currentWord] = bit32.replace(wordDefaults[currentWord], encoded, currentBits, bits)
			currentBits += bits
			layouts[name] = layout
		else
			local attrName = `{prefix}a{directCount}`
			assert(#attrName <= MAX_NAME_BYTES, `State.define: attribute name '{attrName}' exceeds 50 bytes`)
			directCount += 1
			local layout: FieldLayout = table.freeze({
				name = name,
				kind = kind,
				attribute = attrName,
				wordIndex = nil,
				bitOffset = nil,
				bits = nil,
				scale = nil,
				maxBytes = raw.maxBytes :: number?,
				default = raw.default,
			})
			layouts[name] = layout
			table.insert(directLayouts, layout)
		end
	end

	local wordCount = #wordAttrs
	local attributeCount = wordCount + directCount
	assert(attributeCount <= MAX_ATTRIBUTES, `State.define: layout uses {attributeCount} attributes (cap 64)`)

	local estimatedBytes = 0
	for _, attrName in wordAttrs do
		estimatedBytes += #attrName + ATTR_BASE_OVERHEAD + NUMBER_BYTES
	end
	for _, layout in directLayouts do
		estimatedBytes += #layout.attribute + ATTR_BASE_OVERHEAD + directValueBytes(layout)
	end
	assert(
		estimatedBytes <= MAX_PAYLOAD_BYTES,
		`State.define: estimated payload {estimatedBytes} bytes exceeds 1024-byte cap`
	)

	table.freeze(fieldNames)
	table.freeze(layouts)

	local function resolveLayout(field: unknown): FieldLayout
		assert(type(field) == "string", "State: field name must be a string")
		local layout = layouts[field]
		assert(layout ~= nil, `State: unknown field '{field}'`)
		return layout
	end

	local function attributeOf(field: string): string
		return resolveLayout(field).attribute
	end

	local function init(target: AttributeStore)
		for index = 1, wordCount do
			setAttr(target, wordAttrs[index], wordDefaults[index])
		end
		for _, layout in directLayouts do
			setAttr(target, layout.attribute, layout.default)
		end
	end

	local function readSnapshot(target: AttributeStore): InferState<Fields>
		local words = table.create(wordCount, 0)
		for index = 1, wordCount do
			words[index] = readWord(target, wordAttrs[index], wordDefaults[index])
		end

		local snapshot: { [string]: unknown } = {}
		for _, name in fieldNames do
			local layout = layouts[name]
			local wordIndex = layout.wordIndex
			if wordIndex ~= nil then
				local raw = bit32.extract(words[wordIndex], layout.bitOffset :: number, layout.bits :: number)
				snapshot[name] = decodePackedValue(layout, raw)
			else
				local raw = getAttr(target, layout.attribute)
				snapshot[name] = if raw ~= nil then raw else layout.default
			end
		end
		return snapshot :: InferState<Fields>
	end

	local function writePatch(target: AttributeStore, patch: PartialState<Fields>)
		assert(type(patch) == "table", "State: patch must be a table")
		local stagedWords: { [number]: number } = {}
		local initialWords: { [number]: number } = {}
		local stagedDirect: { [string]: unknown } = {}

		for key, value in patch :: { [unknown]: unknown } do
			local layout = resolveLayout(key)
			local wordIndex = layout.wordIndex
			if wordIndex ~= nil then
				local encoded = encodePackedValue(layout, value)
				local current = stagedWords[wordIndex]
				if current == nil then
					current = readWord(target, wordAttrs[wordIndex], wordDefaults[wordIndex])
					initialWords[wordIndex] = current
				end
				stagedWords[wordIndex] =
					bit32.replace(current, encoded, layout.bitOffset :: number, layout.bits :: number)
			else
				validateDirectValue(layout, value)
				stagedDirect[layout.attribute] = value
			end
		end

		for wordIndex, nextWord in stagedWords do
			if nextWord ~= initialWords[wordIndex] then
				setAttr(target, wordAttrs[wordIndex], nextWord)
			end
		end
		for attrName, value in stagedDirect do
			if getAttr(target, attrName) ~= value then
				setAttr(target, attrName, value)
			end
		end
	end

	local function readLayout(target: AttributeStore, layout: FieldLayout): unknown
		local wordIndex = layout.wordIndex
		if wordIndex ~= nil then
			local word = readWord(target, layout.attribute, wordDefaults[wordIndex])
			return decodePackedValue(layout, bit32.extract(word, layout.bitOffset :: number, layout.bits :: number))
		end
		local raw = getAttr(target, layout.attribute)
		return if raw ~= nil then raw else layout.default
	end

	local function writeLayout(target: AttributeStore, layout: FieldLayout, value: unknown)
		local wordIndex = layout.wordIndex
		if wordIndex ~= nil then
			local current = readWord(target, layout.attribute, wordDefaults[wordIndex])
			local nextWord = bit32.replace(
				current,
				encodePackedValue(layout, value),
				layout.bitOffset :: number,
				layout.bits :: number
			)
			if nextWord ~= current then
				setAttr(target, layout.attribute, nextWord)
			end
			return
		end
		validateDirectValue(layout, value)
		if getAttr(target, layout.attribute) ~= value then
			setAttr(target, layout.attribute, value)
		end
	end

	local accessors: { [string]: FieldAccessor<unknown> } = {}
	for _, name in fieldNames do
		local layout = layouts[name]
		accessors[name] = table.freeze({
			get = function(target: AttributeStore): unknown
				return readLayout(target, layout)
			end,
			set = function(target: AttributeStore, value: unknown)
				writeLayout(target, layout, value)
			end,
		})
	end
	table.freeze(accessors)

	local function bind(target: AttributeStore): StateView<Fields>
		local boundFields: { [string]: BoundFieldAccessor<unknown> } = {}
		for _, name in fieldNames do
			local layout = layouts[name]
			boundFields[name] = table.freeze({
				get = function(): unknown
					return readLayout(target, layout)
				end,
				set = function(value: unknown)
					writeLayout(target, layout, value)
				end,
			})
		end
		table.freeze(boundFields)
		return table.freeze({
			target = target,
			fields = boundFields :: StateAccessors<nil, Fields>,
			init = function(_self: StateView<Fields>)
				init(target)
			end,
			read = function(_self: StateView<Fields>): InferState<Fields>
				return readSnapshot(target)
			end,
			write = function(_self: StateView<Fields>, patch: PartialState<Fields>)
				writePatch(target, patch)
			end,
		})
	end

	return table.freeze({
		attributeCount = attributeCount,
		estimatedBytes = estimatedBytes,
		wordCount = wordCount,
		fieldNames = fieldNames,
		layouts = layouts,
		fields = accessors :: StateAccessors<AttributeStore, Fields>,
		attributeOf = attributeOf,
		init = init,
		read = readSnapshot,
		write = writePatch,
		bind = bind,
	})
end

return table.freeze(State)
