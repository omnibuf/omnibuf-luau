--!strict
--!native
--!optimize 2
-- OmniBuf v1 DRAFT-1 wire primitives, exact 64-bit integer helpers, ZigZag,
-- 32-bit SWAR bulk helpers, strict UTF-8 validation, and base64 encoding.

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
	CollectionBool = 2,
	MaxFieldNumber = 536870911,
	Field0EncodedTag = 0x19,
	MaxNestingDepth = 32,
	DefaultMaxCollectionElements = 16 * 1024 * 1024,
	DefaultMaxAllocBytes = 64 * 1024 * 1024,
	DefaultMaxMessageBytes = 64 * 1024 * 1024,
}

export type Int64 = {
	lo: number,
	hi: number,
	signed: boolean,
}

local TWO32 = 4294967296
local MAX_SAFE_INT = 9007199254740991 -- 2^53 - 1
local DEC_CHUNK = 1000000 -- 10^6; 999999 * 2^32 + (2^32 - 1) < 2^53

local wire = {}
wire.WireType = WireType
wire.TWO32 = TWO32
wire.MAX_SAFE_INT = MAX_SAFE_INT

function wire.isValidCollectionType(wt: number): boolean
	return wt >= 0 and wt <= 15 and wt ~= WireType.BoolTrue
end

function wire.isValidMapKeyType(wt: number): boolean
	return wt == WireType.Uint
		or wt == WireType.Sint
		or wt == WireType.BoolFalse
		or wt == WireType.Fixed32
		or wt == WireType.Fixed64
		or wt == WireType.Sfixed32
		or wt == WireType.Sfixed64
		or wt == WireType.String
end

function wire.fixedCollectionWidth(wt: number): number
	if wt == WireType.BoolFalse then
		return 1
	elseif wt == WireType.Fixed32 or wt == WireType.Sfixed32 or wt == WireType.Float32 then
		return 4
	elseif wt == WireType.Fixed64 or wt == WireType.Sfixed64 or wt == WireType.Float64 then
		return 8
	end
	return 0
end

-- Exact 64-bit integer constructors (lo and hi are unsigned 32-bit numbers)

function wire.u64(lo: number, hi: number): Int64
	return {
		lo = bit32.band(lo, 0xFFFFFFFF),
		hi = bit32.band(hi, 0xFFFFFFFF),
		signed = false,
	}
end

function wire.i64(lo: number, hi: number): Int64
	return {
		lo = bit32.band(lo, 0xFFFFFFFF),
		hi = bit32.band(hi, 0xFFFFFFFF),
		signed = true,
	}
end

function wire.isInt64(v: any): boolean
	return type(v) == "table"
		and type(v.lo) == "number"
		and type(v.hi) == "number"
		and type(v.signed) == "boolean"
end

function wire.u64FromNumber(n: number): Int64
	if n == 0 then
		return { lo = 0, hi = 0, signed = false }
	end
	if n < 0 then
		local pos = -n
		local pLo = pos % TWO32
		local pHi = math.floor(pos / TWO32) % TWO32
		local invLo = bit32.bnot(pLo)
		local invHi = bit32.bnot(pHi)
		local lo = (invLo + 1) % TWO32
		local carry = if invLo == 0xFFFFFFFF then 1 else 0
		local hi = (invHi + carry) % TWO32
		return { lo = lo, hi = hi, signed = false }
	end
	local lo = n % TWO32
	local hi = math.floor(n / TWO32) % TWO32
	return { lo = lo, hi = hi, signed = false }
end

function wire.i64FromNumber(n: number): Int64
	local v = wire.u64FromNumber(n)
	v.signed = true
	return v
end

function wire.toU64(v: number | string | Int64): Int64
	if type(v) == "number" then
		return wire.u64FromNumber(v)
	elseif type(v) == "string" then
		return wire.u64FromDecimal(v)
	end
	return { lo = bit32.band(v.lo, 0xFFFFFFFF), hi = bit32.band(v.hi, 0xFFFFFFFF), signed = false }
end

function wire.toI64(v: number | string | Int64): Int64
	if type(v) == "number" then
		return wire.i64FromNumber(v)
	elseif type(v) == "string" then
		return wire.i64FromDecimal(v)
	end
	return { lo = bit32.band(v.lo, 0xFFFFFFFF), hi = bit32.band(v.hi, 0xFFFFFFFF), signed = true }
end

function wire.u64ToNumber(v: Int64): number
	return v.hi * TWO32 + v.lo
end

function wire.i64ToNumber(v: Int64): number
	if v.hi >= 0x80000000 then
		local invLo = bit32.bnot(v.lo)
		local invHi = bit32.bnot(v.hi)
		local magLo = (invLo + 1) % TWO32
		local carry = if invLo == 0xFFFFFFFF then 1 else 0
		local magHi = (invHi + carry) % TWO32
		return -(magHi * TWO32 + magLo)
	end
	return v.hi * TWO32 + v.lo
end

function wire.u64IsZero(v: Int64): boolean
	return v.lo == 0 and v.hi == 0
end

function wire.u64Equal(a: Int64, b: Int64): boolean
	return a.lo == b.lo and a.hi == b.hi
end

function wire.u64Compare(a: Int64, b: Int64): number
	if a.hi ~= b.hi then
		return if a.hi < b.hi then -1 else 1
	end
	if a.lo ~= b.lo then
		return if a.lo < b.lo then -1 else 1
	end
	return 0
end

function wire.i64Compare(a: Int64, b: Int64): number
	local aNeg = a.hi >= 0x80000000
	local bNeg = b.hi >= 0x80000000
	if aNeg ~= bNeg then
		return if aNeg then -1 else 1
	end
	return wire.u64Compare(a, b)
end

function wire.u64Add(a: Int64, b: Int64): Int64
	local loSum = a.lo + b.lo
	local carry = math.floor(loSum / TWO32)
	local lo = loSum % TWO32
	local hi = (a.hi + b.hi + carry) % TWO32
	return { lo = lo, hi = hi, signed = a.signed }
end

function wire.u64AddNumber(a: Int64, delta: number): Int64
	return wire.u64Add(a, wire.u64FromNumber(delta))
end

function wire.u64ToDecimal(lo: number, hi: number): string
	if hi == 0 then
		return string.format("%.0f", lo)
	end
	if hi < 0x200000 then
		return string.format("%.0f", hi * TWO32 + lo)
	end
	local chunks: { string } = {}
	local curLo = lo
	local curHi = hi
	while curHi > 0 or curLo > 0 do
		local qHi = math.floor(curHi / DEC_CHUNK)
		local rHi = curHi - qHi * DEC_CHUNK
		local mid = rHi * TWO32 + curLo
		local qLo = math.floor(mid / DEC_CHUNK)
		local rem = mid - qLo * DEC_CHUNK
		curHi = qHi
		curLo = qLo
		if curHi > 0 or curLo > 0 then
			table.insert(chunks, string.format("%06.0f", rem))
		else
			table.insert(chunks, string.format("%.0f", rem))
		end
	end
	local n = #chunks
	local rev: { string } = table.create(n, "")
	for i = 1, n do
		rev[i] = chunks[n - i + 1]
	end
	return table.concat(rev)
end

function wire.i64ToDecimal(lo: number, hi: number): string
	if hi < 0x80000000 then
		return wire.u64ToDecimal(lo, hi)
	end
	local invLo = bit32.bnot(lo)
	local invHi = bit32.bnot(hi)
	local magLo = (invLo + 1) % TWO32
	local carry = if invLo == 0xFFFFFFFF then 1 else 0
	local magHi = (invHi + carry) % TWO32
	return "-" .. wire.u64ToDecimal(magLo, magHi)
end

function wire.u64FromDecimal(s: string): Int64
	if #s == 0 then
		error("invalid unsigned 64-bit decimal string: " .. s)
	end
	local lo = 0
	local hi = 0
	for i = 1, #s do
		local d = string.byte(s, i) - 48
		if d < 0 or d > 9 then
			error("invalid unsigned 64-bit decimal string: " .. s)
		end
		local newLo = lo * 10 + d
		local carry = math.floor(newLo / TWO32)
		lo = newLo % TWO32
		hi = (hi * 10 + carry) % TWO32
	end
	return { lo = lo, hi = hi, signed = false }
end

function wire.i64FromDecimal(s: string): Int64
	if string.sub(s, 1, 1) == "-" then
		local mag = wire.u64FromDecimal(string.sub(s, 2))
		local invLo = bit32.bnot(mag.lo)
		local invHi = bit32.bnot(mag.hi)
		local lo = (invLo + 1) % TWO32
		local carry = if invLo == 0xFFFFFFFF then 1 else 0
		local hi = (invHi + carry) % TWO32
		return { lo = lo, hi = hi, signed = true }
	end
	local v = wire.u64FromDecimal(s)
	v.signed = true
	return v
end

-- ZigZag encoding and decoding (32-bit and exact 64-bit)

function wire.toInt32(n: number): number
	local u = bit32.band(n, 0xFFFFFFFF)
	if u >= 0x80000000 then
		return u - TWO32
	end
	return u
end

function wire.zigzag32Encode(n: number): number
	local n32 = bit32.band(n, 0xFFFFFFFF)
	local mask = if bit32.btest(n32, 0x80000000) then 0xFFFFFFFF else 0
	return bit32.bxor(bit32.lshift(n32, 1), mask)
end

function wire.zigzag32Decode(u: number): number
	local u32 = bit32.band(u, 0xFFFFFFFF)
	local mask = if bit32.btest(u32, 1) then 0xFFFFFFFF else 0
	local raw = bit32.bxor(bit32.rshift(u32, 1), mask)
	if raw >= 0x80000000 then
		return raw - TWO32
	end
	return raw
end

function wire.zigzag64Encode(lo: number, hi: number): (number, number)
	local mask = if bit32.btest(hi, 0x80000000) then 0xFFFFFFFF else 0
	local shlHi = bit32.bor(bit32.lshift(hi, 1), bit32.rshift(lo, 31))
	local shlLo = bit32.lshift(lo, 1)
	return bit32.bxor(shlLo, mask), bit32.bxor(shlHi, mask)
end

function wire.zigzag64Decode(lo: number, hi: number): (number, number)
	local mask = if bit32.btest(lo, 1) then 0xFFFFFFFF else 0
	local shrLo = bit32.bor(bit32.rshift(lo, 1), bit32.lshift(bit32.band(hi, 1), 31))
	local shrHi = bit32.rshift(hi, 1)
	return bit32.bxor(shrLo, mask), bit32.bxor(shrHi, mask)
end

-- Prefix-Varint helpers (TZCNT encoding: 1, 2, 4, or 9 bytes)

function wire.varintWidth(lo: number, hi: number): number
	if hi == 0 then
		if lo < 128 then
			return 1
		elseif lo < 16384 then
			return 2
		elseif lo < 536870912 then
			return 4
		end
	end
	return 9
end

function wire.makeTagParts(fieldNumber: number, wireType: number): (number, number)
	local lo = bit32.bor(bit32.lshift(fieldNumber, 4), bit32.band(wireType, 0x0F))
	local hi = bit32.rshift(fieldNumber, 28)
	return lo, hi
end

-- 32-bit SWAR bulk primitives (modeled on omnibuf-go/wire/simd_swar.go)

function wire.isAsciiSWAR(buf: buffer, offset: number, length: number): boolean
	if length >= 16 then
		local endPos = offset + length
		local w = bit32.bor(
			bit32.bor(buffer.readu32(buf, offset), buffer.readu32(buf, offset + 4)),
			bit32.bor(buffer.readu32(buf, offset + 8), buffer.readu32(buf, offset + 12))
		)
		local lim = endPos - 16
		local i = offset + 16
		while i < lim do
			w = bit32.bor(
				w,
				bit32.bor(
					bit32.bor(buffer.readu32(buf, i), buffer.readu32(buf, i + 4)),
					bit32.bor(buffer.readu32(buf, i + 8), buffer.readu32(buf, i + 12))
				)
			)
			i += 16
		end
		if lim > offset then
			w = bit32.bor(
				w,
				bit32.bor(
					bit32.bor(buffer.readu32(buf, lim), buffer.readu32(buf, lim + 4)),
					bit32.bor(buffer.readu32(buf, lim + 8), buffer.readu32(buf, lim + 12))
				)
			)
		end
		return bit32.band(w, 0x80808080) == 0
	elseif length >= 4 then
		local endPos = offset + length
		local w = bit32.bor(buffer.readu32(buf, offset), buffer.readu32(buf, endPos - 4))
		if length > 8 then
			w = bit32.bor(
				w,
				bit32.bor(buffer.readu32(buf, offset + 4), buffer.readu32(buf, endPos - 8))
			)
		end
		return bit32.band(w, 0x80808080) == 0
	end
	for i = offset, offset + length - 1 do
		if buffer.readu8(buf, i) >= 0x80 then
			return false
		end
	end
	return true
end

function wire.validBoolBytesSWAR(buf: buffer, offset: number, length: number): boolean
	local i = offset
	local endPos = offset + length
	while i + 16 <= endPos do
		local w0 = buffer.readu32(buf, i)
		local w1 = buffer.readu32(buf, i + 4)
		local w2 = buffer.readu32(buf, i + 8)
		local w3 = buffer.readu32(buf, i + 12)
		if bit32.btest(bit32.bor(w0, w1, w2, w3), 0xFEFEFEFE) then
			return false
		end
		i += 16
	end
	while i + 4 <= endPos do
		if bit32.btest(buffer.readu32(buf, i), 0xFEFEFEFE) then
			return false
		end
		i += 4
	end
	if i < endPos and length >= 4 then
		return not bit32.btest(buffer.readu32(buf, endPos - 4), 0xFEFEFEFE)
	end
	while i < endPos do
		if buffer.readu8(buf, i) > 1 then
			return false
		end
		i += 1
	end
	return true
end

-- Decodes up to `count` 1-byte prefix-varints 4 lanes at a time into `dst` starting at `dstIndex`.
-- Returns (decodedCount, newOffset).
function wire.decode1BVarintsUint32SWAR(
	buf: buffer,
	offset: number,
	endPos: number,
	dst: { number },
	dstIndex: number,
	count: number
): (number, number)
	local avail = endPos - offset
	local limit = if avail < count then avail else count
	local decoded = 0
	local pos = offset
	local outIdx = dstIndex
	while decoded + 4 <= limit do
		local w = buffer.readu32(buf, pos)
		if bit32.band(w, 0x01010101) ~= 0x01010101 then
			break
		end
		dst[outIdx] = bit32.band(bit32.rshift(w, 1), 0x7F)
		dst[outIdx + 1] = bit32.band(bit32.rshift(w, 9), 0x7F)
		dst[outIdx + 2] = bit32.band(bit32.rshift(w, 17), 0x7F)
		dst[outIdx + 3] = bit32.rshift(w, 25)
		pos += 4
		outIdx += 4
		decoded += 4
	end
	return decoded, pos
end

function wire.decode1BVarintsSint32SWAR(
	buf: buffer,
	offset: number,
	endPos: number,
	dst: { number },
	dstIndex: number,
	count: number
): (number, number)
	local avail = endPos - offset
	local limit = if avail < count then avail else count
	local decoded = 0
	local pos = offset
	local outIdx = dstIndex
	while decoded + 4 <= limit do
		local w = buffer.readu32(buf, pos)
		if bit32.band(w, 0x01010101) ~= 0x01010101 then
			break
		end
		local u0 = bit32.band(bit32.rshift(w, 1), 0x7F)
		local u1 = bit32.band(bit32.rshift(w, 9), 0x7F)
		local u2 = bit32.band(bit32.rshift(w, 17), 0x7F)
		local u3 = bit32.rshift(w, 25)
		dst[outIdx] = if bit32.btest(u0, 1) then -bit32.rshift(u0, 1) - 1 else bit32.rshift(u0, 1)
		dst[outIdx + 1] = if bit32.btest(u1, 1)
			then -bit32.rshift(u1, 1) - 1
			else bit32.rshift(u1, 1)
		dst[outIdx + 2] = if bit32.btest(u2, 1)
			then -bit32.rshift(u2, 1) - 1
			else bit32.rshift(u2, 1)
		dst[outIdx + 3] = if bit32.btest(u3, 1)
			then -bit32.rshift(u3, 1) - 1
			else bit32.rshift(u3, 1)
		pos += 4
		outIdx += 4
		decoded += 4
	end
	return decoded, pos
end

-- Strict RFC 3629 UTF-8 validation directly over a native buffer slice [offset, offset + len)

function wire.isValidUtf8Buffer(buf: buffer, offset: number, length: number): boolean
	local i = offset
	local endPos = offset + length
	-- Fast-path 16 ASCII bytes per iteration via 4x SWAR u32 reads
	while i + 16 <= endPos do
		local w0 = buffer.readu32(buf, i)
		local w1 = buffer.readu32(buf, i + 4)
		local w2 = buffer.readu32(buf, i + 8)
		local w3 = buffer.readu32(buf, i + 12)
		if bit32.btest(bit32.bor(w0, w1, w2, w3), 0x80808080) then
			break
		end
		i += 16
	end
	while i + 4 <= endPos do
		if bit32.btest(buffer.readu32(buf, i), 0x80808080) then
			break
		end
		i += 4
	end
	while i < endPos do
		local b0 = buffer.readu8(buf, i)
		if b0 < 0x80 then
			i += 1
		elseif b0 >= 0xC2 and b0 <= 0xDF then
			if i + 2 > endPos then
				return false
			end
			local b1 = buffer.readu8(buf, i + 1)
			if b1 < 0x80 or b1 > 0xBF then
				return false
			end
			i += 2
		elseif b0 == 0xE0 then
			if i + 3 > endPos then
				return false
			end
			local b1 = buffer.readu8(buf, i + 1)
			local b2 = buffer.readu8(buf, i + 2)
			if b1 < 0xA0 or b1 > 0xBF or b2 < 0x80 or b2 > 0xBF then
				return false
			end
			i += 3
		elseif (b0 >= 0xE1 and b0 <= 0xEC) or b0 == 0xEE or b0 == 0xEF then
			if i + 3 > endPos then
				return false
			end
			local b1 = buffer.readu8(buf, i + 1)
			local b2 = buffer.readu8(buf, i + 2)
			if b1 < 0x80 or b1 > 0xBF or b2 < 0x80 or b2 > 0xBF then
				return false
			end
			i += 3
		elseif b0 == 0xED then
			-- Rejects UTF-16 surrogates U+D800..U+DFFF (b1 >= 0xA0)
			if i + 3 > endPos then
				return false
			end
			local b1 = buffer.readu8(buf, i + 1)
			local b2 = buffer.readu8(buf, i + 2)
			if b1 < 0x80 or b1 > 0x9F or b2 < 0x80 or b2 > 0xBF then
				return false
			end
			i += 3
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
			i += 4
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
			i += 4
		elseif b0 == 0xF4 then
			-- Rejects code points > U+10FFFF (b1 >= 0x90)
			if i + 4 > endPos then
				return false
			end
			local b1 = buffer.readu8(buf, i + 1)
			local b2 = buffer.readu8(buf, i + 2)
			local b3 = buffer.readu8(buf, i + 3)
			if b1 < 0x80 or b1 > 0x8F or b2 < 0x80 or b2 > 0xBF or b3 < 0x80 or b3 > 0xBF then
				return false
			end
			i += 4
		else
			return false
		end
	end
	return true
end

function wire.isValidUtf8String(s: string): boolean
	local b = buffer.fromstring(s)
	return wire.isValidUtf8Buffer(b, 0, #s)
end

-- Base64 encoding and decoding for blind JSON WireBytes and DataStore helpers

local B64_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
local B64_ENC: { [number]: number } = {}
local B64_DEC: { [number]: number } = {}
for idx = 0, 63 do
	local ch = string.byte(B64_ALPHABET, idx + 1)
	B64_ENC[idx] = ch
	B64_DEC[ch] = idx
end

function wire.base64Encode(buf: buffer, offset: number?, length: number?): string
	local start = offset or 0
	local len = length or (buffer.len(buf) - start)
	if len == 0 then
		return ""
	end
	local outLen = math.floor((len + 2) / 3) * 4
	local out = buffer.create(outLen)
	local i = start
	local endPos = start + len
	local o = 0
	while i + 3 <= endPos do
		local b0 = buffer.readu8(buf, i)
		local b1 = buffer.readu8(buf, i + 1)
		local b2 = buffer.readu8(buf, i + 2)
		local n = bit32.bor(bit32.lshift(b0, 16), bit32.lshift(b1, 8), b2)
		buffer.writeu8(out, o, B64_ENC[bit32.rshift(n, 18)])
		buffer.writeu8(out, o + 1, B64_ENC[bit32.band(bit32.rshift(n, 12), 0x3F)])
		buffer.writeu8(out, o + 2, B64_ENC[bit32.band(bit32.rshift(n, 6), 0x3F)])
		buffer.writeu8(out, o + 3, B64_ENC[bit32.band(n, 0x3F)])
		i += 3
		o += 4
	end
	local rem = endPos - i
	if rem == 1 then
		local b0 = buffer.readu8(buf, i)
		buffer.writeu8(out, o, B64_ENC[bit32.rshift(b0, 2)])
		buffer.writeu8(out, o + 1, B64_ENC[bit32.lshift(bit32.band(b0, 0x03), 4)])
		buffer.writeu8(out, o + 2, 61) -- '='
		buffer.writeu8(out, o + 3, 61)
	elseif rem == 2 then
		local b0 = buffer.readu8(buf, i)
		local b1 = buffer.readu8(buf, i + 1)
		local n = bit32.bor(bit32.lshift(b0, 8), b1)
		buffer.writeu8(out, o, B64_ENC[bit32.rshift(n, 10)])
		buffer.writeu8(out, o + 1, B64_ENC[bit32.band(bit32.rshift(n, 4), 0x3F)])
		buffer.writeu8(out, o + 2, B64_ENC[bit32.lshift(bit32.band(n, 0x0F), 2)])
		buffer.writeu8(out, o + 3, 61)
	end
	return buffer.tostring(out)
end

function wire.base64Decode(s: string): buffer
	local len = #s
	if len == 0 then
		return buffer.create(0)
	end
	if len % 4 ~= 0 then
		error("invalid base64 length")
	end
	local pad = 0
	if string.byte(s, len) == 61 then
		pad += 1
	end
	if len >= 2 and string.byte(s, len - 1) == 61 then
		if pad == 0 then
			error("invalid base64 padding")
		end
		pad += 1
	end
	local outLen = math.floor(len / 4) * 3 - pad
	local out = buffer.create(outLen)
	local o = 0
	for i = 1, len, 4 do
		local isLast = (i + 3 == len)
		local c0 = string.byte(s, i)
		local c1 = string.byte(s, i + 1)
		local c2 = string.byte(s, i + 2)
		local c3 = string.byte(s, i + 3)
		local v0 = B64_DEC[c0]
		local v1 = B64_DEC[c1]
		if v0 == nil or v1 == nil then
			error("invalid base64 character")
		end
		local v2: number?
		if c2 == 61 then
			if not isLast or c3 ~= 61 then
				error("invalid base64 padding")
			end
			v2 = 0
		else
			v2 = B64_DEC[c2]
		end
		local v3: number?
		if c3 == 61 then
			if not isLast then
				error("invalid base64 padding")
			end
			v3 = 0
		else
			v3 = B64_DEC[c3]
		end
		if v2 == nil or v3 == nil then
			error("invalid base64 character")
		end
		local n = bit32.bor(bit32.lshift(v0, 18), bit32.lshift(v1, 12), bit32.lshift(v2, 6), v3)
		if o < outLen then
			buffer.writeu8(out, o, bit32.band(bit32.rshift(n, 16), 0xFF))
			o += 1
		end
		if o < outLen then
			buffer.writeu8(out, o, bit32.band(bit32.rshift(n, 8), 0xFF))
			o += 1
		end
		if o < outLen then
			buffer.writeu8(out, o, bit32.band(n, 0xFF))
			o += 1
		end
	end
	return out
end

-- Hex helpers for debugging and conformance bridging

function wire.toHex(buf: buffer, offset: number?, length: number?): string
	local start = offset or 0
	local len = length or (buffer.len(buf) - start)
	if len == 0 then
		return ""
	end
	local parts: { string } = table.create(len, "")
	for i = 0, len - 1 do
		parts[i + 1] = string.format("%02x", buffer.readu8(buf, start + i))
	end
	return table.concat(parts)
end

function wire.fromHex(hex: string): buffer
	local len = #hex
	if len % 2 ~= 0 then
		error("hex string must have even length")
	end
	local outLen = math.floor(len / 2)
	local out = buffer.create(outLen)
	for i = 0, outLen - 1 do
		local byteVal = tonumber(string.sub(hex, i * 2 + 1, i * 2 + 2), 16)
		if byteVal == nil then
			error("invalid hex byte")
		end
		buffer.writeu8(out, i, byteVal)
	end
	return out
end

-- Buffer equality helper

function wire.bufferEquals(a: buffer, b: buffer): boolean
	local lenA = buffer.len(a)
	if lenA ~= buffer.len(b) then
		return false
	end
	return buffer.tostring(a) == buffer.tostring(b)
end

return wire
