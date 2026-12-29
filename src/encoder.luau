--!strict
--!native
--!optimize 2
-- High-performance single-pass OmniBuf binary encoder backed by Luau native buffers.

local wire = require("./wire")
local WireType = wire.WireType

export type Int64 = wire.Int64

export type SchemaMeta = {
	typeName: string,
	fields: { [number]: string },
	children: { [number]: SchemaMeta },
}

export type Encoder = {
	_buf: buffer,
	_cap: number,
	_pos: number,
	length: (self: Encoder) -> number,
	reset: (self: Encoder) -> (),
	toBuffer: (self: Encoder) -> buffer,
	toString: (self: Encoder) -> string,
	rawBuffer: (self: Encoder) -> buffer,
	writeByte: (self: Encoder, b: number) -> (),
	writeRawBuffer: (self: Encoder, src: buffer, offset: number?, length: number?) -> (),
	writeRawString: (self: Encoder, s: string) -> (),
	writeVarint: (self: Encoder, v: number) -> (),
	writeVarint64: (self: Encoder, lo: number, hi: number) -> (),
	writeVarintInt64: (self: Encoder, v: number | string | Int64) -> (),
	writeTag: (self: Encoder, fieldNumber: number, wireType: number) -> (),
	writeSint32: (self: Encoder, v: number) -> (),
	writeSint64: (self: Encoder, v: number | string | Int64) -> (),
	writeFixed32: (self: Encoder, v: number) -> (),
	writeFixed64: (self: Encoder, v: number | string | Int64) -> (),
	writeSfixed32: (self: Encoder, v: number) -> (),
	writeSfixed64: (self: Encoder, v: number | string | Int64) -> (),
	writeFloat32: (self: Encoder, v: number) -> (),
	writeFloat64: (self: Encoder, v: number) -> (),
	writeString: (self: Encoder, s: string) -> (),
	writeBytes: (self: Encoder, src: buffer, offset: number?, length: number?) -> (),
	reserveLen2: (self: Encoder) -> number,
	reserveLen4: (self: Encoder) -> number,
	reserveLenAuto: (self: Encoder, estimatedBodyBytes: number) -> number,
	patchLen2: (self: Encoder, slot: number) -> (),
	patchLen4: (self: Encoder, slot: number) -> (),
	patchLenAuto: (self: Encoder, handle: number) -> (),
	writeSchemaMeta: (self: Encoder, meta: SchemaMeta, maxDepth: number?) -> (),
}

local EncoderImpl = {}
EncoderImpl.__index = EncoderImpl

local function ensure(self: Encoder, needed: number)
	local req = self._pos + needed
	if req <= self._cap then
		return
	end
	local newCap = self._cap
	while newCap < req do
		newCap *= 2
	end
	local nextBuf = buffer.create(newCap)
	if self._pos > 0 then
		buffer.copy(nextBuf, 0, self._buf, 0, self._pos)
	end
	self._buf = nextBuf
	self._cap = newCap
end

function EncoderImpl.new(initialCapacity: number?): Encoder
	local cap = initialCapacity or 256
	if cap < 32 then
		cap = 32
	end
	local self: any = setmetatable({
		_buf = buffer.create(cap),
		_cap = cap,
		_pos = 0,
	}, EncoderImpl)
	return self :: Encoder
end

function EncoderImpl.length(self: Encoder): number
	return self._pos
end

function EncoderImpl.reset(self: Encoder)
	self._pos = 0
end

function EncoderImpl.rawBuffer(self: Encoder): buffer
	return self._buf
end

function EncoderImpl.toBuffer(self: Encoder): buffer
	local out = buffer.create(self._pos)
	if self._pos > 0 then
		buffer.copy(out, 0, self._buf, 0, self._pos)
	end
	return out
end

function EncoderImpl.toString(self: Encoder): string
	if self._pos == 0 then
		return ""
	end
	return buffer.readstring(self._buf, 0, self._pos)
end

function EncoderImpl.writeByte(self: Encoder, b: number)
	ensure(self, 1)
	buffer.writeu8(self._buf, self._pos, b)
	self._pos += 1
end

function EncoderImpl.writeRawBuffer(self: Encoder, src: buffer, offset: number?, length: number?)
	local start = offset or 0
	local len = length or (buffer.len(src) - start)
	if len <= 0 then
		return
	end
	ensure(self, len)
	buffer.copy(self._buf, self._pos, src, start, len)
	self._pos += len
end

function EncoderImpl.writeRawString(self: Encoder, s: string)
	local len = #s
	if len == 0 then
		return
	end
	ensure(self, len)
	buffer.writestring(self._buf, self._pos, s, len)
	self._pos += len
end

function EncoderImpl.writeVarint64(self: Encoder, lo: number, hi: number)
	if hi == 0 then
		if lo < 128 then
			ensure(self, 1)
			buffer.writeu8(self._buf, self._pos, bit32.bor(bit32.lshift(lo, 1), 1))
			self._pos += 1
			return
		elseif lo < 16384 then
			ensure(self, 2)
			buffer.writeu16(self._buf, self._pos, bit32.bor(bit32.lshift(lo, 2), 2))
			self._pos += 2
			return
		elseif lo < 536870912 then
			ensure(self, 4)
			buffer.writeu32(self._buf, self._pos, bit32.bor(bit32.lshift(lo, 3), 4))
			self._pos += 4
			return
		end
	end
	ensure(self, 9)
	buffer.writeu8(self._buf, self._pos, 0)
	buffer.writeu32(self._buf, self._pos + 1, lo)
	buffer.writeu32(self._buf, self._pos + 5, hi)
	self._pos += 9
end

function EncoderImpl.writeVarint(self: Encoder, v: number)
	local pos = self._pos
	if v >= 0 then
		if v < 128 then
			if pos + 1 > self._cap then
				ensure(self, 1)
			end
			buffer.writeu8(self._buf, pos, bit32.bor(bit32.lshift(v, 1), 1))
			self._pos = pos + 1
			return
		elseif v < 16384 then
			if pos + 2 > self._cap then
				ensure(self, 2)
			end
			buffer.writeu16(self._buf, pos, bit32.bor(bit32.lshift(v, 2), 2))
			self._pos = pos + 2
			return
		elseif v < 536870912 then
			if pos + 4 > self._cap then
				ensure(self, 4)
			end
			buffer.writeu32(self._buf, pos, bit32.bor(bit32.lshift(v, 3), 4))
			self._pos = pos + 4
			return
		end
		if pos + 9 > self._cap then
			ensure(self, 9)
		end
		local buf = self._buf
		local lo = v % 4294967296
		local hi = math.floor(v / 4294967296) % 4294967296
		buffer.writeu8(buf, pos, 0)
		buffer.writeu32(buf, pos + 1, lo)
		buffer.writeu32(buf, pos + 5, hi)
		self._pos = pos + 9
		return
	end
	local u = wire.u64FromNumber(v)
	self:writeVarint64(u.lo, u.hi)
end

function EncoderImpl.writeVarintInt64(self: Encoder, v: number | string | Int64)
	if type(v) == "number" then
		self:writeVarint(v)
	elseif type(v) == "string" then
		local u = wire.u64FromDecimal(v)
		self:writeVarint64(u.lo, u.hi)
	else
		self:writeVarint64(v.lo, v.hi)
	end
end

function EncoderImpl.writeTag(self: Encoder, fieldNumber: number, wireType: number)
	if fieldNumber == 0 and wireType ~= WireType.SubMsg then
		error("Field #0 must use WireSubMsg (12)")
	end
	if not (wireType >= 0 and wireType <= 15 and math.floor(wireType) == wireType) then
		error("invalid wire type: " .. tostring(wireType))
	end
	local pos = self._pos
	if fieldNumber >= 0 and fieldNumber < 8 and math.floor(fieldNumber) == fieldNumber then
		if pos + 1 > self._cap then
			ensure(self, 1)
		end
		local tag = bit32.bor(bit32.lshift(fieldNumber, 4), bit32.band(wireType, 0x0F))
		buffer.writeu8(self._buf, pos, bit32.bor(bit32.lshift(tag, 1), 1))
		self._pos = pos + 1
		return
	elseif fieldNumber >= 8 and fieldNumber < 1024 and math.floor(fieldNumber) == fieldNumber then
		if pos + 2 > self._cap then
			ensure(self, 2)
		end
		local tag = bit32.bor(bit32.lshift(fieldNumber, 4), bit32.band(wireType, 0x0F))
		buffer.writeu16(self._buf, pos, bit32.bor(bit32.lshift(tag, 2), 2))
		self._pos = pos + 2
		return
	end
	if
		not (
			fieldNumber >= 0
			and fieldNumber <= WireType.MaxFieldNumber
			and math.floor(fieldNumber) == fieldNumber
		)
	then
		error("field number out of range: " .. tostring(fieldNumber))
	end
	local lo, hi = wire.makeTagParts(fieldNumber, wireType)
	self:writeVarint64(lo, hi)
end

function EncoderImpl.writeSint32(self: Encoder, v: number)
	local zz = wire.zigzag32Encode(v)
	self:writeVarint64(zz, 0)
end

function EncoderImpl.writeSint64(self: Encoder, v: number | string | Int64)
	local i = wire.toI64(v)
	local zLo, zHi = wire.zigzag64Encode(i.lo, i.hi)
	self:writeVarint64(zLo, zHi)
end

function EncoderImpl.writeFixed32(self: Encoder, v: number)
	ensure(self, 4)
	buffer.writeu32(self._buf, self._pos, bit32.band(v, 0xFFFFFFFF))
	self._pos += 4
end

function EncoderImpl.writeFixed64(self: Encoder, v: number | string | Int64)
	local u = wire.toU64(v)
	ensure(self, 8)
	buffer.writeu32(self._buf, self._pos, u.lo)
	buffer.writeu32(self._buf, self._pos + 4, u.hi)
	self._pos += 8
end

function EncoderImpl.writeSfixed32(self: Encoder, v: number)
	ensure(self, 4)
	buffer.writei32(self._buf, self._pos, wire.toInt32(v))
	self._pos += 4
end

function EncoderImpl.writeSfixed64(self: Encoder, v: number | string | Int64)
	local i = wire.toI64(v)
	ensure(self, 8)
	buffer.writeu32(self._buf, self._pos, i.lo)
	buffer.writeu32(self._buf, self._pos + 4, i.hi)
	self._pos += 8
end

function EncoderImpl.writeFloat32(self: Encoder, v: number)
	ensure(self, 4)
	buffer.writef32(self._buf, self._pos, v)
	self._pos += 4
end

function EncoderImpl.writeFloat64(self: Encoder, v: number)
	ensure(self, 8)
	buffer.writef64(self._buf, self._pos, v)
	self._pos += 8
end

function EncoderImpl.writeString(self: Encoder, s: string)
	local len = #s
	local pos = self._pos
	if len < 128 then
		local need = 1 + len
		if pos + need > self._cap then
			ensure(self, need)
		end
		local buf = self._buf
		buffer.writeu8(buf, pos, bit32.bor(bit32.lshift(len, 1), 1))
		if len > 0 then
			buffer.writestring(buf, pos + 1, s, len)
		end
		self._pos = pos + need
		return
	elseif len < 16384 then
		local need = 2 + len
		if pos + need > self._cap then
			ensure(self, need)
		end
		local buf = self._buf
		buffer.writeu16(buf, pos, bit32.bor(bit32.lshift(len, 2), 2))
		buffer.writestring(buf, pos + 2, s, len)
		self._pos = pos + need
		return
	end
	local need = 4 + len
	if pos + need > self._cap then
		ensure(self, need)
	end
	local buf = self._buf
	if len < 536870912 then
		buffer.writeu32(buf, pos, bit32.bor(bit32.lshift(len, 3), 4))
		buffer.writestring(buf, pos + 4, s, len)
		self._pos = pos + need
		return
	end
	self:writeVarint(len)
	ensure(self, len)
	buffer.writestring(self._buf, self._pos, s, len)
	self._pos += len
end

function EncoderImpl.writeBytes(self: Encoder, src: buffer, offset: number?, length: number?)
	local start = offset or 0
	local len = length or (buffer.len(src) - start)
	self:writeVarint(len)
	if len > 0 then
		ensure(self, len)
		buffer.copy(self._buf, self._pos, src, start, len)
		self._pos += len
	end
end

-- Single-pass container length backpatching

function EncoderImpl.reserveLen2(self: Encoder): number
	ensure(self, 2)
	local slot = self._pos
	self._pos += 2
	return slot
end

function EncoderImpl.reserveLen4(self: Encoder): number
	ensure(self, 4)
	local slot = self._pos
	self._pos += 4
	return slot
end

function EncoderImpl.reserveLenAuto(self: Encoder, estimatedBodyBytes: number): number
	if estimatedBodyBytes >= 16384 then
		return -(self:reserveLen4() + 1)
	end
	return self:reserveLen2()
end

function EncoderImpl.patchLen2(self: Encoder, slot: number)
	local bodyStart = slot + 2
	local bodyLen = self._pos - bodyStart
	if bodyLen < 16384 then
		buffer.writeu16(self._buf, slot, bit32.bor(bit32.lshift(bodyLen, 2), 2))
		return
	end
	if bodyLen < 536870912 then
		ensure(self, 2)
		buffer.copy(self._buf, slot + 4, self._buf, bodyStart, bodyLen)
		buffer.writeu32(self._buf, slot, bit32.bor(bit32.lshift(bodyLen, 3), 4))
		self._pos += 2
		return
	end
	ensure(self, 7)
	buffer.copy(self._buf, slot + 9, self._buf, bodyStart, bodyLen)
	local u = wire.u64FromNumber(bodyLen)
	buffer.writeu8(self._buf, slot, 0)
	buffer.writeu32(self._buf, slot + 1, u.lo)
	buffer.writeu32(self._buf, slot + 5, u.hi)
	self._pos += 7
end

function EncoderImpl.patchLen4(self: Encoder, slot: number)
	local bodyStart = slot + 4
	local bodyLen = self._pos - bodyStart
	if bodyLen < 536870912 then
		buffer.writeu32(self._buf, slot, bit32.bor(bit32.lshift(bodyLen, 3), 4))
		return
	end
	ensure(self, 5)
	buffer.copy(self._buf, slot + 9, self._buf, bodyStart, bodyLen)
	local u = wire.u64FromNumber(bodyLen)
	buffer.writeu8(self._buf, slot, 0)
	buffer.writeu32(self._buf, slot + 1, u.lo)
	buffer.writeu32(self._buf, slot + 5, u.hi)
	self._pos += 5
end

function EncoderImpl.patchLenAuto(self: Encoder, handle: number)
	if handle < 0 then
		self:patchLen4(-handle - 1)
	else
		self:patchLen2(handle)
	end
end

-- Field #0 SchemaMeta encoder (with cycle and depth guards)

local function writeSchemaMetaBody(
	self: Encoder,
	meta: SchemaMeta,
	depth: number,
	maxDepth: number,
	visiting: { [SchemaMeta]: boolean }
)
	if depth > WireType.MaxNestingDepth or visiting[meta] then
		error("SchemaMeta cycle or recursion depth limit exceeded")
	end
	visiting[meta] = true

	local slot = self:reserveLen2()
	if meta.typeName ~= "" then
		self:writeTag(1, WireType.String)
		self:writeString(meta.typeName)
	end

	local fieldKeys: { number } = {}
	for k in pairs(meta.fields) do
		table.insert(fieldKeys, k)
	end
	if #fieldKeys > 0 then
		table.sort(fieldKeys)
		self:writeTag(2, WireType.Map)
		local mSlot = self:reserveLen2()
		self:writeByte(WireType.Uint)
		self:writeByte(WireType.String)
		self:writeVarint(#fieldKeys)
		for _, k in ipairs(fieldKeys) do
			self:writeVarint(k)
			self:writeString(meta.fields[k])
		end
		self:patchLen2(mSlot)
	end

	local childKeys: { number } = {}
	for k in pairs(meta.children) do
		table.insert(childKeys, k)
	end
	if #childKeys > 0 and depth + 2 <= maxDepth then
		table.sort(childKeys)
		self:writeTag(3, WireType.Map)
		local mSlot = self:reserveLen2()
		self:writeByte(WireType.Uint)
		self:writeByte(WireType.SubMsg)
		self:writeVarint(#childKeys)
		for _, k in ipairs(childKeys) do
			self:writeVarint(k)
			writeSchemaMetaBody(self, meta.children[k], depth + 2, maxDepth, visiting)
		end
		self:patchLen2(mSlot)
	end

	self:patchLen2(slot)
	visiting[meta] = nil
end

function EncoderImpl.writeSchemaMeta(self: Encoder, meta: SchemaMeta, maxDepth: number?)
	local limit = maxDepth or 16
	self:writeByte(WireType.Field0EncodedTag)
	writeSchemaMetaBody(self, meta, 0, limit, {})
end

-- Deterministic map key sorting helpers

local encoderModule = {}
encoderModule.new = EncoderImpl.new

function encoderModule.sortKeys(keys: { any }, keyKind: string)
	if keyKind == "string" then
		-- Luau strings compare in unsigned UTF-8 byte order
		table.sort(keys, function(a: any, b: any): boolean
			return (a :: string) < (b :: string)
		end)
	elseif keyKind == "uint32" or keyKind == "fixed32" then
		table.sort(keys, function(a: any, b: any): boolean
			return bit32.band(a :: number, 0xFFFFFFFF) < bit32.band(b :: number, 0xFFFFFFFF)
		end)
	elseif keyKind == "sint32" or keyKind == "sfixed32" then
		table.sort(keys, function(a: any, b: any): boolean
			return wire.toInt32(a :: number) < wire.toInt32(b :: number)
		end)
	elseif keyKind == "uint64" or keyKind == "fixed64" then
		table.sort(keys, function(a: any, b: any): boolean
			return wire.u64Compare(wire.toU64(a), wire.toU64(b)) < 0
		end)
	elseif keyKind == "sint64" or keyKind == "sfixed64" then
		table.sort(keys, function(a: any, b: any): boolean
			return wire.i64Compare(wire.toI64(a), wire.toI64(b)) < 0
		end)
	elseif keyKind == "bool" then
		table.sort(keys, function(a: any, b: any): boolean
			local ai = if a == true then 1 else 0
			local bi = if b == true then 1 else 0
			return ai < bi
		end)
	end
end

return encoderModule
