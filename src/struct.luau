--!strict
--!native
--!optimize 2
-- Declarative schema-table typed struct codec (Tier 3) with pre-compiled dense
-- field descriptors, Go-style ascending-order canonical fast path, SWAR bulk
-- validation, and Roblox DataStore/RemoteEvent serialization helpers.

local decoder = require("./decoder")
local encoder = require("./encoder")
local wire = require("./wire")

local WireType = wire.WireType

export type Int64 = wire.Int64
export type SchemaMeta = encoder.SchemaMeta
export type DecodeOptions = decoder.DecodeOptions

export type EncodeOptions = {
	selfDescribing: boolean?,
	deterministicMaps: boolean?,
}

export type FieldKind =
	"uint32"
	| "uint64"
	| "sint32"
	| "sint64"
	| "bool"
	| "fixed32"
	| "fixed64"
	| "sfixed32"
	| "sfixed64"
	| "float32"
	| "float64"
	| "string"
	| "bytes"
	| "message"
	| "repeated"
	| "map"

export type FieldDef = {
	id: number,
	name: string,
	key: string?,
	kind: FieldKind,
	elementKind: FieldKind?,
	keyKind: FieldKind?,
	valueKind: FieldKind?,
	subSchema: (() -> Schema)?,
	preserveEmpty: boolean?,
}

export type Schema = {
	name: string,
	fields: { FieldDef },
	_byId: { [number]: FieldDef },
	_sorted: { FieldDef },
	_count: number,
	_ids: { number },
	_props: { string },
	_kinds: { FieldKind },
	_elemKinds: { FieldKind? },
	_subSchemas: { (() -> Schema)? },
	_tagLen: { number },
	_tagVal: { number },
	_canFastDecode: boolean,
	buildSchemaMeta: (self: Schema, maxDepth: number?) -> SchemaMeta,
	encode: (self: Schema, msg: { [string]: any }, options: EncodeOptions?) -> buffer,
	encodeInto: (
		self: Schema,
		enc: encoder.Encoder,
		msg: { [string]: any },
		options: EncodeOptions?
	) -> (),
	decode: (self: Schema, buf: buffer, options: DecodeOptions?) -> { [string]: any },
	decodeInto: (
		self: Schema,
		buf: buffer,
		dst: { [string]: any },
		options: DecodeOptions?
	) -> (),
}

local function wireTypeForKind(kind: FieldKind): number
	if kind == "uint32" or kind == "uint64" then
		return WireType.Uint
	elseif kind == "sint32" or kind == "sint64" then
		return WireType.Sint
	elseif kind == "bool" then
		return WireType.BoolFalse
	elseif kind == "fixed32" then
		return WireType.Fixed32
	elseif kind == "fixed64" then
		return WireType.Fixed64
	elseif kind == "sfixed32" then
		return WireType.Sfixed32
	elseif kind == "sfixed64" then
		return WireType.Sfixed64
	elseif kind == "float32" then
		return WireType.Float32
	elseif kind == "float64" then
		return WireType.Float64
	elseif kind == "string" then
		return WireType.String
	elseif kind == "bytes" then
		return WireType.Bytes
	elseif kind == "message" then
		return WireType.SubMsg
	elseif kind == "repeated" then
		return WireType.Array
	elseif kind == "map" then
		return WireType.Map
	end
	error("unknown field kind: " .. tostring(kind))
end

local function matchesTagWireType(kind: FieldKind, wt: number): boolean
	if kind == "bool" then
		return wt == WireType.BoolFalse or wt == WireType.BoolTrue
	end
	return wt == wireTypeForKind(kind)
end

local function fieldPropName(f: FieldDef): string
	return f.key or f.name
end

local function isNegativeZero(v: number): boolean
	return v == 0 and (1 / v) < 0
end

local function encodeIntoInternal(
	schema: Schema,
	enc: encoder.Encoder,
	msg: { [string]: any },
	deterministicMaps: boolean,
	depth: number
)
	if depth > WireType.MaxNestingDepth then
		error("message encoding depth exceeded limit")
	end
	local sorted = schema._sorted
	local props = schema._props
	local ids = schema._ids
	local kinds = schema._kinds
	for idx = 1, schema._count do
		local val = msg[props[idx]]
		local kind = kinds[idx]
		local f = sorted[idx]
		if val ~= nil or ((kind == "repeated" or kind == "map") and f.preserveEmpty) then
			local fnum = ids[idx]
			if kind == "uint32" then
				local v = bit32.band(val :: number, 0xFFFFFFFF)
				if v ~= 0 then
					enc:writeTag(fnum, WireType.Uint)
					enc:writeVarint(v)
				end
			elseif kind == "uint64" then
				if type(val) == "number" then
					if val ~= 0 then
						enc:writeTag(fnum, WireType.Uint)
						enc:writeVarint(val)
					end
				else
					local u = val :: Int64
					if u.lo ~= 0 or u.hi ~= 0 then
						enc:writeTag(fnum, WireType.Uint)
						enc:writeVarint64(u.lo, u.hi)
					end
				end
			elseif kind == "sint32" then
				local v = wire.toInt32(val :: number)
				if v ~= 0 then
					enc:writeTag(fnum, WireType.Sint)
					enc:writeSint32(v)
				end
			elseif kind == "sint64" then
				if type(val) == "number" then
					if val ~= 0 then
						enc:writeTag(fnum, WireType.Sint)
						enc:writeSint64(val)
					end
				else
					local i = val :: Int64
					if i.lo ~= 0 or i.hi ~= 0 then
						enc:writeTag(fnum, WireType.Sint)
						enc:writeSint64(i)
					end
				end
			elseif kind == "bool" then
				if val == true then
					enc:writeTag(fnum, WireType.BoolTrue)
				end
			elseif kind == "fixed32" then
				local v = bit32.band(val :: number, 0xFFFFFFFF)
				if v ~= 0 then
					enc:writeTag(fnum, WireType.Fixed32)
					enc:writeFixed32(v)
				end
			elseif kind == "fixed64" then
				if type(val) == "number" then
					if val ~= 0 then
						enc:writeTag(fnum, WireType.Fixed64)
						enc:writeFixed64(val)
					end
				else
					local u = val :: Int64
					if u.lo ~= 0 or u.hi ~= 0 then
						enc:writeTag(fnum, WireType.Fixed64)
						enc:writeFixed64(u)
					end
				end
			elseif kind == "sfixed32" then
				local v = wire.toInt32(val :: number)
				if v ~= 0 then
					enc:writeTag(fnum, WireType.Sfixed32)
					enc:writeSfixed32(v)
				end
			elseif kind == "sfixed64" then
				if type(val) == "number" then
					if val ~= 0 then
						enc:writeTag(fnum, WireType.Sfixed64)
						enc:writeSfixed64(val)
					end
				else
					local i = val :: Int64
					if i.lo ~= 0 or i.hi ~= 0 then
						enc:writeTag(fnum, WireType.Sfixed64)
						enc:writeSfixed64(i)
					end
				end
			elseif kind == "float32" then
				local v = val :: number
				if v ~= 0 or isNegativeZero(v) then
					enc:writeTag(fnum, WireType.Float32)
					enc:writeFloat32(v)
				end
			elseif kind == "float64" then
				local v = val :: number
				if v ~= 0 or isNegativeZero(v) then
					enc:writeTag(fnum, WireType.Float64)
					enc:writeFloat64(v)
				end
			elseif kind == "string" then
				local s = val :: string
				if #s > 0 then
					enc:writeTag(fnum, WireType.String)
					enc:writeString(s)
				end
			elseif kind == "bytes" then
				local b = if typeof(val) == "buffer"
					then val :: buffer
					else buffer.fromstring(val :: string)
				if buffer.len(b) > 0 then
					enc:writeTag(fnum, WireType.Bytes)
					enc:writeBytes(b)
				end
			elseif kind == "message" then
				local subSchema = (f.subSchema :: () -> Schema)()
				enc:writeTag(fnum, WireType.SubMsg)
				local slot = enc:reserveLen2()
				encodeIntoInternal(
					subSchema,
					enc,
					val :: { [string]: any },
					deterministicMaps,
					depth + 1
				)
				enc:patchLen2(slot)
			elseif kind == "repeated" then
				local list = if val ~= nil then val :: { any } else nil
				local count = if list ~= nil then #list else 0
				if count > 0 or f.preserveEmpty then
					if depth + 1 > WireType.MaxNestingDepth then
						error("message encoding depth exceeded limit")
					end
					local elemKind = f.elementKind :: FieldKind
					enc:writeTag(fnum, WireType.Array)
					local slot = enc:reserveLen2()
					enc:writeByte(wireTypeForKind(elemKind))
					enc:writeVarint(count)
					if list ~= nil then
						for _, item in ipairs(list) do
							if elemKind == "uint32" then
								enc:writeVarint(bit32.band(item :: number, 0xFFFFFFFF))
							elseif elemKind == "uint64" then
								enc:writeVarintInt64(item)
							elseif elemKind == "sint32" then
								enc:writeSint32(item :: number)
							elseif elemKind == "sint64" then
								enc:writeSint64(item)
							elseif elemKind == "bool" then
								enc:writeByte(if item == true then 1 else 0)
							elseif elemKind == "fixed32" then
								enc:writeFixed32(item :: number)
							elseif elemKind == "fixed64" then
								enc:writeFixed64(item)
							elseif elemKind == "sfixed32" then
								enc:writeSfixed32(item :: number)
							elseif elemKind == "sfixed64" then
								enc:writeSfixed64(item)
							elseif elemKind == "float32" then
								enc:writeFloat32(item :: number)
							elseif elemKind == "float64" then
								enc:writeFloat64(item :: number)
							elseif elemKind == "string" then
								enc:writeString(item :: string)
							elseif elemKind == "bytes" then
								local b = if typeof(item) == "buffer"
									then item :: buffer
									else buffer.fromstring(item :: string)
								enc:writeBytes(b)
							elseif elemKind == "message" then
								local subSchema = (f.subSchema :: () -> Schema)()
								local itemSlot = enc:reserveLen2()
								if item ~= nil then
									encodeIntoInternal(
										subSchema,
										enc,
										item :: { [string]: any },
										deterministicMaps,
										depth + 2
									)
								end
								enc:patchLen2(itemSlot)
							else
								error("unsupported repeated element kind: " .. tostring(elemKind))
							end
						end
					end
					enc:patchLen2(slot)
				end
			elseif kind == "map" then
				local tbl = if val ~= nil then val :: { [any]: any } else nil
				local keys: { any } = {}
				if tbl ~= nil then
					for k in pairs(tbl) do
						table.insert(keys, k)
					end
				end
				if #keys > 0 or f.preserveEmpty then
					if depth + 1 > WireType.MaxNestingDepth then
						error("message encoding depth exceeded limit")
					end
					local kKind = f.keyKind :: FieldKind
					local vKind = f.valueKind :: FieldKind
					if deterministicMaps and #keys > 1 then
						encoder.sortKeys(keys, kKind)
					end
					enc:writeTag(fnum, WireType.Map)
					local slot = enc:reserveLen2()
					enc:writeByte(wireTypeForKind(kKind))
					enc:writeByte(wireTypeForKind(vKind))
					enc:writeVarint(#keys)
					if tbl ~= nil then
						for _, k in ipairs(keys) do
							if kKind == "string" then
								enc:writeString(k :: string)
							elseif kKind == "uint32" then
								enc:writeVarint(bit32.band(k :: number, 0xFFFFFFFF))
							elseif kKind == "uint64" then
								enc:writeVarintInt64(k)
							elseif kKind == "sint32" then
								enc:writeSint32(k :: number)
							elseif kKind == "sint64" then
								enc:writeSint64(k)
							elseif kKind == "bool" then
								enc:writeByte(if k == true then 1 else 0)
							elseif kKind == "fixed32" then
								enc:writeFixed32(k :: number)
							elseif kKind == "fixed64" then
								enc:writeFixed64(k)
							elseif kKind == "sfixed32" then
								enc:writeSfixed32(k :: number)
							elseif kKind == "sfixed64" then
								enc:writeSfixed64(k)
							else
								error("unsupported map key kind: " .. tostring(kKind))
							end

							local mv = tbl[k]
							if vKind == "uint32" then
								enc:writeVarint(bit32.band(mv :: number, 0xFFFFFFFF))
							elseif vKind == "uint64" then
								enc:writeVarintInt64(mv)
							elseif vKind == "sint32" then
								enc:writeSint32(mv :: number)
							elseif vKind == "sint64" then
								enc:writeSint64(mv)
							elseif vKind == "bool" then
								enc:writeByte(if mv == true then 1 else 0)
							elseif vKind == "fixed32" then
								enc:writeFixed32(mv :: number)
							elseif vKind == "fixed64" then
								enc:writeFixed64(mv)
							elseif vKind == "sfixed32" then
								enc:writeSfixed32(mv :: number)
							elseif vKind == "sfixed64" then
								enc:writeSfixed64(mv)
							elseif vKind == "float32" then
								enc:writeFloat32(mv :: number)
							elseif vKind == "float64" then
								enc:writeFloat64(mv :: number)
							elseif vKind == "string" then
								enc:writeString(mv :: string)
							elseif vKind == "bytes" then
								local b = if typeof(mv) == "buffer"
									then mv :: buffer
									else buffer.fromstring(mv :: string)
								enc:writeBytes(b)
							elseif vKind == "message" then
								local subSchema = (f.subSchema :: () -> Schema)()
								local mSlot = enc:reserveLen2()
								if mv ~= nil then
									encodeIntoInternal(
										subSchema,
										enc,
										mv :: { [string]: any },
										deterministicMaps,
										depth + 2
									)
								end
								enc:patchLen2(mSlot)
							else
								error("unsupported map value kind: " .. tostring(vKind))
							end
						end
					end
					enc:patchLen2(slot)
				end
			end
		end
	end
end

-- Fast inline prefix-varint decoder for canonical fast path (returns lo, hi, nextPos or nil on failure)
local function tryReadVarint64(buf: buffer, pos: number, endPos: number): (number?, number, number)
	if pos >= endPos then
		return nil, 0, pos
	end
	local b0 = buffer.readu8(buf, pos)
	if bit32.btest(b0, 1) then
		return bit32.rshift(b0, 1), 0, pos + 1
	elseif bit32.btest(b0, 2) then
		if pos + 2 > endPos then
			return nil, 0, pos
		end
		return bit32.rshift(buffer.readu16(buf, pos), 2), 0, pos + 2
	elseif bit32.btest(b0, 4) then
		if pos + 4 > endPos then
			return nil, 0, pos
		end
		return bit32.rshift(buffer.readu32(buf, pos), 3), 0, pos + 4
	elseif b0 == 0 then
		if pos + 9 > endPos then
			return nil, 0, pos
		end
		return buffer.readu32(buf, pos + 1), buffer.readu32(buf, pos + 5), pos + 9
	end
	return nil, 0, pos
end

-- Go-style ascending-order canonical fast path for Schema:decode.
-- Falls back cleanly to decodeBodyInternal on any out-of-order, unknown,
-- duplicated, Field #0, non-ASCII, or malformed wire bytes.
local function tryCanonicalFastDecode(
	schema: Schema,
	buf: buffer,
	startPos: number,
	endPos: number,
	dst: { [string]: any },
	depth: number,
	maxDepth: number,
	budget: decoder.DecodeBudget
): boolean
	if not schema._canFastDecode then
		return false
	end
	local pos = startPos
	if pos == endPos then
		return true
	end

	local count = schema._count
	local props = schema._props
	local kinds = schema._kinds
	local elemKinds = schema._elemKinds
	local subSchemas = schema._subSchemas
	local tagLens = schema._tagLen
	local tagVals = schema._tagVal

	for idx = 1, count do
		if pos >= endPos then
			break
		end
		local tl = tagLens[idx]
		local tv = tagVals[idx]
		local kind = kinds[idx]
		local matched = false
		local boolVal = false

		if kind == "bool" then
			if tl == 1 then
				local b0 = buffer.readu8(buf, pos)
				if bit32.band(b0, 0xFD) == tv then
					matched = true
					boolVal = bit32.btest(b0, 2)
					pos += 1
				end
			elseif tl == 2 and pos + 2 <= endPos then
				local w = buffer.readu16(buf, pos)
				if bit32.band(w, 0xFFFB) == tv then
					matched = true
					boolVal = bit32.btest(w, 4)
					pos += 2
				end
			end
		else
			if tl == 1 then
				if buffer.readu8(buf, pos) == tv then
					matched = true
					pos += 1
				end
			elseif tl == 2 and pos + 2 <= endPos then
				if buffer.readu16(buf, pos) == tv then
					matched = true
					pos += 2
				end
			end
		end

		if matched then
			local prop = props[idx]
			if kind == "bool" then
				dst[prop] = boolVal
			elseif kind == "uint32" then
				local lo, _, np = tryReadVarint64(buf, pos, endPos)
				if lo == nil then
					return false
				end
				dst[prop] = lo
				pos = np
			elseif kind == "uint64" then
				local lo, hi, np = tryReadVarint64(buf, pos, endPos)
				if lo == nil then
					return false
				end
				dst[prop] = { lo = lo, hi = hi, signed = false }
				pos = np
			elseif kind == "sint32" then
				local lo, hi, np = tryReadVarint64(buf, pos, endPos)
				if lo == nil then
					return false
				end
				if hi == 0 then
					dst[prop] = wire.zigzag32Decode(lo)
				else
					local dLo = wire.zigzag64Decode(lo, hi)
					dst[prop] = wire.toInt32(dLo)
				end
				pos = np
			elseif kind == "sint64" then
				local lo, hi, np = tryReadVarint64(buf, pos, endPos)
				if lo == nil then
					return false
				end
				local dLo, dHi = wire.zigzag64Decode(lo, hi)
				dst[prop] = { lo = dLo, hi = dHi, signed = true }
				pos = np
			elseif kind == "fixed32" then
				if pos + 4 > endPos then
					return false
				end
				dst[prop] = buffer.readu32(buf, pos)
				pos += 4
			elseif kind == "sfixed32" then
				if pos + 4 > endPos then
					return false
				end
				dst[prop] = buffer.readi32(buf, pos)
				pos += 4
			elseif kind == "float32" then
				if pos + 4 > endPos then
					return false
				end
				dst[prop] = buffer.readf32(buf, pos)
				pos += 4
			elseif kind == "fixed64" then
				if pos + 8 > endPos then
					return false
				end
				dst[prop] = {
					lo = buffer.readu32(buf, pos),
					hi = buffer.readu32(buf, pos + 4),
					signed = false,
				}
				pos += 8
			elseif kind == "sfixed64" then
				if pos + 8 > endPos then
					return false
				end
				dst[prop] = {
					lo = buffer.readu32(buf, pos),
					hi = buffer.readu32(buf, pos + 4),
					signed = true,
				}
				pos += 8
			elseif kind == "float64" then
				if pos + 8 > endPos then
					return false
				end
				dst[prop] = buffer.readf64(buf, pos)
				pos += 8
			elseif kind == "string" then
				local sLen, sHi, np = tryReadVarint64(buf, pos, endPos)
				if sLen == nil or sHi ~= 0 or sLen > endPos - np then
					return false
				end
				if sLen == 0 then
					dst[prop] = ""
					pos = np
				else
					if not wire.isAsciiSWAR(buf, np, sLen) then
						return false
					end
					budget:consumeBytes(sLen)
					dst[prop] = buffer.readstring(buf, np, sLen)
					pos = np + sLen
				end
			elseif kind == "bytes" then
				local bLen, bHi, np = tryReadVarint64(buf, pos, endPos)
				if bLen == nil or bHi ~= 0 or bLen > endPos - np then
					return false
				end
				if bLen == 0 then
					dst[prop] = buffer.create(0)
					pos = np
				else
					budget:consumeBytes(bLen)
					local out = buffer.create(bLen)
					buffer.copy(out, 0, buf, np, bLen)
					dst[prop] = out
					pos = np + bLen
				end
			elseif kind == "message" then
				local nextDepth = depth + 1
				if nextDepth > maxDepth then
					return false
				end
				local mLen, mHi, np = tryReadVarint64(buf, pos, endPos)
				if mLen == nil or mHi ~= 0 or mLen > endPos - np then
					return false
				end
				local subSchema = (subSchemas[idx] :: () -> Schema)()
				local subObj: { [string]: any } = {}
				if
					not tryCanonicalFastDecode(
						subSchema,
						buf,
						np,
						np + mLen,
						subObj,
						nextDepth,
						maxDepth,
						budget
					)
				then
					return false
				end
				dst[prop] = subObj
				pos = np + mLen
			elseif kind == "repeated" then
				local nextDepth = depth + 1
				if nextDepth > maxDepth then
					return false
				end
				local aLen, aHi, np = tryReadVarint64(buf, pos, endPos)
				if aLen == nil or aHi ~= 0 or aLen > endPos - np then
					return false
				end
				local bodyEnd = np + aLen
				if np >= bodyEnd then
					return false
				end
				local elemKind = elemKinds[idx] :: FieldKind
				local elemWt = buffer.readu8(buf, np)
				if elemWt ~= wireTypeForKind(elemKind) then
					return false
				end
				local cnt, cntHi, bp = tryReadVarint64(buf, np + 1, bodyEnd)
				if cnt == nil or cntHi ~= 0 or cnt > budget.maxElements then
					return false
				end
				if cnt == 0 then
					if bp ~= bodyEnd then
						return false
					end
					dst[prop] = {}
					pos = bodyEnd
				elseif elemKind == "uint32" then
					if cnt > bodyEnd - bp then
						return false
					end
					budget:consume(cnt)
					local list: { number } = table.create(cnt) :: any
					local decoded = 0
					local cur = bp
					if cnt >= 4 and bit32.band(buffer.readu8(buf, bp), 1) ~= 0 then
						decoded, cur =
							wire.decode1BVarintsUint32SWAR(buf, bp, bodyEnd, list, 1, cnt)
					end
					for j = decoded + 1, cnt do
						local v, _, nbp = tryReadVarint64(buf, cur, bodyEnd)
						if v == nil then
							return false
						end
						list[j] = v
						cur = nbp
					end
					if cur ~= bodyEnd then
						return false
					end
					dst[prop] = list
					pos = bodyEnd
				elseif elemKind == "string" then
					if cnt > bodyEnd - bp then
						return false
					end
					budget:consume(cnt)
					local bodyAscii = wire.isAsciiSWAR(buf, bp, bodyEnd - bp)
					local list: { string } = table.create(cnt) :: any
					local cur = bp
					for j = 1, cnt do
						local sl, sh, nbp = tryReadVarint64(buf, cur, bodyEnd)
						if sl == nil or sh ~= 0 or sl > bodyEnd - nbp then
							return false
						end
						if sl == 0 then
							list[j] = ""
							cur = nbp
						else
							if not bodyAscii and not wire.isAsciiSWAR(buf, nbp, sl) then
								return false
							end
							budget:consumeBytes(sl)
							list[j] = buffer.readstring(buf, nbp, sl)
							cur = nbp + sl
						end
					end
					if cur ~= bodyEnd then
						return false
					end
					dst[prop] = list
					pos = bodyEnd
				elseif elemKind == "message" then
					if cnt > bodyEnd - bp then
						return false
					end
					local itemDepth = nextDepth + 1
					if itemDepth > maxDepth then
						return false
					end
					budget:consume(cnt)
					local subSchema = (subSchemas[idx] :: () -> Schema)()
					local list: { any } = table.create(cnt)
					local cur = bp
					for j = 1, cnt do
						local ml, mh, nbp = tryReadVarint64(buf, cur, bodyEnd)
						if ml == nil or mh ~= 0 or ml > bodyEnd - nbp then
							return false
						end
						local subObj: { [string]: any } = {}
						if
							not tryCanonicalFastDecode(
								subSchema,
								buf,
								nbp,
								nbp + ml,
								subObj,
								itemDepth,
								maxDepth,
								budget
							)
						then
							return false
						end
						list[j] = subObj
						cur = nbp + ml
					end
					if cur ~= bodyEnd then
						return false
					end
					dst[prop] = list
					pos = bodyEnd
				else
					return false
				end
			else
				return false
			end
		end
	end

	return pos == endPos
end

local function readCollectionValue(
	r: decoder.Decoder,
	kind: FieldKind,
	subSchemaFn: (() -> Schema)?,
	depth: number,
	maxDepth: number,
	budget: decoder.DecodeBudget,
	decodeMsgFn: (
		Schema,
		decoder.Decoder,
		{ [string]: any },
		number,
		number,
		decoder.DecodeBudget
	) -> ()
): any
	if kind == "uint32" then
		return r:readUint32()
	elseif kind == "uint64" then
		return r:readUint64()
	elseif kind == "sint32" then
		return r:readSint32()
	elseif kind == "sint64" then
		return r:readSint64()
	elseif kind == "bool" then
		return r:readCollectionBool()
	elseif kind == "fixed32" then
		return r:readFixed32()
	elseif kind == "fixed64" then
		return r:readFixed64()
	elseif kind == "sfixed32" then
		return r:readSfixed32()
	elseif kind == "sfixed64" then
		return r:readSfixed64()
	elseif kind == "float32" then
		return r:readFloat32()
	elseif kind == "float64" then
		return r:readFloat64()
	elseif kind == "string" then
		return r:readString(budget)
	elseif kind == "bytes" then
		return r:readBytes(budget)
	elseif kind == "message" then
		local nextDepth = depth + 1
		if nextDepth > maxDepth then
			error("nesting depth limit exceeded")
		end
		local len = r:readCheckedLength()
		local subEnd = r.pos + len
		local subReader = r:subReader(r.pos, subEnd)
		local subSchema = (subSchemaFn :: () -> Schema)()
		local obj: { [string]: any } = {}
		decodeMsgFn(subSchema, subReader, obj, nextDepth, maxDepth, budget)
		r.pos = subEnd
		return obj
	end
	error("unsupported collection kind: " .. tostring(kind))
end

local function decodeBodyInternal(
	schema: Schema,
	r: decoder.Decoder,
	dst: { [string]: any },
	depth: number,
	maxDepth: number,
	budget: decoder.DecodeBudget
)
	while r:hasMore() do
		local fnum, wt = r:readTag()
		if fnum == 0 then
			decoder.decodeSchemaMetaSubMsg(r, depth, maxDepth, budget)
		else
			local f = schema._byId[fnum]
			if f == nil or not matchesTagWireType(f.kind, wt) then
				decoder.skipAndValidateValue(r, wt, depth, maxDepth, false, true, budget)
			else
				local prop = fieldPropName(f)
				local kind = f.kind
				if kind == "uint32" then
					dst[prop] = r:readUint32()
				elseif kind == "uint64" then
					dst[prop] = r:readUint64()
				elseif kind == "sint32" then
					dst[prop] = r:readSint32()
				elseif kind == "sint64" then
					dst[prop] = r:readSint64()
				elseif kind == "bool" then
					dst[prop] = wt == WireType.BoolTrue
				elseif kind == "fixed32" then
					dst[prop] = r:readFixed32()
				elseif kind == "fixed64" then
					dst[prop] = r:readFixed64()
				elseif kind == "sfixed32" then
					dst[prop] = r:readSfixed32()
				elseif kind == "sfixed64" then
					dst[prop] = r:readSfixed64()
				elseif kind == "float32" then
					dst[prop] = r:readFloat32()
				elseif kind == "float64" then
					dst[prop] = r:readFloat64()
				elseif kind == "string" then
					dst[prop] = r:readString(budget)
				elseif kind == "bytes" then
					dst[prop] = r:readBytes(budget)
				elseif kind == "message" then
					local nextDepth = depth + 1
					if nextDepth > maxDepth then
						error("nesting depth limit exceeded")
					end
					local len = r:readCheckedLength()
					local subEnd = r.pos + len
					local subReader = r:subReader(r.pos, subEnd)
					local subSchema = (f.subSchema :: () -> Schema)()
					local subObj = dst[prop]
					if type(subObj) ~= "table" then
						subObj = {}
						dst[prop] = subObj
					end
					decodeBodyInternal(subSchema, subReader, subObj, nextDepth, maxDepth, budget)
					r.pos = subEnd
				elseif kind == "repeated" then
					local nextDepth = depth + 1
					if nextDepth > maxDepth then
						error("nesting depth limit exceeded")
					end
					local len = r:readCheckedLength()
					local bodyEnd = r.pos + len
					local body = r:subReader(r.pos, bodyEnd)
					local elemWt, count = body:readArrayHeader(budget.maxElements)
					budget:consume(count)
					local elemKind = f.elementKind :: FieldKind
					if elemWt ~= wireTypeForKind(elemKind) then
						error("WireArray ElementType mismatch on field " .. f.name)
					end
					local list = dst[prop]
					if type(list) ~= "table" then
						list = {}
						dst[prop] = list
					end
					if elemKind == "bool" and count > 0 then
						if not wire.validBoolBytesSWAR(body.buf, body.pos, count) then
							error("invalid collection boolean byte")
						end
						for i = 0, count - 1 do
							table.insert(list, buffer.readu8(body.buf, body.pos + i) == 1)
						end
						body.pos = bodyEnd
					else
						for _ = 1, count do
							table.insert(
								list,
								readCollectionValue(
									body,
									elemKind,
									f.subSchema,
									nextDepth,
									maxDepth,
									budget,
									decodeBodyInternal
								)
							)
						end
					end
					if body.pos ~= bodyEnd then
						error("WireArray trailing bytes")
					end
					r.pos = bodyEnd
				elseif kind == "map" then
					local nextDepth = depth + 1
					if nextDepth > maxDepth then
						error("nesting depth limit exceeded")
					end
					local len = r:readCheckedLength()
					local bodyEnd = r.pos + len
					local body = r:subReader(r.pos, bodyEnd)
					local kWt, vWt, count = body:readMapHeader(budget.maxElements)
					budget:consume(count)
					local kKind = f.keyKind :: FieldKind
					local vKind = f.valueKind :: FieldKind
					if kWt ~= wireTypeForKind(kKind) or vWt ~= wireTypeForKind(vKind) then
						error("WireMap header type mismatch on field " .. f.name)
					end
					local tbl = dst[prop]
					if type(tbl) ~= "table" then
						tbl = {}
						dst[prop] = tbl
					end
					for _ = 1, count do
						local k: any
						if kKind == "uint64" then
							local kv = body:readUint64()
							k = wire.u64ToDecimal(kv.lo, kv.hi)
						elseif kKind == "sint64" then
							local kv = body:readSint64()
							k = wire.i64ToDecimal(kv.lo, kv.hi)
						elseif kKind == "fixed64" then
							local kv = body:readFixed64()
							k = wire.u64ToDecimal(kv.lo, kv.hi)
						elseif kKind == "sfixed64" then
							local kv = body:readSfixed64()
							k = wire.i64ToDecimal(kv.lo, kv.hi)
						else
							k = readCollectionValue(
								body,
								kKind,
								nil,
								nextDepth,
								maxDepth,
								budget,
								decodeBodyInternal
							)
						end
						local v = readCollectionValue(
							body,
							vKind,
							f.subSchema,
							nextDepth,
							maxDepth,
							budget,
							decodeBodyInternal
						)
						tbl[k] = v
					end
					if body.pos ~= bodyEnd then
						error("WireMap trailing bytes")
					end
					r.pos = bodyEnd
				end
			end
		end
	end
end

local function buildMetaRecursive(schema: Schema, depth: number, maxDepth: number): SchemaMeta
	local meta = decoder.newSchemaMeta(schema.name)
	for _, f in ipairs(schema._sorted) do
		meta.fields[f.id] = f.name
		if f.subSchema ~= nil and depth + 2 <= maxDepth then
			local sub = f.subSchema()
			meta.children[f.id] = buildMetaRecursive(sub, depth + 2, maxDepth)
		end
	end
	return meta
end

local SchemaImpl = {}
SchemaImpl.__index = SchemaImpl

function SchemaImpl.buildSchemaMeta(self: Schema, maxDepth: number?): SchemaMeta
	return buildMetaRecursive(self, 0, maxDepth or 16)
end

function SchemaImpl.encodeInto(
	self: Schema,
	enc: encoder.Encoder,
	msg: { [string]: any },
	options: EncodeOptions?
)
	local selfDescribing = options ~= nil and options.selfDescribing == true
	local deterministicMaps = if options ~= nil and options.deterministicMaps ~= nil
		then options.deterministicMaps
		else true
	if selfDescribing then
		enc:writeSchemaMeta(self:buildSchemaMeta())
	end
	encodeIntoInternal(self, enc, msg, deterministicMaps, 0)
end

function SchemaImpl.encode(self: Schema, msg: { [string]: any }, options: EncodeOptions?): buffer
	local enc = encoder.new(256)
	self:encodeInto(enc, msg, options)
	return enc:toBuffer()
end

function SchemaImpl.decodeInto(
	self: Schema,
	buf: buffer,
	dst: { [string]: any },
	options: DecodeOptions?
)
	local maxDepth = decoder.validatedMaxDepth(options)
	local maxMsgBytes = if options ~= nil and options.maxMessageBytes ~= nil
		then options.maxMessageBytes
		else WireType.DefaultMaxMessageBytes
	local totalLen = buffer.len(buf)
	if totalLen > maxMsgBytes then
		error("packet size exceeds maxMessageBytes")
	end
	local merge = options ~= nil and options.merge == true
	if not merge then
		table.clear(dst)
	end
	local budget = decoder.newBudget(
		if options ~= nil then options.maxCollectionElements else nil,
		if options ~= nil then options.maxAllocBytes else nil
	)
	if not merge and self._canFastDecode then
		local fastOk = tryCanonicalFastDecode(self, buf, 0, totalLen, dst, 0, maxDepth, budget)
		if fastOk then
			return
		end
		-- Reset partial writes and budget before running general fallback decoder
		table.clear(dst)
		budget = decoder.newBudget(
			if options ~= nil then options.maxCollectionElements else nil,
			if options ~= nil then options.maxAllocBytes else nil
		)
	end
	local r = decoder.new(buf)
	decodeBodyInternal(self, r, dst, 0, maxDepth, budget)
end

function SchemaImpl.decode(self: Schema, buf: buffer, options: DecodeOptions?): { [string]: any }
	local dst: { [string]: any } = {}
	self:decodeInto(buf, dst, options)
	return dst
end

local structModule = {}

function structModule.defineSchema(name: string, fields: { FieldDef }): Schema
	local byId: { [number]: FieldDef } = {}
	local sorted: { FieldDef } = {}
	for i, f in ipairs(fields) do
		byId[f.id] = f
		sorted[i] = f
	end
	table.sort(sorted, function(a: FieldDef, b: FieldDef): boolean
		return a.id < b.id
	end)

	local count = #sorted
	local ids: { number } = {}
	local props: { string } = {}
	local kinds: { FieldKind } = {}
	local elemKinds: { FieldKind? } = {}
	local subSchemas: { (() -> Schema)? } = {}
	local tagLen: { number } = {}
	local tagVal: { number } = {}
	local canFastDecode = count > 0 and count <= 32

	for i = 1, count do
		local f = sorted[i]
		ids[i] = f.id
		props[i] = fieldPropName(f)
		kinds[i] = f.kind
		elemKinds[i] = f.elementKind
		subSchemas[i] = f.subSchema

		local wt = wireTypeForKind(f.kind)
		if f.id >= 1 and f.id < 8 then
			tagLen[i] = 1
			local rawTag = bit32.bor(bit32.lshift(f.id, 4), wt)
			tagVal[i] = bit32.bor(bit32.lshift(rawTag, 1), 1)
		elseif f.id >= 8 and f.id < 1024 then
			tagLen[i] = 2
			local rawTag = bit32.bor(bit32.lshift(f.id, 4), wt)
			tagVal[i] = bit32.bor(bit32.lshift(rawTag, 2), 2)
		else
			tagLen[i] = 0
			tagVal[i] = 0
			canFastDecode = false
		end

		if f.kind == "map" then
			canFastDecode = false
		elseif f.kind == "repeated" then
			local ek = f.elementKind
			if ek ~= "uint32" and ek ~= "string" and ek ~= "message" then
				canFastDecode = false
			end
		end
	end

	local self: any = setmetatable({
		name = name,
		fields = fields,
		_byId = byId,
		_sorted = sorted,
		_count = count,
		_ids = ids,
		_props = props,
		_kinds = kinds,
		_elemKinds = elemKinds,
		_subSchemas = subSchemas,
		_tagLen = tagLen,
		_tagVal = tagVal,
		_canFastDecode = canFastDecode,
	}, SchemaImpl)
	return self :: Schema
end

-- Roblox DataStore & RemoteEvent helpers

local DATASTORE_MAX_BYTES = 4 * 1024 * 1024 -- Roblox DataStore 4 MB value cap
local REMOTE_DEFAULT_MAX_BYTES = 64 * 1024 -- Safe per-event budget for RemoteEvent payloads

function structModule.encodeForDataStore(
	schema: Schema,
	msg: { [string]: any },
	options: EncodeOptions?
): string
	local raw = schema:encode(msg, options)
	local b64 = wire.base64Encode(raw)
	if #b64 > DATASTORE_MAX_BYTES then
		error("encoded DataStore payload exceeds 4 MB Roblox limit")
	end
	return b64
end

function structModule.decodeFromDataStore(
	schema: Schema,
	payload: string,
	options: DecodeOptions?
): { [string]: any }
	local maxRaw = if options ~= nil and options.maxMessageBytes ~= nil
		then options.maxMessageBytes
		else DATASTORE_MAX_BYTES
	if maxRaw < 0 then
		error("maxMessageBytes must be non-negative")
	end
	local maxB64 = math.ceil(maxRaw / 3) * 4
	if #payload > DATASTORE_MAX_BYTES or #payload > maxB64 then
		error("DataStore payload exceeds maximum allowed size")
	end
	local raw = wire.base64Decode(payload)
	return schema:decode(raw, options)
end

function structModule.encodeForRemote(
	schema: Schema,
	msg: { [string]: any },
	maxBytes: number?,
	options: EncodeOptions?
): buffer
	local limit = maxBytes or REMOTE_DEFAULT_MAX_BYTES
	local raw = schema:encode(msg, options)
	if buffer.len(raw) > limit then
		error("encoded RemoteEvent buffer exceeds maxBytes budget")
	end
	return raw
end

function structModule.decodeFromRemote(
	schema: Schema,
	payload: buffer,
	options: DecodeOptions?
): { [string]: any }
	return schema:decode(payload, options)
end

structModule.wireTypeForKind = wireTypeForKind

return structModule
