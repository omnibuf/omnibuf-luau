--!strict
-- Schema-less blind inspection (Tier 4): decodeBlind & decodeBlindJson.
-- Performs full Field #0 SchemaMeta resolution across nested containers,
-- numeric merging before name resolution, shape unification, lossless 64-bit
-- integer formatting, and UTF-8 byte-order JSON key sorting.

local decoder = require("./decoder")
local wire = require("./wire")

local WireType = wire.WireType

export type DecodeOptions = decoder.DecodeOptions
export type SchemaMeta = decoder.SchemaMeta

local ARRAY_MT = { _omnibuf_kind = "array" }
local MAP_MT = { _omnibuf_kind = "map" }
local ERR_NON_FINITE_FLOAT =
	"omnibuf: non-finite float (NaN or Infinity) cannot be represented in JSON"

type ContainerShape = {
	kind: string, -- "array" | "map"
	elemType: number?,
	keyType: number?,
	valType: number?,
	inner: ContainerShape?,
}

type BlindScalar = {
	_blind_tag: string, -- "u64" | "i64" | "f32" | "f64"
	lo: number?,
	hi: number?,
	value: number?,
}

type BlindMsg = {
	_blind_msg: boolean,
	meta: SchemaMeta?,
	fields: { [number]: any },
	wireTypes: { [number]: number },
	shapeSignatures: { [number]: ContainerShape },
}

type BlindArrayResult = {
	_blind_arr: boolean,
	shape: ContainerShape,
	items: { any },
}

type BlindMapResult = {
	_blind_map: boolean,
	shape: ContainerShape,
	entries: { [string]: any },
}

local function makeTaggedArray(items: { any }): { any }
	return setmetatable(items, ARRAY_MT) :: any
end

local function makeTaggedMap(entries: { [string]: any }): { [string]: any }
	return setmetatable(entries, MAP_MT) :: any
end

local function isTaggedArray(v: any): boolean
	return type(v) == "table" and getmetatable(v) == ARRAY_MT
end

local function isTaggedMap(v: any): boolean
	return type(v) == "table" and getmetatable(v) == MAP_MT
end

local function sameLogicalWireType(a: number, b: number): boolean
	if a == b then
		return true
	end
	if
		(a == WireType.BoolFalse or a == WireType.BoolTrue)
		and (b == WireType.BoolFalse or b == WireType.BoolTrue)
	then
		return true
	end
	return false
end

local function unifyShapes(a: ContainerShape, b: ContainerShape): ContainerShape?
	if a.kind ~= b.kind then
		return nil
	end
	if a.kind == "array" then
		if a.elemType ~= b.elemType then
			return nil
		end
		if a.inner == nil then
			return { kind = "array", elemType = a.elemType, inner = b.inner }
		elseif b.inner == nil then
			return { kind = "array", elemType = a.elemType, inner = a.inner }
		else
			local u = unifyShapes(a.inner, b.inner)
			if u == nil then
				return nil
			end
			return { kind = "array", elemType = a.elemType, inner = u }
		end
	else
		if a.keyType ~= b.keyType or a.valType ~= b.valType then
			return nil
		end
		if a.inner == nil then
			return { kind = "map", keyType = a.keyType, valType = a.valType, inner = b.inner }
		elseif b.inner == nil then
			return { kind = "map", keyType = a.keyType, valType = a.valType, inner = a.inner }
		else
			local u = unifyShapes(a.inner, b.inner)
			if u == nil then
				return nil
			end
			return { kind = "map", keyType = a.keyType, valType = a.valType, inner = u }
		end
	end
end

local function newBlindMsg(): BlindMsg
	return {
		_blind_msg = true,
		meta = nil,
		fields = {},
		wireTypes = {},
		shapeSignatures = {},
	}
end

local function isBlindMsg(v: any): boolean
	return type(v) == "table" and (v :: any)._blind_msg == true
end

local function isBlindScalar(v: any): boolean
	return type(v) == "table" and (v :: any)._blind_tag ~= nil
end

local function mergeBlindMsg(dst: BlindMsg, src: BlindMsg)
	if src.meta ~= nil then
		if dst.meta == nil then
			dst.meta = decoder.cloneSchemaMeta(src.meta)
		else
			decoder.mergeSchemaMeta(dst.meta, src.meta, true)
		end
	end
	for fnum, val in pairs(src.fields) do
		local wt = src.wireTypes[fnum]
		local prevWt = dst.wireTypes[fnum]
		if prevWt ~= nil and not sameLogicalWireType(prevWt, wt) then
			error("wire type shape change on merged field #" .. tostring(fnum))
		end
		if prevWt ~= nil then
			local prevSig = dst.shapeSignatures[fnum]
			local srcSig = src.shapeSignatures[fnum]
			if prevSig ~= nil and srcSig ~= nil then
				local unified = unifyShapes(prevSig, srcSig)
				if unified == nil then
					error("container shape change on merged field #" .. tostring(fnum))
				end
				dst.shapeSignatures[fnum] = unified
			end
			if wt == WireType.Array then
				local dstList = dst.fields[fnum] :: { any }
				local srcList = val :: { any }
				for i = 1, #srcList do
					table.insert(dstList, srcList[i])
				end
			elseif wt == WireType.SubMsg then
				mergeBlindMsg(dst.fields[fnum] :: BlindMsg, val :: BlindMsg)
			elseif wt == WireType.Map then
				local dstMap = dst.fields[fnum] :: { [string]: any }
				for k, mv in pairs(val :: { [string]: any }) do
					dstMap[k] = mv
				end
			else
				dst.fields[fnum] = val
			end
		else
			dst.fields[fnum] = val
			dst.wireTypes[fnum] = wt
			if src.shapeSignatures[fnum] ~= nil then
				dst.shapeSignatures[fnum] = src.shapeSignatures[fnum]
			end
		end
	end
end

local decodeBlindValue: (
	r: decoder.Decoder,
	wt: number,
	depth: number,
	maxDepth: number,
	budget: decoder.DecodeBudget,
	inCollection: boolean
) -> any

local function decodeBlindMapKey(
	r: decoder.Decoder,
	keyType: number,
	budget: decoder.DecodeBudget
): string
	if keyType == WireType.Uint then
		local lo, hi = r:readVarint64()
		return wire.u64ToDecimal(lo, hi)
	elseif keyType == WireType.Sint then
		local lo, hi = r:readVarint64()
		local dLo, dHi = wire.zigzag64Decode(lo, hi)
		return wire.i64ToDecimal(dLo, dHi)
	elseif keyType == WireType.BoolFalse then
		return if r:readCollectionBool() then "true" else "false"
	elseif keyType == WireType.Fixed32 then
		return string.format("%.0f", r:readFixed32())
	elseif keyType == WireType.Fixed64 then
		local v = r:readFixed64()
		return wire.u64ToDecimal(v.lo, v.hi)
	elseif keyType == WireType.Sfixed32 then
		return string.format("%.0f", r:readSfixed32())
	elseif keyType == WireType.Sfixed64 then
		local v = r:readSfixed64()
		return wire.i64ToDecimal(v.lo, v.hi)
	elseif keyType == WireType.String then
		return r:readString(budget)
	end
	error("invalid WireMap KeyType: " .. tostring(keyType))
end

local function decodeBlindMsg(
	r: decoder.Decoder,
	depth: number,
	maxDepth: number,
	budget: decoder.DecodeBudget
): BlindMsg
	local msg = newBlindMsg()
	while r:hasMore() do
		local fnum, wt = r:readTag()
		if fnum == 0 then
			local block = decoder.decodeSchemaMetaSubMsg(r, depth, maxDepth, budget)
			if msg.meta == nil then
				msg.meta = block
			else
				decoder.mergeSchemaMeta(msg.meta, block, true)
			end
		elseif wt == WireType.Extended then
			local len = r:readCheckedLength()
			if len < 1 then
				error("WireExtended requires ByteLen >= 1")
			end
			error("unsupported WireExtended type in blind decode")
		else
			budget:consume(1)
			local prevWt = msg.wireTypes[fnum]
			if prevWt ~= nil and not sameLogicalWireType(prevWt, wt) then
				error("wire type shape change on field #" .. tostring(fnum))
			end
			local rawVal = decodeBlindValue(r, wt, depth, maxDepth, budget, false)
			if wt == WireType.Array then
				local arr = rawVal :: BlindArrayResult
				local prevSig = msg.shapeSignatures[fnum]
				if prevSig ~= nil then
					local unified = unifyShapes(prevSig, arr.shape)
					if unified == nil then
						error("WireArray shape change on field #" .. tostring(fnum))
					end
					msg.shapeSignatures[fnum] = unified
				else
					msg.shapeSignatures[fnum] = arr.shape
				end
				if prevWt ~= nil then
					local dstList = msg.fields[fnum] :: { any }
					for i = 1, #arr.items do
						table.insert(dstList, arr.items[i])
					end
				else
					msg.fields[fnum] = makeTaggedArray(arr.items)
					msg.wireTypes[fnum] = wt
				end
			elseif wt == WireType.Map then
				local mapRes = rawVal :: BlindMapResult
				local prevSig = msg.shapeSignatures[fnum]
				if prevSig ~= nil then
					local unified = unifyShapes(prevSig, mapRes.shape)
					if unified == nil then
						error("WireMap shape change on field #" .. tostring(fnum))
					end
					msg.shapeSignatures[fnum] = unified
				else
					msg.shapeSignatures[fnum] = mapRes.shape
				end
				if prevWt ~= nil then
					local dstMap = msg.fields[fnum] :: { [string]: any }
					for k, v in pairs(mapRes.entries) do
						dstMap[k] = v
					end
				else
					msg.fields[fnum] = makeTaggedMap(mapRes.entries)
					msg.wireTypes[fnum] = wt
				end
			elseif wt == WireType.SubMsg and prevWt ~= nil then
				mergeBlindMsg(msg.fields[fnum] :: BlindMsg, rawVal :: BlindMsg)
			else
				msg.fields[fnum] = rawVal
				msg.wireTypes[fnum] = wt
			end
		end
	end
	return msg
end

decodeBlindValue = function(
	r: decoder.Decoder,
	wt: number,
	depth: number,
	maxDepth: number,
	budget: decoder.DecodeBudget,
	inCollection: boolean
): any
	if wt == WireType.Uint then
		local lo, hi = r:readVarint64()
		return { _blind_tag = "u64", lo = lo, hi = hi }
	elseif wt == WireType.Sint then
		local lo, hi = r:readVarint64()
		local dLo, dHi = wire.zigzag64Decode(lo, hi)
		return { _blind_tag = "i64", lo = dLo, hi = dHi }
	elseif wt == WireType.BoolFalse then
		if inCollection then
			return r:readCollectionBool()
		end
		return false
	elseif wt == WireType.BoolTrue then
		if inCollection then
			error("WireBoolTrue (3) is invalid inside collections")
		end
		return true
	elseif wt == WireType.Fixed32 then
		local lo = r:readFixed32()
		return { _blind_tag = "u64", lo = lo, hi = 0 }
	elseif wt == WireType.Fixed64 then
		local v = r:readFixed64()
		return { _blind_tag = "u64", lo = v.lo, hi = v.hi }
	elseif wt == WireType.Sfixed32 then
		local n = r:readSfixed32()
		local i64 = wire.i64FromNumber(n)
		return { _blind_tag = "i64", lo = i64.lo, hi = i64.hi }
	elseif wt == WireType.Sfixed64 then
		local v = r:readSfixed64()
		return { _blind_tag = "i64", lo = v.lo, hi = v.hi }
	elseif wt == WireType.Float32 then
		return { _blind_tag = "f32", value = r:readFloat32() }
	elseif wt == WireType.Float64 then
		return { _blind_tag = "f64", value = r:readFloat64() }
	elseif wt == WireType.String then
		return r:readString(budget)
	elseif wt == WireType.Bytes then
		return r:readBytes(budget)
	elseif wt == WireType.SubMsg then
		local nextDepth = depth + 1
		if nextDepth > maxDepth then
			error("nesting depth limit exceeded")
		end
		local len = r:readCheckedLength()
		local subEnd = r.pos + len
		local sub = r:subReader(r.pos, subEnd)
		local res = decodeBlindMsg(sub, nextDepth, maxDepth, budget)
		r.pos = subEnd
		return res
	elseif wt == WireType.Array then
		local nextDepth = depth + 1
		if nextDepth > maxDepth then
			error("nesting depth limit exceeded")
		end
		local len = r:readCheckedLength()
		local bodyEnd = r.pos + len
		local body = r:subReader(r.pos, bodyEnd)
		local elemType, count = body:readArrayHeader(budget.maxElements)
		budget:consume(count)
		local list: { any } = table.create(count)
		local innerShape: ContainerShape? = nil
		for i = 1, count do
			if elemType == WireType.Extended then
				local eLen = body:readCheckedLength()
				if eLen < 1 then
					error("WireExtended requires ByteLen >= 1")
				end
				error("unsupported WireExtended type in blind decode")
			end
			local item = decodeBlindValue(body, elemType, nextDepth, maxDepth, budget, true)
			if type(item) == "table" and (item :: any)._blind_arr == true then
				local arrItem = item :: BlindArrayResult
				if innerShape ~= nil then
					local u = unifyShapes(innerShape, arrItem.shape)
					if u == nil then
						error("nested WireArray inner ElementType conflict")
					end
					innerShape = u
				else
					innerShape = arrItem.shape
				end
				list[i] = makeTaggedArray(arrItem.items)
			elseif type(item) == "table" and (item :: any)._blind_map == true then
				local mapItem = item :: BlindMapResult
				if innerShape ~= nil then
					local u = unifyShapes(innerShape, mapItem.shape)
					if u == nil then
						error("nested WireMap inner type conflict")
					end
					innerShape = u
				else
					innerShape = mapItem.shape
				end
				list[i] = makeTaggedMap(mapItem.entries)
			else
				list[i] = item
			end
		end
		if body.pos ~= bodyEnd then
			error("WireArray trailing bytes")
		end
		r.pos = bodyEnd
		return {
			_blind_arr = true,
			shape = { kind = "array", elemType = elemType, inner = innerShape },
			items = list,
		}
	elseif wt == WireType.Map then
		local nextDepth = depth + 1
		if nextDepth > maxDepth then
			error("nesting depth limit exceeded")
		end
		local len = r:readCheckedLength()
		local bodyEnd = r.pos + len
		local body = r:subReader(r.pos, bodyEnd)
		local keyType, valType, count = body:readMapHeader(budget.maxElements)
		budget:consume(count)
		local entries: { [string]: any } = {}
		local valInnerShape: ContainerShape? = nil
		for _ = 1, count do
			local keyStr = decodeBlindMapKey(body, keyType, budget)
			if valType == WireType.Extended then
				local eLen = body:readCheckedLength()
				if eLen < 1 then
					error("WireExtended requires ByteLen >= 1")
				end
				error("unsupported WireExtended type in blind decode")
			end
			local val = decodeBlindValue(body, valType, nextDepth, maxDepth, budget, true)
			if type(val) == "table" and (val :: any)._blind_arr == true then
				local arrVal = val :: BlindArrayResult
				if valInnerShape ~= nil then
					local u = unifyShapes(valInnerShape, arrVal.shape)
					if u == nil then
						error("nested WireMap value array type conflict")
					end
					valInnerShape = u
				else
					valInnerShape = arrVal.shape
				end
				entries[keyStr] = makeTaggedArray(arrVal.items)
			elseif type(val) == "table" and (val :: any)._blind_map == true then
				local mapVal = val :: BlindMapResult
				if valInnerShape ~= nil then
					local u = unifyShapes(valInnerShape, mapVal.shape)
					if u == nil then
						error("nested WireMap value map type conflict")
					end
					valInnerShape = u
				else
					valInnerShape = mapVal.shape
				end
				entries[keyStr] = makeTaggedMap(mapVal.entries)
			else
				entries[keyStr] = val
			end
		end
		if body.pos ~= bodyEnd then
			error("WireMap trailing bytes")
		end
		r.pos = bodyEnd
		return {
			_blind_map = true,
			shape = { kind = "map", keyType = keyType, valType = valType, inner = valInnerShape },
			entries = entries,
		}
	elseif wt == WireType.Extended then
		local len = r:readCheckedLength()
		if len < 1 then
			error("WireExtended requires ByteLen >= 1")
		end
		error("unsupported WireExtended type in blind decode")
	end
	error("unknown wire type: " .. tostring(wt))
end

-- Resolve Field #0 names across a decoded BlindMsg tree

local resolveValue: (val: any, childMeta: SchemaMeta?, unwrapScalars: boolean) -> any

local function resolveMsgNames(
	msg: BlindMsg,
	inherited: SchemaMeta?,
	unwrapScalars: boolean
): { [string]: any }
	local effective: SchemaMeta? = nil
	if inherited ~= nil then
		effective = decoder.cloneSchemaMeta(inherited)
		if msg.meta ~= nil then
			decoder.mergeSchemaMeta(effective :: SchemaMeta, msg.meta, false)
		end
	elseif msg.meta ~= nil then
		effective = decoder.newSchemaMeta("")
		decoder.mergeSchemaMeta(effective :: SchemaMeta, msg.meta, false)
	end

	-- Reject duplicate non-empty Field #0 names assigned to distinct field numbers
	if effective ~= nil then
		local seenNames: { [string]: number } = {}
		for fnum, name in pairs(effective.fields) do
			if name ~= "" then
				local prev = seenNames[name]
				if prev ~= nil and prev ~= fnum then
					error(
						string.format(
							'Field #0 name collision: "%s" assigned to fields #%d and #%d',
							name,
							prev,
							fnum
						)
					)
				end
				seenNames[name] = fnum
			end
		end
	end

	local sortedNums: { number } = {}
	for fnum in pairs(msg.fields) do
		table.insert(sortedNums, fnum)
	end
	table.sort(sortedNums)

	local result: { [string]: any } = makeTaggedMap({})
	for _, fnum in ipairs(sortedNums) do
		local declared = if effective ~= nil then effective.fields[fnum] else nil
		local key = if declared ~= nil and declared ~= ""
			then declared
			else ("field_" .. tostring(fnum))
		if result[key] ~= nil then
			error(string.format('Field #0 resolved key collision on "%s"', key))
		end
		local childMeta = if effective ~= nil then effective.children[fnum] else nil
		result[key] = resolveValue(msg.fields[fnum], childMeta, unwrapScalars)
	end
	return result
end

local function unwrapScalar(s: BlindScalar): any
	local tag = s._blind_tag
	if tag == "u64" then
		local lo = s.lo :: number
		local hi = s.hi :: number
		if hi < 0x200000 then
			return hi * wire.TWO32 + lo
		end
		return wire.u64(lo, hi)
	elseif tag == "i64" then
		local lo = s.lo :: number
		local hi = s.hi :: number
		if hi < 0x200000 then
			return hi * wire.TWO32 + lo
		end
		if hi >= 0xFFE00000 then
			return wire.i64ToNumber(wire.i64(lo, hi))
		end
		return wire.i64(lo, hi)
	else
		return s.value :: number
	end
end

resolveValue = function(val: any, childMeta: SchemaMeta?, unwrapScalars: boolean): any
	if typeof(val) == "buffer" then
		return val
	end
	if isBlindMsg(val) then
		return resolveMsgNames(val :: BlindMsg, childMeta, unwrapScalars)
	end
	if isBlindScalar(val) then
		if unwrapScalars then
			return unwrapScalar(val :: BlindScalar)
		end
		return val
	end
	if isTaggedArray(val) then
		local arr = val :: { any }
		local out: { any } = table.create(#arr)
		for i = 1, #arr do
			out[i] = resolveValue(arr[i], childMeta, unwrapScalars)
		end
		return makeTaggedArray(out)
	end
	if isTaggedMap(val) then
		local out: { [string]: any } = makeTaggedMap({})
		for k, v in pairs(val :: { [string]: any }) do
			out[k] = resolveValue(v, childMeta, unwrapScalars)
		end
		return out
	end
	return val
end

-- Canonical JSON serializer (UTF-8 byte-order keys, lossless 64-bit ints, IEEE-754 float rules)

local f32Scratch = buffer.create(4)
local f64Scratch = buffer.create(8)

local function shortestFloat32(v: number): string
	buffer.writef32(f32Scratch, 0, v)
	local targetBits = buffer.readu32(f32Scratch, 0)
	for digits = 1, 9 do
		local cand = string.format("%." .. tostring(digits) .. "g", v)
		local parsed = tonumber(cand)
		if parsed ~= nil then
			buffer.writef32(f32Scratch, 0, parsed)
			if buffer.readu32(f32Scratch, 0) == targetBits then
				return cand
			end
		end
	end
	return string.format("%.9g", v)
end

local function shortestFloat64(v: number): string
	buffer.writef64(f64Scratch, 0, v)
	local targetLo = buffer.readu32(f64Scratch, 0)
	local targetHi = buffer.readu32(f64Scratch, 4)
	for digits = 1, 17 do
		local cand = string.format("%." .. tostring(digits) .. "g", v)
		local parsed = tonumber(cand)
		if parsed ~= nil then
			buffer.writef64(f64Scratch, 0, parsed)
			if
				buffer.readu32(f64Scratch, 0) == targetLo
				and buffer.readu32(f64Scratch, 4) == targetHi
			then
				return cand
			end
		end
	end
	return string.format("%.17g", v)
end

local function formatCanonicalFloatString(s: string): string
	local isNeg = string.sub(s, 1, 1) == "-"
	local body = if isNeg then string.sub(s, 2) else s
	local ePos = string.find(body, "[eE]")
	local mant = if ePos == nil then body else string.sub(body, 1, ePos - 1)
	local rawExp = if ePos == nil then 0 else (tonumber(string.sub(body, ePos + 1)) or 0)

	local dotPos = string.find(mant, "%.")
	local digits: string
	local intDigits: number
	if dotPos == nil then
		digits = mant
		intDigits = #mant
	else
		digits = string.sub(mant, 1, dotPos - 1) .. string.sub(mant, dotPos + 1)
		intDigits = dotPos - 1
	end

	local len = #digits
	local lead = 1
	while lead <= len and string.byte(digits, lead) == 48 do
		lead += 1
	end
	if lead > len then
		return if isNeg then "-0" else "0"
	end

	local sciExp = rawExp + intDigits - lead
	local last = len
	while last > lead and string.byte(digits, last) == 48 do
		last -= 1
	end
	local sig = string.sub(digits, lead, last)
	local prefix = if isNeg then "-" else ""

	if sciExp >= -6 and sciExp <= 20 then
		local pointPos = sciExp + 1
		if pointPos <= 0 then
			return prefix .. "0." .. string.rep("0", -pointPos) .. sig
		elseif pointPos >= #sig then
			return prefix .. sig .. string.rep("0", pointPos - #sig)
		else
			return prefix .. string.sub(sig, 1, pointPos) .. "." .. string.sub(sig, pointPos + 1)
		end
	end

	local head = string.sub(sig, 1, 1)
	local mantOut = if #sig > 1 then (head .. "." .. string.sub(sig, 2)) else head
	local expSign = if sciExp >= 0 then "e+" else "e"
	return prefix .. mantOut .. expSign .. tostring(sciExp)
end

local function formatJsonFloat(v: number, isFloat32: boolean): string
	if v ~= v or v == math.huge or v == -math.huge then
		error(ERR_NON_FINITE_FLOAT)
	end
	if v == 0 then
		if (1 / v) < 0 then
			return "-0"
		end
		return "0"
	end
	local raw = if isFloat32 then shortestFloat32(v) else shortestFloat64(v)
	return formatCanonicalFloatString(raw)
end

local function escapeJsonString(s: string): string
	local parts: { string } = { '"' }
	local len = #s
	local start = 1
	for i = 1, len do
		local b = string.byte(s, i)
		local esc: string? = nil
		if b == 34 then -- "
			esc = '\\"'
		elseif b == 92 then -- \
			esc = "\\\\"
		elseif b == 8 then
			esc = "\\b"
		elseif b == 12 then
			esc = "\\f"
		elseif b == 10 then
			esc = "\\n"
		elseif b == 13 then
			esc = "\\r"
		elseif b == 9 then
			esc = "\\t"
		elseif b < 32 then
			esc = string.format("\\u%04x", b)
		end
		if esc ~= nil then
			if i > start then
				table.insert(parts, string.sub(s, start, i - 1))
			end
			table.insert(parts, esc :: string)
			start = i + 1
		end
	end
	if start <= len then
		table.insert(parts, string.sub(s, start, len))
	end
	table.insert(parts, '"')
	return table.concat(parts)
end

local function writeJsonValue(out: { string }, val: any)
	if val == nil then
		table.insert(out, "null")
	elseif type(val) == "boolean" then
		table.insert(out, if val then "true" else "false")
	elseif type(val) == "number" then
		table.insert(out, formatJsonFloat(val, false))
	elseif type(val) == "string" then
		table.insert(out, escapeJsonString(val))
	elseif typeof(val) == "buffer" then
		table.insert(out, '"')
		table.insert(out, wire.base64Encode(val))
		table.insert(out, '"')
	elseif isBlindScalar(val) then
		local s = val :: BlindScalar
		if s._blind_tag == "u64" then
			table.insert(out, wire.u64ToDecimal(s.lo :: number, s.hi :: number))
		elseif s._blind_tag == "i64" then
			table.insert(out, wire.i64ToDecimal(s.lo :: number, s.hi :: number))
		elseif s._blind_tag == "f32" then
			table.insert(out, formatJsonFloat(s.value :: number, true))
		else
			table.insert(out, formatJsonFloat(s.value :: number, false))
		end
	elseif wire.isInt64(val) then
		local i64 = val :: wire.Int64
		if i64.signed then
			table.insert(out, wire.i64ToDecimal(i64.lo, i64.hi))
		else
			table.insert(out, wire.u64ToDecimal(i64.lo, i64.hi))
		end
	elseif isTaggedArray(val) then
		local arr = val :: { any }
		table.insert(out, "[")
		for i = 1, #arr do
			if i > 1 then
				table.insert(out, ",")
			end
			writeJsonValue(out, arr[i])
		end
		table.insert(out, "]")
	elseif type(val) == "table" then
		local keys: { string } = {}
		for k in pairs(val :: { [string]: any }) do
			table.insert(keys, k)
		end
		-- Luau strings compare in unsigned UTF-8 byte order
		table.sort(keys)
		table.insert(out, "{")
		for i, k in ipairs(keys) do
			if i > 1 then
				table.insert(out, ",")
			end
			table.insert(out, escapeJsonString(k))
			table.insert(out, ":")
			writeJsonValue(out, (val :: { [string]: any })[k])
		end
		table.insert(out, "}")
	else
		table.insert(out, escapeJsonString(tostring(val)))
	end
end

local function decodeBlindRaw(
	buf: buffer,
	options: DecodeOptions?,
	inheritedSchema: SchemaMeta?,
	unwrapScalars: boolean
): { [string]: any }
	local maxDepth = decoder.validatedMaxDepth(options)
	local maxMsgBytes = if options ~= nil and options.maxMessageBytes ~= nil
		then options.maxMessageBytes
		else WireType.DefaultMaxMessageBytes
	if buffer.len(buf) > maxMsgBytes then
		error("packet size exceeds maxMessageBytes")
	end
	local budget = decoder.newBudget(
		if options ~= nil then options.maxCollectionElements else nil,
		if options ~= nil then options.maxAllocBytes else nil
	)
	local r = decoder.new(buf)
	local msg = decodeBlindMsg(r, 0, maxDepth, budget)
	return resolveMsgNames(msg, inheritedSchema, unwrapScalars)
end

local blind = {}

function blind.decodeBlind(
	buf: buffer,
	options: DecodeOptions?,
	inheritedSchema: SchemaMeta?
): { [string]: any }
	return decodeBlindRaw(buf, options, inheritedSchema, true)
end

function blind.decodeBlindJson(
	buf: buffer,
	options: DecodeOptions?,
	inheritedSchema: SchemaMeta?
): string
	local resolved = decodeBlindRaw(buf, options, inheritedSchema, false)
	local out: { string } = {}
	writeJsonValue(out, resolved)
	return table.concat(out)
end

blind.ErrNonFiniteFloat = ERR_NON_FINITE_FLOAT
blind.escapeJsonString = escapeJsonString

return blind
