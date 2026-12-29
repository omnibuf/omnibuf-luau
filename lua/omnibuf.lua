-- Portable Lua 5.4 / 5.5 / Love2D / Defold OmniBuf v1 DRAFT-1 runtime.
-- Runs directly on top of `lua/compat_buffer.lua` (or Luau's native `buffer` + `bit32`).

local ok, compat = pcall(require, "omnibuf.compat_buffer")
if not ok then
	ok, compat = pcall(require, "compat_buffer")
end
if not ok then
	compat = require("lua.compat_buffer")
end
compat.install()

local TWO32 = 4294967296

local WireType = {
	Uint = 0,
	Sint = 1,
	BoolFalse = 2,
	BoolTrue = 3,
	Fixed32 = 4,
	Fixed64 = 5,
	Sfixed32 = 6,
	Sfixed64 = 7,
	Float32 = 8,
	Float64 = 9,
	String = 10,
	Bytes = 11,
	SubMsg = 12,
	Array = 13,
	Map = 14,
	Extended = 15,
	MaxFieldNumber = 536870911,
	Field0EncodedTag = 0x19,
	MaxNestingDepth = 32,
	DefaultMaxCollectionElements = 16 * 1024 * 1024,
	DefaultMaxAllocBytes = 64 * 1024 * 1024,
	DefaultMaxMessageBytes = 64 * 1024 * 1024,
}

local function isValidCollectionType(wt)
	return wt >= 0 and wt <= 15 and wt ~= WireType.BoolTrue
end

local function isValidMapKeyType(wt)
	return wt == WireType.Uint
		or wt == WireType.Sint
		or wt == WireType.BoolFalse
		or wt == WireType.Fixed32
		or wt == WireType.Fixed64
		or wt == WireType.Sfixed32
		or wt == WireType.Sfixed64
		or wt == WireType.String
end

local function fixedCollectionWidth(wt)
	if wt == WireType.BoolFalse then
		return 1
	elseif wt == WireType.Fixed32 or wt == WireType.Sfixed32 or wt == WireType.Float32 then
		return 4
	elseif wt == WireType.Fixed64 or wt == WireType.Sfixed64 or wt == WireType.Float64 then
		return 8
	end
	return 0
end

local function toInt32(n)
	local u = bit32.band(n, 0xFFFFFFFF)
	return u >= 0x80000000 and (u - TWO32) or u
end

local function u64(lo, hi)
	return { lo = bit32.band(lo, 0xFFFFFFFF), hi = bit32.band(hi, 0xFFFFFFFF), signed = false }
end

local function i64(lo, hi)
	return { lo = bit32.band(lo, 0xFFFFFFFF), hi = bit32.band(hi, 0xFFFFFFFF), signed = true }
end

local function u64FromNumber(n)
	if n == 0 then
		return u64(0, 0)
	end
	if n < 0 then
		local pos = -n
		local pLo = pos % TWO32
		local pHi = math.floor(pos / TWO32) % TWO32
		local invLo = bit32.bnot(pLo)
		local invHi = bit32.bnot(pHi)
		local lo = (invLo + 1) % TWO32
		local carry = invLo == 0xFFFFFFFF and 1 or 0
		local hi = (invHi + carry) % TWO32
		return u64(lo, hi)
	end
	return u64(n % TWO32, math.floor(n / TWO32) % TWO32)
end

local function zigzag32Encode(n)
	local n32 = bit32.band(n, 0xFFFFFFFF)
	local mask = bit32.btest(n32, 0x80000000) and 0xFFFFFFFF or 0
	return bit32.bxor(bit32.lshift(n32, 1), mask)
end

local function zigzag64Encode(lo, hi)
	local mask = bit32.btest(hi, 0x80000000) and 0xFFFFFFFF or 0
	local shlHi = bit32.bor(bit32.lshift(hi, 1), bit32.rshift(lo, 31))
	local shlLo = bit32.lshift(lo, 1)
	return bit32.bxor(shlLo, mask), bit32.bxor(shlHi, mask)
end

local function zigzag64Decode(lo, hi)
	local mask = bit32.btest(lo, 1) and 0xFFFFFFFF or 0
	local shrLo = bit32.bor(bit32.rshift(lo, 1), bit32.lshift(bit32.band(hi, 1), 31))
	local shrHi = bit32.rshift(hi, 1)
	return bit32.bxor(shrLo, mask), bit32.bxor(shrHi, mask)
end

local function isValidUtf8Buffer(buf, offset, length)
	local i = offset
	local endPos = offset + length
	while i < endPos do
		local b0 = buffer.readu8(buf, i)
		if b0 < 0x80 then
			i = i + 1
		elseif b0 >= 0xC2 and b0 <= 0xDF then
			if i + 2 > endPos then
				return false
			end
			local b1 = buffer.readu8(buf, i + 1)
			if b1 < 0x80 or b1 > 0xBF then
				return false
			end
			i = i + 2
		elseif b0 == 0xE0 then
			if i + 3 > endPos then
				return false
			end
			local b1 = buffer.readu8(buf, i + 1)
			local b2 = buffer.readu8(buf, i + 2)
			if b1 < 0xA0 or b1 > 0xBF or b2 < 0x80 or b2 > 0xBF then
				return false
			end
			i = i + 3
		elseif (b0 >= 0xE1 and b0 <= 0xEC) or b0 == 0xEE or b0 == 0xEF then
			if i + 3 > endPos then
				return false
			end
			local b1 = buffer.readu8(buf, i + 1)
			local b2 = buffer.readu8(buf, i + 2)
			if b1 < 0x80 or b1 > 0xBF or b2 < 0x80 or b2 > 0xBF then
				return false
			end
			i = i + 3
		elseif b0 == 0xED then
			if i + 3 > endPos then
				return false
			end
			local b1 = buffer.readu8(buf, i + 1)
			local b2 = buffer.readu8(buf, i + 2)
			if b1 < 0x80 or b1 > 0x9F or b2 < 0x80 or b2 > 0xBF then
				return false
			end
			i = i + 3
		elseif b0 == 0xF0 then
			if i + 4 > endPos then
				return false
			end
			local b1 = buffer.readu8(buf, i + 1)
			local b2 = buffer.readu8(buf, i + 2)
			local b3 = buffer.readu8(buf, i + 3)
			if b1 < 0x90 or b1 > 0xBF or b2 < 0x80 or b2 > 0xBF or b3 < 0x80 or b3 > 0xBF then
				return false
			end
			i = i + 4
		elseif b0 >= 0xF1 and b0 <= 0xF3 then
			if i + 4 > endPos then
				return false
			end
			local b1 = buffer.readu8(buf, i + 1)
			local b2 = buffer.readu8(buf, i + 2)
			local b3 = buffer.readu8(buf, i + 3)
			if b1 < 0x80 or b1 > 0xBF or b2 < 0x80 or b2 > 0xBF or b3 < 0x80 or b3 > 0xBF then
				return false
			end
			i = i + 4
		elseif b0 == 0xF4 then
			if i + 4 > endPos then
				return false
			end
			local b1 = buffer.readu8(buf, i + 1)
			local b2 = buffer.readu8(buf, i + 2)
			local b3 = buffer.readu8(buf, i + 3)
			if b1 < 0x80 or b1 > 0x8F or b2 < 0x80 or b2 > 0xBF or b3 < 0x80 or b3 > 0xBF then
				return false
			end
			i = i + 4
		else
			return false
		end
	end
	return true
end

-- Encoder

local Encoder = {}
Encoder.__index = Encoder

local function ensure(self, needed)
	local req = self._pos + needed
	if req <= self._cap then
		return
	end
	local newCap = self._cap
	while newCap < req do
		newCap = newCap * 2
	end
	local nextBuf = buffer.create(newCap)
	if self._pos > 0 then
		buffer.copy(nextBuf, 0, self._buf, 0, self._pos)
	end
	self._buf = nextBuf
	self._cap = newCap
end

function Encoder.new(initialCapacity)
	local cap = initialCapacity or 256
	if cap < 32 then
		cap = 32
	end
	return setmetatable({
		_buf = buffer.create(cap),
		_cap = cap,
		_pos = 0,
	}, Encoder)
end

function Encoder:length()
	return self._pos
end

function Encoder:toBuffer()
	local out = buffer.create(self._pos)
	if self._pos > 0 then
		buffer.copy(out, 0, self._buf, 0, self._pos)
	end
	return out
end

function Encoder:writeByte(b)
	ensure(self, 1)
	buffer.writeu8(self._buf, self._pos, b)
	self._pos = self._pos + 1
end

function Encoder:writeVarint64(lo, hi)
	if hi == 0 then
		if lo < 128 then
			ensure(self, 1)
			buffer.writeu8(self._buf, self._pos, bit32.bor(bit32.lshift(lo, 1), 1))
			self._pos = self._pos + 1
			return
		elseif lo < 16384 then
			ensure(self, 2)
			buffer.writeu16(self._buf, self._pos, bit32.bor(bit32.lshift(lo, 2), 2))
			self._pos = self._pos + 2
			return
		elseif lo < 536870912 then
			ensure(self, 4)
			buffer.writeu32(self._buf, self._pos, bit32.bor(bit32.lshift(lo, 3), 4))
			self._pos = self._pos + 4
			return
		end
	end
	ensure(self, 9)
	buffer.writeu8(self._buf, self._pos, 0)
	buffer.writeu32(self._buf, self._pos + 1, lo)
	buffer.writeu32(self._buf, self._pos + 5, hi)
	self._pos = self._pos + 9
end

function Encoder:writeVarint(v)
	local u = type(v) == "table" and v or u64FromNumber(v)
	self:writeVarint64(u.lo, u.hi)
end

function Encoder:writeTag(fieldNumber, wireType)
	if
		not (
			fieldNumber >= 0
			and fieldNumber <= WireType.MaxFieldNumber
			and math.floor(fieldNumber) == fieldNumber
		)
	then
		error("field number out of range: " .. tostring(fieldNumber))
	end
	if not (wireType >= 0 and wireType <= 15 and math.floor(wireType) == wireType) then
		error("invalid wire type: " .. tostring(wireType))
	end
	if fieldNumber == 0 and wireType ~= WireType.SubMsg then
		error("Field #0 must use WireSubMsg (12)")
	end
	local lo = bit32.bor(bit32.lshift(fieldNumber, 4), bit32.band(wireType, 0x0F))
	local hi = bit32.rshift(fieldNumber, 28)
	self:writeVarint64(lo, hi)
end

function Encoder:writeSint32(v)
	self:writeVarint64(zigzag32Encode(v), 0)
end

function Encoder:writeSint64(v)
	local src = type(v) == "table" and v or u64FromNumber(v)
	local zLo, zHi = zigzag64Encode(src.lo, src.hi)
	self:writeVarint64(zLo, zHi)
end

function Encoder:writeFloat32(v)
	ensure(self, 4)
	buffer.writef32(self._buf, self._pos, v)
	self._pos = self._pos + 4
end

function Encoder:writeFloat64(v)
	ensure(self, 8)
	buffer.writef64(self._buf, self._pos, v)
	self._pos = self._pos + 8
end

function Encoder:writeString(s)
	local len = #s
	self:writeVarint(len)
	if len > 0 then
		ensure(self, len)
		buffer.writestring(self._buf, self._pos, s, len)
		self._pos = self._pos + len
	end
end

function Encoder:reserveLen2()
	ensure(self, 2)
	local slot = self._pos
	self._pos = self._pos + 2
	return slot
end

function Encoder:patchLen2(slot)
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
		self._pos = self._pos + 2
		return
	end
	ensure(self, 7)
	buffer.copy(self._buf, slot + 9, self._buf, bodyStart, bodyLen)
	local u = u64FromNumber(bodyLen)
	buffer.writeu8(self._buf, slot, 0)
	buffer.writeu32(self._buf, slot + 1, u.lo)
	buffer.writeu32(self._buf, slot + 5, u.hi)
	self._pos = self._pos + 7
end

-- Decoder

local Decoder = {}
Decoder.__index = Decoder

function Decoder.new(buf, start, endOffset)
	return setmetatable({
		buf = buf,
		pos = start or 0,
		endPos = endOffset or buffer.len(buf),
	}, Decoder)
end

function Decoder:hasMore()
	return self.pos < self.endPos
end

function Decoder:readByte()
	if self.pos >= self.endPos then
		error("unexpected EOF")
	end
	local b = buffer.readu8(self.buf, self.pos)
	self.pos = self.pos + 1
	return b
end

function Decoder:readVarint64()
	if self.pos >= self.endPos then
		error("unexpected EOF reading prefix-varint")
	end
	local b0 = buffer.readu8(self.buf, self.pos)
	if bit32.btest(b0, 1) then
		self.pos = self.pos + 1
		return bit32.rshift(b0, 1), 0
	elseif bit32.btest(b0, 2) then
		if self.pos + 2 > self.endPos then
			error("truncated 2-byte prefix-varint")
		end
		local v = buffer.readu16(self.buf, self.pos)
		self.pos = self.pos + 2
		return bit32.rshift(v, 2), 0
	elseif bit32.btest(b0, 4) then
		if self.pos + 4 > self.endPos then
			error("truncated 4-byte prefix-varint")
		end
		local v = buffer.readu32(self.buf, self.pos)
		self.pos = self.pos + 4
		return bit32.rshift(v, 3), 0
	elseif b0 == 0 then
		if self.pos + 9 > self.endPos then
			error("truncated 9-byte prefix-varint")
		end
		local lo = buffer.readu32(self.buf, self.pos + 1)
		local hi = buffer.readu32(self.buf, self.pos + 5)
		self.pos = self.pos + 9
		return lo, hi
	end
	error(string.format("reserved prefix-varint first byte 0x%02x", b0))
end

function Decoder:readTag()
	local lo, hi = self:readVarint64()
	if hi > 1 then
		error("field tag out of valid range")
	end
	local fnum = bit32.bor(bit32.rshift(lo, 4), bit32.lshift(hi, 28))
	local wt = bit32.band(lo, 0x0F)
	if fnum == 0 and wt ~= WireType.SubMsg then
		error("Field #0 must use WireSubMsg (12)")
	end
	return fnum, wt
end

function Decoder:readCheckedLength()
	local lo, hi = self:readVarint64()
	if hi ~= 0 or lo > self.endPos - self.pos then
		error("length prefix exceeds remaining bounds")
	end
	return lo
end

function Decoder:readString()
	local len = self:readCheckedLength()
	if len == 0 then
		return ""
	end
	if not isValidUtf8Buffer(self.buf, self.pos, len) then
		error("invalid UTF-8 string")
	end
	local s = buffer.readstring(self.buf, self.pos, len)
	self.pos = self.pos + len
	return s
end

function Decoder:readSint32()
	local lo, hi = self:readVarint64()
	local dLo, _ = zigzag64Decode(lo, hi)
	return toInt32(dLo)
end

function Decoder:readSint64()
	local lo, hi = self:readVarint64()
	local dLo, dHi = zigzag64Decode(lo, hi)
	return i64(dLo, dHi)
end

function Decoder:readFloat32()
	if self.pos + 4 > self.endPos then
		error("truncated float32")
	end
	local v = buffer.readf32(self.buf, self.pos)
	self.pos = self.pos + 4
	return v
end

function Decoder:readFloat64()
	if self.pos + 8 > self.endPos then
		error("truncated float64")
	end
	local v = buffer.readf64(self.buf, self.pos)
	self.pos = self.pos + 8
	return v
end

function Decoder:subReader(start, subEnd)
	return setmetatable({
		buf = self.buf,
		pos = start,
		endPos = subEnd,
	}, Decoder)
end

function Decoder:readCollectionBool()
	local b = self:readByte()
	if b == 0 then
		return false
	elseif b == 1 then
		return true
	end
	error("invalid collection boolean byte: " .. tostring(b))
end

function Decoder:readArrayHeader(maxElements)
	local limit = maxElements or WireType.DefaultMaxCollectionElements
	local elemType = self:readByte()
	if not isValidCollectionType(elemType) then
		error("invalid WireArray ElementType: " .. tostring(elemType))
	end
	local countLo, countHi = self:readVarint64()
	if countHi ~= 0 or countLo > limit then
		error("WireArray element count exceeds limit")
	end
	local count = countLo
	local rem = self.endPos - self.pos
	if count == 0 then
		if rem ~= 0 then
			error("empty WireArray (Count=0) has trailing bytes")
		end
		return elemType, 0
	end
	local fixedW = fixedCollectionWidth(elemType)
	if fixedW > 0 then
		if rem % fixedW ~= 0 or count ~= math.floor(rem / fixedW) then
			error("fixed-width WireArray count does not match remaining bytes")
		end
	else
		if count > rem then
			error("variable-width WireArray count exceeds remaining bytes")
		end
	end
	return elemType, count
end

function Decoder:readMapHeader(maxElements)
	local limit = maxElements or WireType.DefaultMaxCollectionElements
	local keyType = self:readByte()
	local valType = self:readByte()
	if not isValidMapKeyType(keyType) then
		error("invalid WireMap KeyType: " .. tostring(keyType))
	end
	if not isValidCollectionType(valType) then
		error("invalid WireMap ValueType: " .. tostring(valType))
	end
	local countLo, countHi = self:readVarint64()
	if countHi ~= 0 or countLo > limit then
		error("WireMap entry count exceeds limit")
	end
	local count = countLo
	local rem = self.endPos - self.pos
	if count == 0 then
		if rem ~= 0 then
			error("empty WireMap (Count=0) has trailing bytes")
		end
		return keyType, valType, 0
	end
	if count > math.floor(rem / 2) then
		error("WireMap count exceeds physical maximum entries")
	end
	return keyType, valType, count
end

local Budget = {}
Budget.__index = Budget

local function newBudget(maxElements, maxAllocBytes)
	return setmetatable({
		maxElements = maxElements or WireType.DefaultMaxCollectionElements,
		maxAllocBytes = maxAllocBytes or WireType.DefaultMaxAllocBytes,
		elements = 0,
		allocBytes = 0,
	}, Budget)
end

function Budget:consume(count)
	if count < 0 or count > self.maxElements - self.elements then
		error("allocation limit exceeded: cumulative element count")
	end
	self.elements = self.elements + count
end

function Budget:consumeBytes(byteCount)
	if byteCount < 0 or byteCount > self.maxAllocBytes - self.allocBytes then
		error("allocation limit exceeded: cumulative allocated bytes")
	end
	self.allocBytes = self.allocBytes + byteCount
end

local function validatedMaxDepth(options)
	local maxDepth = WireType.MaxNestingDepth
	if options ~= nil and options.maxDepth ~= nil then
		maxDepth = options.maxDepth
	end
	if
		not (
			maxDepth >= 1
			and maxDepth <= WireType.MaxNestingDepth
			and math.floor(maxDepth) == maxDepth
		)
	then
		error("maxDepth must be between 1 and " .. tostring(WireType.MaxNestingDepth))
	end
	return maxDepth
end

local skipAndValidateValue
local validateSchemaMetaSubMsg

validateSchemaMetaSubMsg = function(r, depth, maxDepth, budget)
	budget:consume(1)
	local nextDepth = depth + 1
	if nextDepth > maxDepth then
		error("nesting depth limit exceeded")
	end
	local len = r:readCheckedLength()
	local subEnd = r.pos + len
	local sub = r:subReader(r.pos, subEnd)
	while sub:hasMore() do
		local fnum, wt = sub:readTag()
		if fnum == 0 then
			error("nested Field #0 (SchemaMeta) is not allowed inside SchemaMeta")
		end
		if fnum == 1 then
			if wt ~= WireType.String then
				error("SchemaMeta.type_name expects WireString(10)")
			end
			local sLen = sub:readCheckedLength()
			if sLen > 0 then
				budget:consumeBytes(sLen)
				if not isValidUtf8Buffer(sub.buf, sub.pos, sLen) then
					error("invalid UTF-8 string")
				end
				sub.pos = sub.pos + sLen
			end
		elseif fnum == 2 then
			if wt ~= WireType.Map then
				error("SchemaMeta.fields expects WireMap(14)")
			end
			local mapDepth = nextDepth + 1
			if mapDepth > maxDepth then
				error("nesting depth limit exceeded")
			end
			local mLen = sub:readCheckedLength()
			local mEnd = sub.pos + mLen
			local mBody = sub:subReader(sub.pos, mEnd)
			local kt, vt, count = mBody:readMapHeader(budget.maxElements)
			budget:consume(count)
			if kt ~= WireType.Uint or vt ~= WireType.String then
				error("SchemaMeta.fields expects map<uint, string>")
			end
			for _ = 1, count do
				local kLo, kHi = mBody:readVarint64()
				if kHi ~= 0 or kLo < 1 or kLo > WireType.MaxFieldNumber then
					error("SchemaMeta.fields key out of valid field number range")
				end
				local vLen = mBody:readCheckedLength()
				if vLen > 0 then
					budget:consumeBytes(vLen)
					if not isValidUtf8Buffer(mBody.buf, mBody.pos, vLen) then
						error("invalid UTF-8 string")
					end
					mBody.pos = mBody.pos + vLen
				end
			end
			if mBody.pos ~= mEnd then
				error("SchemaMeta.fields trailing bytes")
			end
			sub.pos = mEnd
		elseif fnum == 3 then
			if wt ~= WireType.Map then
				error("SchemaMeta.children expects WireMap(14)")
			end
			local mapDepth = nextDepth + 1
			if mapDepth > maxDepth then
				error("nesting depth limit exceeded")
			end
			local mLen = sub:readCheckedLength()
			local mEnd = sub.pos + mLen
			local mBody = sub:subReader(sub.pos, mEnd)
			local kt, vt, count = mBody:readMapHeader(budget.maxElements)
			budget:consume(count)
			if kt ~= WireType.Uint or vt ~= WireType.SubMsg then
				error("SchemaMeta.children expects map<uint, submsg>")
			end
			for _ = 1, count do
				local kLo, kHi = mBody:readVarint64()
				if kHi ~= 0 or kLo < 1 or kLo > WireType.MaxFieldNumber then
					error("SchemaMeta.children key out of valid field number range")
				end
				validateSchemaMetaSubMsg(mBody, mapDepth, maxDepth, budget)
			end
			if mBody.pos ~= mEnd then
				error("SchemaMeta.children trailing bytes")
			end
			sub.pos = mEnd
		else
			skipAndValidateValue(sub, wt, nextDepth, maxDepth, false, true, budget)
		end
	end
	r.pos = subEnd
end

skipAndValidateValue = function(r, wt, depth, maxDepth, inCollection, validateStrings, budget)
	if wt == WireType.Uint or wt == WireType.Sint then
		r:readVarint64()
		return
	elseif wt == WireType.BoolFalse then
		if inCollection then
			r:readCollectionBool()
		end
		return
	elseif wt == WireType.BoolTrue then
		if inCollection then
			error("WireBoolTrue (3) is invalid inside collections")
		end
		return
	elseif wt == WireType.Fixed32 or wt == WireType.Sfixed32 or wt == WireType.Float32 then
		if r.pos + 4 > r.endPos then
			error("truncated 4-byte fixed value")
		end
		r.pos = r.pos + 4
		return
	elseif wt == WireType.Fixed64 or wt == WireType.Sfixed64 or wt == WireType.Float64 then
		if r.pos + 8 > r.endPos then
			error("truncated 8-byte fixed value")
		end
		r.pos = r.pos + 8
		return
	elseif wt == WireType.String then
		local len = r:readCheckedLength()
		if validateStrings and len > 0 then
			if not isValidUtf8Buffer(r.buf, r.pos, len) then
				error("invalid UTF-8 string")
			end
		end
		r.pos = r.pos + len
		return
	elseif wt == WireType.Bytes then
		local len = r:readCheckedLength()
		r.pos = r.pos + len
		return
	elseif wt == WireType.SubMsg then
		local nextDepth = depth + 1
		if nextDepth > maxDepth then
			error("nesting depth limit exceeded")
		end
		local len = r:readCheckedLength()
		local subEnd = r.pos + len
		local sub = r:subReader(r.pos, subEnd)
		while sub:hasMore() do
			local fnum, childWt = sub:readTag()
			if fnum == 0 then
				validateSchemaMetaSubMsg(sub, nextDepth, maxDepth, budget)
			else
				skipAndValidateValue(
					sub,
					childWt,
					nextDepth,
					maxDepth,
					false,
					validateStrings,
					budget
				)
			end
		end
		r.pos = subEnd
		return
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
		if elemType == WireType.BoolFalse then
			for _ = 1, count do
				body:readCollectionBool()
			end
		else
			local fixedW = fixedCollectionWidth(elemType)
			if fixedW > 0 then
				body.pos = bodyEnd
			else
				for _ = 1, count do
					skipAndValidateValue(
						body,
						elemType,
						nextDepth,
						maxDepth,
						true,
						validateStrings,
						budget
					)
				end
			end
		end
		if body.pos ~= bodyEnd then
			error("WireArray trailing bytes")
		end
		r.pos = bodyEnd
		return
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
		for _ = 1, count do
			skipAndValidateValue(body, keyType, nextDepth, maxDepth, true, validateStrings, budget)
			skipAndValidateValue(body, valType, nextDepth, maxDepth, true, validateStrings, budget)
		end
		if body.pos ~= bodyEnd then
			error("WireMap trailing bytes")
		end
		r.pos = bodyEnd
		return
	elseif wt == WireType.Extended then
		local len = r:readCheckedLength()
		if len < 1 then
			error("WireExtended requires ByteLen >= 1 for ExtType byte")
		end
		r.pos = r.pos + len
		return
	else
		error("unknown wire type: " .. tostring(wt))
	end
end

local function validatePacket(buf, options)
	local maxDepth = validatedMaxDepth(options)
	local maxMsgBytes = WireType.DefaultMaxMessageBytes
	if options ~= nil and options.maxMessageBytes ~= nil then
		maxMsgBytes = options.maxMessageBytes
	end
	if buffer.len(buf) > maxMsgBytes then
		error("packet size exceeds maxMessageBytes")
	end
	local budget = newBudget(
		options ~= nil and options.maxCollectionElements or nil,
		options ~= nil and options.maxAllocBytes or nil
	)
	local r = Decoder.new(buf)
	while r:hasMore() do
		local fnum, wt = r:readTag()
		if fnum == 0 then
			validateSchemaMetaSubMsg(r, 0, maxDepth, budget)
		else
			skipAndValidateValue(r, wt, 0, maxDepth, false, true, budget)
		end
	end
end

return {
	WireType = WireType,
	Encoder = Encoder,
	Decoder = Decoder,
	u64 = u64,
	i64 = i64,
	u64FromNumber = u64FromNumber,
	zigzag32Encode = zigzag32Encode,
	zigzag64Encode = zigzag64Encode,
	zigzag64Decode = zigzag64Decode,
	isValidUtf8Buffer = isValidUtf8Buffer,
	validatePacket = validatePacket,
}
