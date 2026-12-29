-- Lua 5.4 / 5.5 / Love2D / Defold compatibility polyfill for Luau's native
-- `buffer` and `bit32` libraries plus `table.create` and `table.clear`.
-- Uses `string.pack` / `string.unpack` when available (Lua 5.3+) and includes
-- pure-Lua IEEE-754 fallbacks for LuaJIT / Love2D / Defold environments.

local compat = {}

local TWO32 = 4294967296
local hasPack = (string.pack ~= nil and string.unpack ~= nil)

-- bit32 polyfill (compatible with Lua 5.1, LuaJIT, Lua 5.4, and Lua 5.5)

local function buildBit32()
	if _G.bit32 ~= nil then
		return _G.bit32
	end
	local b32 = {}

	local function u32(x)
		return x % TWO32
	end

	function b32.band(...)
		local n = select("#", ...)
		if n == 0 then
			return 0xFFFFFFFF
		end
		local acc = u32(select(1, ...))
		for i = 2, n do
			local b = u32(select(i, ...))
			local res = 0
			local bitVal = 1
			local a = acc
			while a > 0 and b > 0 do
				local aBit = a % 2
				local bBit = b % 2
				if aBit == 1 and bBit == 1 then
					res = res + bitVal
				end
				a = (a - aBit) / 2
				b = (b - bBit) / 2
				bitVal = bitVal * 2
			end
			acc = res
		end
		return acc
	end

	function b32.bor(...)
		local n = select("#", ...)
		if n == 0 then
			return 0
		end
		local acc = u32(select(1, ...))
		for i = 2, n do
			local b = u32(select(i, ...))
			local res = 0
			local bitVal = 1
			local a = acc
			while a > 0 or b > 0 do
				local aBit = a % 2
				local bBit = b % 2
				if aBit == 1 or bBit == 1 then
					res = res + bitVal
				end
				a = (a - aBit) / 2
				b = (b - bBit) / 2
				bitVal = bitVal * 2
			end
			acc = res
		end
		return acc
	end

	function b32.bxor(...)
		local n = select("#", ...)
		if n == 0 then
			return 0
		end
		local acc = u32(select(1, ...))
		for i = 2, n do
			local b = u32(select(i, ...))
			local res = 0
			local bitVal = 1
			local a = acc
			while a > 0 or b > 0 do
				local aBit = a % 2
				local bBit = b % 2
				if aBit ~= bBit then
					res = res + bitVal
				end
				a = (a - aBit) / 2
				b = (b - bBit) / 2
				bitVal = bitVal * 2
			end
			acc = res
		end
		return acc
	end

	function b32.bnot(x)
		return (0xFFFFFFFF - u32(x)) % TWO32
	end

	function b32.btest(...)
		return b32.band(...) ~= 0
	end

	function b32.lshift(x, disp)
		if disp < 0 then
			return b32.rshift(x, -disp)
		end
		if disp >= 32 then
			return 0
		end
		return (u32(x) * (2 ^ disp)) % TWO32
	end

	function b32.rshift(x, disp)
		if disp < 0 then
			return b32.lshift(x, -disp)
		end
		if disp >= 32 then
			return 0
		end
		return math.floor(u32(x) / (2 ^ disp))
	end

	function b32.arshift(x, disp)
		local v = u32(x)
		if disp <= 0 then
			return b32.lshift(v, -disp)
		end
		if disp >= 32 then
			return v >= 0x80000000 and 0xFFFFFFFF or 0
		end
		local shifted = math.floor(v / (2 ^ disp))
		if v >= 0x80000000 then
			local fill = TWO32 - (2 ^ (32 - disp))
			return shifted + fill
		end
		return shifted
	end

	function b32.lrotate(x, disp)
		local v = u32(x)
		local d = disp % 32
		if d == 0 then
			return v
		end
		return b32.bor(b32.lshift(v, d), b32.rshift(v, 32 - d))
	end

	function b32.rrotate(x, disp)
		return b32.lrotate(x, -disp)
	end

	function b32.countrz(x)
		local v = u32(x)
		if v == 0 then
			return 32
		end
		local c = 0
		while v % 2 == 0 do
			v = v / 2
			c = c + 1
		end
		return c
	end

	function b32.countlz(x)
		local v = u32(x)
		if v == 0 then
			return 32
		end
		local c = 0
		while v < 0x80000000 do
			v = v * 2
			c = c + 1
		end
		return c
	end

	function b32.extract(n, field, width)
		local w = width or 1
		return math.floor(u32(n) / (2 ^ field)) % (2 ^ w)
	end

	function b32.replace(n, v, field, width)
		local w = width or 1
		local mask = ((2 ^ w) - 1) * (2 ^ field)
		return b32.bor(b32.band(u32(n), b32.bnot(mask)), b32.lshift(v % (2 ^ w), field))
	end

	return b32
end

local bit32Lib = buildBit32()

-- Pure-Lua IEEE-754 float32 / float64 fallback for LuaJIT / Love2D / Defold

local function packFloat32Fallback(v)
	if v ~= v then
		return "\x00\x00\xC0\x7F"
	end
	local sign = 0
	if v < 0 or (v == 0 and (1 / v) < 0) then
		sign = 1
		v = -v
	end
	if v == math.huge then
		return string.char(0, 0, 0x80, sign * 128 + 0x7F)
	end
	if v == 0 then
		return string.char(0, 0, 0, sign * 128)
	end
	local mant, exp = math.frexp(v)
	exp = exp + 126
	local bits
	if exp <= 0 then
		local frac = math.floor(mant * (2 ^ (24 + exp)) + 0.5)
		bits = sign * 0x80000000 + frac
	elseif exp >= 255 then
		bits = sign * 0x80000000 + 0x7F800000
	else
		local frac = math.floor((mant * 2 - 1) * 8388608 + 0.5)
		if frac >= 8388608 then
			frac = 0
			exp = exp + 1
		end
		bits = sign * 0x80000000 + exp * 8388608 + frac
	end
	return string.char(
		bits % 256,
		math.floor(bits / 256) % 256,
		math.floor(bits / 65536) % 256,
		math.floor(bits / 16777216) % 256
	)
end

local function unpackFloat32Fallback(b0, b1, b2, b3)
	local sign = b3 >= 128 and -1 or 1
	local exp = (b3 % 128) * 2 + math.floor(b2 / 128)
	local mant = (b2 % 128) * 65536 + b1 * 256 + b0
	if exp == 255 then
		if mant == 0 then
			return sign * math.huge
		end
		return 0 / 0
	elseif exp == 0 then
		if mant == 0 then
			return sign == -1 and -0.0 or 0.0
		end
		return sign * math.ldexp(mant, -149)
	end
	return sign * math.ldexp(mant + 8388608, exp - 150)
end

local function packFloat64Fallback(v)
	if v ~= v then
		return "\x00\x00\x00\x00\x00\x00\xF8\x7F"
	end
	local sign = 0
	if v < 0 or (v == 0 and (1 / v) < 0) then
		sign = 1
		v = -v
	end
	if v == math.huge then
		return string.char(0, 0, 0, 0, 0, 0, 0xF0, sign * 128 + 0x7F)
	end
	if v == 0 then
		return string.char(0, 0, 0, 0, 0, 0, 0, sign * 128)
	end
	local mant, exp = math.frexp(v)
	exp = exp + 1022
	local lo, hi
	if exp <= 0 then
		local scaled = mant * (2 ^ (53 + exp))
		hi = math.floor(scaled / TWO32)
		lo = math.floor(scaled % TWO32 + 0.5)
		if lo >= TWO32 then
			lo = 0
			hi = hi + 1
		end
		hi = sign * 0x80000000 + hi
	elseif exp >= 2047 then
		lo = 0
		hi = sign * 0x80000000 + 0x7FF00000
	else
		local frac = (mant * 2 - 1) * 4503599627370496
		hi = math.floor(frac / TWO32)
		lo = math.floor(frac % TWO32 + 0.5)
		if lo >= TWO32 then
			lo = 0
			hi = hi + 1
		end
		hi = sign * 0x80000000 + exp * 1048576 + hi
	end
	return string.char(
		lo % 256,
		math.floor(lo / 256) % 256,
		math.floor(lo / 65536) % 256,
		math.floor(lo / 16777216) % 256,
		hi % 256,
		math.floor(hi / 256) % 256,
		math.floor(hi / 65536) % 256,
		math.floor(hi / 16777216) % 256
	)
end

local function unpackFloat64Fallback(b0, b1, b2, b3, b4, b5, b6, b7)
	local sign = b7 >= 128 and -1 or 1
	local exp = (b7 % 128) * 16 + math.floor(b6 / 16)
	local mantHi = (b6 % 16) * 65536 + b5 * 256 + b4
	local mantLo = b3 * 16777216 + b2 * 65536 + b1 * 256 + b0
	local mant = mantHi * TWO32 + mantLo
	if exp == 2047 then
		if mant == 0 then
			return sign * math.huge
		end
		return 0 / 0
	elseif exp == 0 then
		if mant == 0 then
			return sign == -1 and -0.0 or 0.0
		end
		return sign * math.ldexp(mant, -1074)
	end
	return sign * math.ldexp(mant + 4503599627370496, exp - 1075)
end

-- Luau `buffer` polyfill backed by 0-indexed byte array

local BUFFER_MT = { _omnibuf_compat_buffer = true }

local function checkBounds(b, offset, width)
	if offset < 0 or offset + width > b._len then
		error("buffer access out of bounds")
	end
end

local bufferLib = {}

function bufferLib.create(size)
	local data = {}
	for i = 0, size - 1 do
		data[i] = 0
	end
	return setmetatable({ _len = size, _data = data }, BUFFER_MT)
end

function bufferLib.fromstring(str)
	local len = #str
	local data = {}
	for i = 1, len do
		data[i - 1] = string.byte(str, i)
	end
	return setmetatable({ _len = len, _data = data }, BUFFER_MT)
end

function bufferLib.len(b)
	return b._len
end

function bufferLib.tostring(b)
	if b._len == 0 then
		return ""
	end
	local chunks = {}
	local d = b._data
	local i = 0
	local n = b._len
	while i < n do
		local endIdx = i + 4096
		if endIdx > n then
			endIdx = n
		end
		local tmp = {}
		local k = 1
		for j = i, endIdx - 1 do
			tmp[k] = string.char(d[j])
			k = k + 1
		end
		chunks[#chunks + 1] = table.concat(tmp)
		i = endIdx
	end
	return table.concat(chunks)
end

function bufferLib.readu8(b, offset)
	checkBounds(b, offset, 1)
	return b._data[offset]
end

function bufferLib.writeu8(b, offset, value)
	checkBounds(b, offset, 1)
	b._data[offset] = math.floor(value) % 256
end

function bufferLib.readi8(b, offset)
	local v = bufferLib.readu8(b, offset)
	return v >= 128 and (v - 256) or v
end

function bufferLib.writei8(b, offset, value)
	bufferLib.writeu8(b, offset, value)
end

function bufferLib.readu16(b, offset)
	checkBounds(b, offset, 2)
	local d = b._data
	return d[offset] + d[offset + 1] * 256
end

function bufferLib.writeu16(b, offset, value)
	checkBounds(b, offset, 2)
	local v = math.floor(value) % 65536
	local d = b._data
	d[offset] = v % 256
	d[offset + 1] = math.floor(v / 256)
end

function bufferLib.readi16(b, offset)
	local v = bufferLib.readu16(b, offset)
	return v >= 32768 and (v - 65536) or v
end

function bufferLib.writei16(b, offset, value)
	bufferLib.writeu16(b, offset, value)
end

function bufferLib.readu32(b, offset)
	checkBounds(b, offset, 4)
	local d = b._data
	return d[offset] + d[offset + 1] * 256 + d[offset + 2] * 65536 + d[offset + 3] * 16777216
end

function bufferLib.writeu32(b, offset, value)
	checkBounds(b, offset, 4)
	local v = math.floor(value) % TWO32
	local d = b._data
	d[offset] = v % 256
	d[offset + 1] = math.floor(v / 256) % 256
	d[offset + 2] = math.floor(v / 65536) % 256
	d[offset + 3] = math.floor(v / 16777216) % 256
end

function bufferLib.readi32(b, offset)
	local v = bufferLib.readu32(b, offset)
	return v >= 0x80000000 and (v - TWO32) or v
end

function bufferLib.writei32(b, offset, value)
	bufferLib.writeu32(b, offset, value)
end

function bufferLib.readf32(b, offset)
	checkBounds(b, offset, 4)
	local d = b._data
	if hasPack then
		local raw = string.char(d[offset], d[offset + 1], d[offset + 2], d[offset + 3])
		return (string.unpack("<f", raw))
	end
	return unpackFloat32Fallback(d[offset], d[offset + 1], d[offset + 2], d[offset + 3])
end

function bufferLib.writef32(b, offset, value)
	checkBounds(b, offset, 4)
	local raw = hasPack and string.pack("<f", value) or packFloat32Fallback(value)
	local d = b._data
	d[offset] = string.byte(raw, 1)
	d[offset + 1] = string.byte(raw, 2)
	d[offset + 2] = string.byte(raw, 3)
	d[offset + 3] = string.byte(raw, 4)
end

function bufferLib.readf64(b, offset)
	checkBounds(b, offset, 8)
	local d = b._data
	if hasPack then
		local raw = string.char(
			d[offset],
			d[offset + 1],
			d[offset + 2],
			d[offset + 3],
			d[offset + 4],
			d[offset + 5],
			d[offset + 6],
			d[offset + 7]
		)
		return (string.unpack("<d", raw))
	end
	return unpackFloat64Fallback(
		d[offset],
		d[offset + 1],
		d[offset + 2],
		d[offset + 3],
		d[offset + 4],
		d[offset + 5],
		d[offset + 6],
		d[offset + 7]
	)
end

function bufferLib.writef64(b, offset, value)
	checkBounds(b, offset, 8)
	local raw = hasPack and string.pack("<d", value) or packFloat64Fallback(value)
	local d = b._data
	for i = 0, 7 do
		d[offset + i] = string.byte(raw, i + 1)
	end
end

function bufferLib.readstring(b, offset, count)
	checkBounds(b, offset, count)
	if count == 0 then
		return ""
	end
	local out = {}
	local d = b._data
	for i = 0, count - 1 do
		out[i + 1] = string.char(d[offset + i])
	end
	return table.concat(out)
end

function bufferLib.writestring(b, offset, value, count)
	local len = count or #value
	checkBounds(b, offset, len)
	local d = b._data
	for i = 0, len - 1 do
		d[offset + i] = string.byte(value, i + 1)
	end
end

function bufferLib.copy(target, targetOffset, source, sourceOffset, count)
	local srcOff = sourceOffset or 0
	local n = count or (source._len - srcOff)
	if n <= 0 then
		return
	end
	checkBounds(source, srcOff, n)
	checkBounds(target, targetOffset, n)
	local td = target._data
	local sd = source._data
	if target == source and targetOffset > srcOff and targetOffset < srcOff + n then
		for i = n - 1, 0, -1 do
			td[targetOffset + i] = sd[srcOff + i]
		end
	else
		for i = 0, n - 1 do
			td[targetOffset + i] = sd[srcOff + i]
		end
	end
end

function bufferLib.fill(b, offset, value, count)
	local n = count or (b._len - offset)
	if n <= 0 then
		return
	end
	checkBounds(b, offset, n)
	local byteVal = math.floor(value) % 256
	local d = b._data
	for i = 0, n - 1 do
		d[offset + i] = byteVal
	end
end

function compat.isBuffer(v)
	return type(v) == "table" and getmetatable(v) == BUFFER_MT
end

compat.buffer = bufferLib
compat.bit32 = bit32Lib

function compat.install()
	if _G.buffer == nil then
		_G.buffer = bufferLib
	end
	if _G.bit32 == nil then
		_G.bit32 = bit32Lib
	end
	if _G.typeof == nil then
		_G.typeof = function(v)
			if compat.isBuffer(v) then
				return "buffer"
			end
			return type(v)
		end
	end
	if table.create == nil then
		table.create = function(n, value)
			local t = {}
			if value ~= nil then
				for i = 1, n do
					t[i] = value
				end
			end
			return t
		end
	end
	if table.clear == nil then
		table.clear = function(t)
			for k in pairs(t) do
				t[k] = nil
			end
		end
	end
	return compat
end

return compat
