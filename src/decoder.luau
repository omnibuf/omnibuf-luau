--!strict
--!native
--!optimize 2
-- Bounds-checked OmniBuf binary decoder, Field #0 SchemaMeta parser,
-- recursive container validator, and fast O(1) value skipper.

local encoder = require("./encoder")
local wire = require("./wire")

local WireType = wire.WireType

export type Int64 = wire.Int64
export type SchemaMeta = encoder.SchemaMeta

export type DecodeOptions = {
	maxDepth: number?,
	maxCollectionElements: number?,
	maxAllocBytes: number?,
	maxMessageBytes: number?,
	merge: boolean?,
}

export type DecodeBudget = {
	maxElements: number,
	maxAllocBytes: number,
	elements: number,
	allocBytes: number,
	consume: (self: DecodeBudget, count: number) -> (),
	consumeBytes: (self: DecodeBudget, byteCount: number) -> (),
}

export type Decoder = {
	buf: buffer,
	pos: number,
	endPos: number,
	remaining: (self: Decoder) -> number,
	hasMore: (self: Decoder) -> boolean,
	subReader: (self: Decoder, start: number, subEnd: number) -> Decoder,
	readByte: (self: Decoder) -> number,
	readVarint64: (self: Decoder) -> (number, number),
	readVarintNumber: (self: Decoder) -> number,
	readTag: (self: Decoder) -> (number, number),
	readUint32: (self: Decoder) -> number,
	readUint64: (self: Decoder) -> Int64,
	readSint32: (self: Decoder) -> number,
	readSint64: (self: Decoder) -> Int64,
	readFixed32: (self: Decoder) -> number,
	readFixed64: (self: Decoder) -> Int64,
	readSfixed32: (self: Decoder) -> number,
	readSfixed64: (self: Decoder) -> Int64,
	readFloat32: (self: Decoder) -> number,
	readFloat64: (self: Decoder) -> number,
	readCheckedLength: (self: Decoder) -> number,
	readString: (self: Decoder, budget: DecodeBudget?) -> string,
	readBytes: (self: Decoder, budget: DecodeBudget?) -> buffer,
	readCollectionBool: (self: Decoder) -> boolean,
	readArrayHeader: (self: Decoder, maxElements: number?) -> (number, number),
	readMapHeader: (self: Decoder, maxElements: number?) -> (number, number, number),
}

local BudgetImpl = {}
BudgetImpl.__index = BudgetImpl

local function newBudget(maxElements: number?, maxAllocBytes: number?): DecodeBudget
	local self: any = setmetatable({
		maxElements = maxElements or WireType.DefaultMaxCollectionElements,
		maxAllocBytes = maxAllocBytes or WireType.DefaultMaxAllocBytes,
		elements = 0,
		allocBytes = 0,
	}, BudgetImpl)
	return self :: DecodeBudget
end

function BudgetImpl.consume(self: DecodeBudget, count: number)
	if count < 0 or count > self.maxElements - self.elements then
		error("allocation limit exceeded: cumulative element count")
	end
	self.elements += count
end

function BudgetImpl.consumeBytes(self: DecodeBudget, byteCount: number)
	if byteCount < 0 or byteCount > self.maxAllocBytes - self.allocBytes then
		error("allocation limit exceeded: cumulative allocated bytes")
	end
	self.allocBytes += byteCount
end

local DecoderImpl = {}
DecoderImpl.__index = DecoderImpl

function DecoderImpl.new(buf: buffer, start: number?, endOffset: number?): Decoder
	local s = start or 0
	local e = endOffset or buffer.len(buf)
	local self: any = setmetatable({
		buf = buf,
		pos = s,
		endPos = e,
	}, DecoderImpl)
	return self :: Decoder
end

function DecoderImpl.remaining(self: Decoder): number
	return self.endPos - self.pos
end

function DecoderImpl.hasMore(self: Decoder): boolean
	return self.pos < self.endPos
end

function DecoderImpl.subReader(self: Decoder, start: number, subEnd: number): Decoder
	local sub: any = setmetatable({
		buf = self.buf,
		pos = start,
		endPos = subEnd,
	}, DecoderImpl)
	return sub :: Decoder
end

function DecoderImpl.readByte(self: Decoder): number
	if self.pos >= self.endPos then
		error("unexpected EOF reading byte")
	end
	local b = buffer.readu8(self.buf, self.pos)
	self.pos += 1
	return b
end

function DecoderImpl.readVarint64(self: Decoder): (number, number)
	local p = self.pos
	local e = self.endPos
	if p >= e then
		error("unexpected EOF reading prefix-varint")
	end
	local b0 = buffer.readu8(self.buf, p)
	if bit32.btest(b0, 1) then
		self.pos = p + 1
		return bit32.rshift(b0, 1), 0
	end
	if bit32.btest(b0, 2) then
		if p + 2 > e then
			error("truncated 2-byte prefix-varint")
		end
		local v = buffer.readu16(self.buf, p)
		self.pos = p + 2
		return bit32.rshift(v, 2), 0
	end
	if bit32.btest(b0, 4) then
		if p + 4 > e then
			error("truncated 4-byte prefix-varint")
		end
		local v = buffer.readu32(self.buf, p)
		self.pos = p + 4
		return bit32.rshift(v, 3), 0
	end
	if b0 == 0 then
		if p + 9 > e then
			error("truncated 9-byte prefix-varint")
		end
		local lo = buffer.readu32(self.buf, p + 1)
		local hi = buffer.readu32(self.buf, p + 5)
		self.pos = p + 9
		return lo, hi
	end
	error(string.format("reserved prefix-varint first byte 0x%02x", b0))
end

function DecoderImpl.readVarintNumber(self: Decoder): number
	local p = self.pos
	local e = self.endPos
	if p >= e then
		error("unexpected EOF reading prefix-varint")
	end
	local buf = self.buf
	local b0 = buffer.readu8(buf, p)
	if bit32.btest(b0, 1) then
		self.pos = p + 1
		return bit32.rshift(b0, 1)
	elseif bit32.btest(b0, 2) then
		if p + 2 > e then
			error("truncated 2-byte prefix-varint")
		end
		self.pos = p + 2
		return bit32.rshift(buffer.readu16(buf, p), 2)
	elseif bit32.btest(b0, 4) then
		if p + 4 > e then
			error("truncated 4-byte prefix-varint")
		end
		self.pos = p + 4
		return bit32.rshift(buffer.readu32(buf, p), 3)
	elseif b0 == 0 then
		if p + 9 > e then
			error("truncated 9-byte prefix-varint")
		end
		local lo = buffer.readu32(buf, p + 1)
		local hi = buffer.readu32(buf, p + 5)
		self.pos = p + 9
		if hi >= 0x200000 then
			error("varint exceeds safe integer range")
		end
		return hi * wire.TWO32 + lo
	end
	error(string.format("reserved prefix-varint first byte 0x%02x", b0))
end

function DecoderImpl.readTag(self: Decoder): (number, number)
	local p = self.pos
	local e = self.endPos
	if p >= e then
		error("unexpected EOF reading prefix-varint")
	end
	local buf = self.buf
	local b0 = buffer.readu8(buf, p)
	if bit32.btest(b0, 1) then
		self.pos = p + 1
		local tag = bit32.rshift(b0, 1)
		local fnum = bit32.rshift(tag, 4)
		local wt = bit32.band(tag, 0x0F)
		if fnum == 0 and wt ~= WireType.SubMsg then
			error("Field #0 must use WireSubMsg (12), got " .. tostring(wt))
		end
		return fnum, wt
	end
	if bit32.btest(b0, 2) then
		if p + 2 > e then
			error("truncated 2-byte prefix-varint")
		end
		local tag = bit32.rshift(buffer.readu16(buf, p), 2)
		self.pos = p + 2
		local fnum = bit32.rshift(tag, 4)
		local wt = bit32.band(tag, 0x0F)
		if fnum == 0 and wt ~= WireType.SubMsg then
			error("Field #0 must use WireSubMsg (12), got " .. tostring(wt))
		end
		return fnum, wt
	end
	local lo, hi = self:readVarint64()
	if hi > 1 then
		error("field tag out of valid range")
	end
	local fnum = bit32.bor(bit32.rshift(lo, 4), bit32.lshift(hi, 28))
	local wt = bit32.band(lo, 0x0F)
	if fnum == 0 and wt ~= WireType.SubMsg then
		error("Field #0 must use WireSubMsg (12), got " .. tostring(wt))
	end
	return fnum, wt
end

function DecoderImpl.readUint32(self: Decoder): number
	local p = self.pos
	local e = self.endPos
	if p >= e then
		error("unexpected EOF reading prefix-varint")
	end
	local buf = self.buf
	local b0 = buffer.readu8(buf, p)
	if bit32.btest(b0, 1) then
		self.pos = p + 1
		return bit32.rshift(b0, 1)
	elseif bit32.btest(b0, 2) then
		if p + 2 > e then
			error("truncated 2-byte prefix-varint")
		end
		self.pos = p + 2
		return bit32.rshift(buffer.readu16(buf, p), 2)
	elseif bit32.btest(b0, 4) then
		if p + 4 > e then
			error("truncated 4-byte prefix-varint")
		end
		self.pos = p + 4
		return bit32.rshift(buffer.readu32(buf, p), 3)
	elseif b0 == 0 then
		if p + 9 > e then
			error("truncated 9-byte prefix-varint")
		end
		local lo = buffer.readu32(buf, p + 1)
		self.pos = p + 9
		return lo
	end
	error(string.format("reserved prefix-varint first byte 0x%02x", b0))
end

function DecoderImpl.readUint64(self: Decoder): Int64
	local lo, hi = self:readVarint64()
	return { lo = lo, hi = hi, signed = false }
end

function DecoderImpl.readSint32(self: Decoder): number
	local p = self.pos
	local e = self.endPos
	if p >= e then
		error("unexpected EOF reading prefix-varint")
	end
	local buf = self.buf
	local b0 = buffer.readu8(buf, p)
	if bit32.btest(b0, 1) then
		self.pos = p + 1
		local u = bit32.rshift(b0, 1)
		return if bit32.btest(u, 1) then -bit32.rshift(u, 1) - 1 else bit32.rshift(u, 1)
	elseif bit32.btest(b0, 2) then
		if p + 2 > e then
			error("truncated 2-byte prefix-varint")
		end
		self.pos = p + 2
		local u = bit32.rshift(buffer.readu16(buf, p), 2)
		return if bit32.btest(u, 1) then -bit32.rshift(u, 1) - 1 else bit32.rshift(u, 1)
	end
	local lo, hi = self:readVarint64()
	local dLo, _ = wire.zigzag64Decode(lo, hi)
	return wire.toInt32(dLo)
end

function DecoderImpl.readSint64(self: Decoder): Int64
	local lo, hi = self:readVarint64()
	local dLo, dHi = wire.zigzag64Decode(lo, hi)
	return { lo = dLo, hi = dHi, signed = true }
end

function DecoderImpl.readFixed32(self: Decoder): number
	if self.pos + 4 > self.endPos then
		error("truncated WireFixed32")
	end
	local v = buffer.readu32(self.buf, self.pos)
	self.pos += 4
	return v
end

function DecoderImpl.readFixed64(self: Decoder): Int64
	if self.pos + 8 > self.endPos then
		error("truncated WireFixed64")
	end
	local lo = buffer.readu32(self.buf, self.pos)
	local hi = buffer.readu32(self.buf, self.pos + 4)
	self.pos += 8
	return { lo = lo, hi = hi, signed = false }
end

function DecoderImpl.readSfixed32(self: Decoder): number
	if self.pos + 4 > self.endPos then
		error("truncated WireSfixed32")
	end
	local v = buffer.readi32(self.buf, self.pos)
	self.pos += 4
	return v
end

function DecoderImpl.readSfixed64(self: Decoder): Int64
	if self.pos + 8 > self.endPos then
		error("truncated WireSfixed64")
	end
	local lo = buffer.readu32(self.buf, self.pos)
	local hi = buffer.readu32(self.buf, self.pos + 4)
	self.pos += 8
	return { lo = lo, hi = hi, signed = true }
end

function DecoderImpl.readFloat32(self: Decoder): number
	if self.pos + 4 > self.endPos then
		error("truncated WireFloat32")
	end
	local v = buffer.readf32(self.buf, self.pos)
	self.pos += 4
	return v
end

function DecoderImpl.readFloat64(self: Decoder): number
	if self.pos + 8 > self.endPos then
		error("truncated WireFloat64")
	end
	local v = buffer.readf64(self.buf, self.pos)
	self.pos += 8
	return v
end

function DecoderImpl.readCheckedLength(self: Decoder): number
	local lo, hi = self:readVarint64()
	local rem = self.endPos - self.pos
	if hi ~= 0 or lo > rem then
		error("length prefix exceeds remaining container bounds")
	end
	return lo
end

function DecoderImpl.readString(self: Decoder, budget: DecodeBudget?): string
	local p = self.pos
	local e = self.endPos
	if p >= e then
		error("unexpected EOF reading string length")
	end
	local buf = self.buf
	local b0 = buffer.readu8(buf, p)
	local len: number
	if bit32.btest(b0, 1) then
		len = bit32.rshift(b0, 1)
		p += 1
	elseif bit32.btest(b0, 2) then
		if p + 2 > e then
			error("truncated 2-byte prefix-varint")
		end
		len = bit32.rshift(buffer.readu16(buf, p), 2)
		p += 2
	else
		len = self:readCheckedLength()
		p = self.pos
	end
	if len > e - p then
		error("length prefix exceeds remaining container bounds")
	end
	if len == 0 then
		self.pos = p
		return ""
	end
	if budget ~= nil then
		budget:consumeBytes(len)
	end
	self.pos = p + len
	if not wire.isValidUtf8Buffer(buf, p, len) then
		error("invalid UTF-8 string")
	end
	return buffer.readstring(buf, p, len)
end

function DecoderImpl.readBytes(self: Decoder, budget: DecodeBudget?): buffer
	local len = self:readCheckedLength()
	if len == 0 then
		return buffer.create(0)
	end
	if budget ~= nil then
		budget:consumeBytes(len)
	end
	local out = buffer.create(len)
	buffer.copy(out, 0, self.buf, self.pos, len)
	self.pos += len
	return out
end

function DecoderImpl.readCollectionBool(self: Decoder): boolean
	local b = self:readByte()
	if b == 0 then
		return false
	elseif b == 1 then
		return true
	end
	error("invalid collection boolean byte: " .. tostring(b))
end

function DecoderImpl.readArrayHeader(self: Decoder, maxElements: number?): (number, number)
	local limit = maxElements or WireType.DefaultMaxCollectionElements
	local elemType = self:readByte()
	if not wire.isValidCollectionType(elemType) then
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
	local fixedW = wire.fixedCollectionWidth(elemType)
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

function DecoderImpl.readMapHeader(self: Decoder, maxElements: number?): (number, number, number)
	local limit = maxElements or WireType.DefaultMaxCollectionElements
	local keyType = self:readByte()
	local valType = self:readByte()
	if not wire.isValidMapKeyType(keyType) then
		error("invalid WireMap KeyType: " .. tostring(keyType))
	end
	if not wire.isValidCollectionType(valType) then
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

-- SchemaMeta helpers

local function newSchemaMeta(typeName: string?): SchemaMeta
	return {
		typeName = typeName or "",
		fields = {},
		children = {},
	}
end

local function cloneSchemaMeta(meta: SchemaMeta, depth: number?): SchemaMeta
	local d = depth or 0
	if d > WireType.MaxNestingDepth then
		error("SchemaMeta clone recursion depth exceeded")
	end
	local out = newSchemaMeta(meta.typeName)
	for k, v in pairs(meta.fields) do
		out.fields[k] = v
	end
	for k, child in pairs(meta.children) do
		out.children[k] = cloneSchemaMeta(child, d + 1)
	end
	return out
end

local function mergeSchemaMeta(
	dst: SchemaMeta,
	src: SchemaMeta,
	preserveEmpty: boolean?,
	depth: number?
)
	local d = depth or 0
	if d > WireType.MaxNestingDepth then
		error("SchemaMeta merge recursion depth exceeded")
	end
	if src.typeName ~= "" then
		dst.typeName = src.typeName
	end
	for k, v in pairs(src.fields) do
		if v == "" and not preserveEmpty then
			dst.fields[k] = nil
		else
			dst.fields[k] = v
		end
	end
	for k, child in pairs(src.children) do
		local existing = dst.children[k]
		if existing ~= nil then
			mergeSchemaMeta(existing, child, preserveEmpty, d + 1)
		else
			dst.children[k] = cloneSchemaMeta(child, d + 1)
		end
	end
end

-- Forward declarations for mutual recursion
local skipAndValidateValue: (
	r: Decoder,
	wt: number,
	depth: number,
	maxDepth: number,
	inCollection: boolean,
	validateStrings: boolean,
	budget: DecodeBudget
) -> ()

local decodeSchemaMetaSubMsg: (r: Decoder, depth: number, maxDepth: number, budget: DecodeBudget) -> SchemaMeta

decodeSchemaMetaSubMsg = function(
	r: Decoder,
	depth: number,
	maxDepth: number,
	budget: DecodeBudget
): SchemaMeta
	budget:consume(1)
	local nextDepth = depth + 1
	if nextDepth > maxDepth then
		error("nesting depth limit exceeded")
	end
	local len = r:readCheckedLength()
	local subEnd = r.pos + len
	local sub = r:subReader(r.pos, subEnd)
	local meta = newSchemaMeta("")
	local rawFields: { [number]: string } = {}
	while sub:hasMore() do
		local fnum, wt = sub:readTag()
		if fnum == 0 then
			error("nested Field #0 (SchemaMeta) is not allowed inside SchemaMeta")
		end
		if fnum == 1 then
			if wt ~= WireType.String then
				error("SchemaMeta.type_name expects WireString(10)")
			end
			meta.typeName = sub:readString(budget)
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
				local v = mBody:readString(budget)
				rawFields[kLo] = v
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
			local mapChildren: { [number]: SchemaMeta } = {}
			for _ = 1, count do
				local kLo, kHi = mBody:readVarint64()
				if kHi ~= 0 or kLo < 1 or kLo > WireType.MaxFieldNumber then
					error("SchemaMeta.children key out of valid field number range")
				end
				mapChildren[kLo] = decodeSchemaMetaSubMsg(mBody, mapDepth, maxDepth, budget)
			end
			if mBody.pos ~= mEnd then
				error("SchemaMeta.children trailing bytes")
			end
			sub.pos = mEnd
			for k, child in pairs(mapChildren) do
				local existing = meta.children[k]
				if existing ~= nil then
					mergeSchemaMeta(existing, child, true)
				else
					meta.children[k] = child
				end
			end
		else
			skipAndValidateValue(sub, wt, nextDepth, maxDepth, false, true, budget)
		end
	end
	for k, v in pairs(rawFields) do
		meta.fields[k] = v
	end
	r.pos = subEnd
	return meta
end

skipAndValidateValue = function(
	r: Decoder,
	wt: number,
	depth: number,
	maxDepth: number,
	inCollection: boolean,
	validateStrings: boolean,
	budget: DecodeBudget
)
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
		r.pos += 4
		return
	elseif wt == WireType.Fixed64 or wt == WireType.Sfixed64 or wt == WireType.Float64 then
		if r.pos + 8 > r.endPos then
			error("truncated 8-byte fixed value")
		end
		r.pos += 8
		return
	elseif wt == WireType.String then
		local len = r:readCheckedLength()
		if validateStrings and len > 0 then
			if not wire.isValidUtf8Buffer(r.buf, r.pos, len) then
				error("invalid UTF-8 string")
			end
		end
		r.pos += len
		return
	elseif wt == WireType.Bytes then
		local len = r:readCheckedLength()
		r.pos += len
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
				decodeSchemaMetaSubMsg(sub, nextDepth, maxDepth, budget)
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
			if not wire.validBoolBytesSWAR(body.buf, body.pos, count) then
				error("invalid collection boolean byte")
			end
			body.pos = bodyEnd
		else
			local fixedW = wire.fixedCollectionWidth(elemType)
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
		r.pos += len
		return
	else
		error("unknown wire type: " .. tostring(wt))
	end
end

-- Fast O(1) value skip for lazy Opaque header-hopping (does not recurse into containers)

local function fastSkipValue(r: Decoder, wt: number): number
	if wt == WireType.Uint or wt == WireType.Sint then
		r:readVarint64()
		return r.pos
	elseif wt == WireType.BoolFalse or wt == WireType.BoolTrue then
		return r.pos
	elseif wt == WireType.Fixed32 or wt == WireType.Sfixed32 or wt == WireType.Float32 then
		if r.pos + 4 > r.endPos then
			error("truncated 4-byte fixed value")
		end
		r.pos += 4
		return r.pos
	elseif wt == WireType.Fixed64 or wt == WireType.Sfixed64 or wt == WireType.Float64 then
		if r.pos + 8 > r.endPos then
			error("truncated 8-byte fixed value")
		end
		r.pos += 8
		return r.pos
	elseif
		wt == WireType.String
		or wt == WireType.Bytes
		or wt == WireType.SubMsg
		or wt == WireType.Array
		or wt == WireType.Map
	then
		local len = r:readCheckedLength()
		r.pos += len
		return r.pos
	elseif wt == WireType.Extended then
		local len = r:readCheckedLength()
		if len < 1 then
			error("WireExtended requires ByteLen >= 1")
		end
		r.pos += len
		return r.pos
	end
	error("unknown wire type: " .. tostring(wt))
end

local function validatedMaxDepth(options: DecodeOptions?): number
	local maxDepth = if options ~= nil and options.maxDepth ~= nil
		then options.maxDepth
		else WireType.MaxNestingDepth
	if maxDepth < 1 or maxDepth > WireType.MaxNestingDepth then
		error("maxDepth must be between 1 and " .. tostring(WireType.MaxNestingDepth))
	end
	return maxDepth
end

local function validatePacket(buf: buffer, options: DecodeOptions?)
	local maxDepth = validatedMaxDepth(options)
	local maxMsgBytes = if options ~= nil and options.maxMessageBytes ~= nil
		then options.maxMessageBytes
		else WireType.DefaultMaxMessageBytes
	if buffer.len(buf) > maxMsgBytes then
		error("packet size exceeds maxMessageBytes")
	end
	local budget = newBudget(
		if options ~= nil then options.maxCollectionElements else nil,
		if options ~= nil then options.maxAllocBytes else nil
	)
	local r = DecoderImpl.new(buf)
	while r:hasMore() do
		local fnum, wt = r:readTag()
		if fnum == 0 then
			decodeSchemaMetaSubMsg(r, 0, maxDepth, budget)
		else
			skipAndValidateValue(r, wt, 0, maxDepth, false, true, budget)
		end
	end
end

local function readField0SchemaMeta(buf: buffer, options: DecodeOptions?): SchemaMeta?
	local maxDepth = validatedMaxDepth(options)
	local maxMsgBytes = if options ~= nil and options.maxMessageBytes ~= nil
		then options.maxMessageBytes
		else WireType.DefaultMaxMessageBytes
	if buffer.len(buf) > maxMsgBytes then
		error("packet size exceeds maxMessageBytes")
	end
	local budget = newBudget(
		if options ~= nil then options.maxCollectionElements else nil,
		if options ~= nil then options.maxAllocBytes else nil
	)
	local r = DecoderImpl.new(buf)
	local merged: SchemaMeta? = nil
	while r:hasMore() do
		local fnum, wt = r:readTag()
		if fnum == 0 then
			local block = decodeSchemaMetaSubMsg(r, 0, maxDepth, budget)
			if merged == nil then
				merged = newSchemaMeta("")
			end
			mergeSchemaMeta(merged :: SchemaMeta, block, false)
		else
			fastSkipValue(r, wt)
		end
	end
	return merged
end

local decoderModule = {}
decoderModule.new = DecoderImpl.new
decoderModule.newBudget = newBudget
decoderModule.newSchemaMeta = newSchemaMeta
decoderModule.cloneSchemaMeta = cloneSchemaMeta
decoderModule.mergeSchemaMeta = mergeSchemaMeta
decoderModule.decodeSchemaMetaSubMsg = decodeSchemaMetaSubMsg
decoderModule.skipAndValidateValue = skipAndValidateValue
decoderModule.fastSkipValue = fastSkipValue
decoderModule.validatePacket = validatePacket
decoderModule.validatedMaxDepth = validatedMaxDepth
decoderModule.readField0SchemaMeta = readField0SchemaMeta

return decoderModule
