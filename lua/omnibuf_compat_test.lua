-- Lua 5.4 / 5.5 / Love2D / Defold compatibility test suite.
-- Run via: lua lua/omnibuf_compat_test.lua

local compat = require("lua.compat_buffer").install()
local omnibuf = require("lua.omnibuf")

local WireType = omnibuf.WireType

local passed = 0
local failed = 0

local function test(name, fn)
	local ok, err = pcall(fn)
	if ok then
		passed = passed + 1
	else
		failed = failed + 1
		print(string.format("FAIL [%s]: %s", name, tostring(err)))
	end
end

local function assertEq(actual, expected, label)
	if actual ~= expected then
		error(
			string.format(
				"%s: expected %s, got %s",
				label or "assertEq",
				tostring(expected),
				tostring(actual)
			)
		)
	end
end

test("compat_buffer_primitives", function()
	local b = buffer.create(32)
	assertEq(buffer.len(b), 32)
	buffer.writeu8(b, 0, 0xAB)
	buffer.writei8(b, 1, -42)
	buffer.writeu16(b, 2, 0xBEEF)
	buffer.writei16(b, 4, -12345)
	buffer.writeu32(b, 6, 0xDEADBEEF)
	buffer.writei32(b, 10, -1000000)
	buffer.writef32(b, 14, 3.25)
	buffer.writef64(b, 18, -123456.789)
	buffer.writestring(b, 26, "hello!", 6)

	assertEq(buffer.readu8(b, 0), 0xAB)
	assertEq(buffer.readi8(b, 1), -42)
	assertEq(buffer.readu16(b, 2), 0xBEEF)
	assertEq(buffer.readi16(b, 4), -12345)
	assertEq(buffer.readu32(b, 6), 0xDEADBEEF)
	assertEq(buffer.readi32(b, 10), -1000000)
	assertEq(buffer.readf32(b, 14), 3.25)
	assertEq(buffer.readf64(b, 18), -123456.789)
	assertEq(buffer.readstring(b, 26, 6), "hello!")
	assertEq(typeof(b), "buffer")
end)

test("compat_buffer_overlap_copy_and_fill", function()
	local b = buffer.fromstring("ABCDEFGH")
	buffer.copy(b, 2, b, 0, 4)
	assertEq(buffer.tostring(b), "ABABCDGH")
	buffer.fill(b, 4, 90, 2) -- 'Z'
	assertEq(buffer.tostring(b), "ABABZZGH")
end)

test("compat_bit32_ops", function()
	assertEq(bit32.band(0xF0F0, 0x0FF0), 0x00F0)
	assertEq(bit32.bor(0xF000, 0x000F), 0xF00F)
	assertEq(bit32.bxor(0xFFFF, 0x0F0F), 0xF0F0)
	assertEq(bit32.bnot(0), 0xFFFFFFFF)
	assertEq(bit32.lshift(1, 31), 0x80000000)
	assertEq(bit32.rshift(0x80000000, 31), 1)
	assertEq(bit32.arshift(0x80000000, 1), 0xC0000000)
	assertEq(bit32.countrz(0x18), 3)
	assertEq(bit32.countlz(0x00FF0000), 8)
end)

test("omnibuf_lua54_packet_round_trip", function()
	local enc = omnibuf.Encoder.new()
	enc:writeTag(1, WireType.Uint)
	enc:writeVarint(64512)
	enc:writeTag(2, WireType.String)
	enc:writeString("love2d-defold-peer")
	enc:writeTag(3, WireType.BoolTrue)
	enc:writeTag(4, WireType.Uint)
	enc:writeVarint64(0xFFFFFFFF, 0xFFFFFFFF)
	enc:writeTag(5, WireType.Sint)
	enc:writeSint32(-62)
	enc:writeTag(6, WireType.Float64)
	enc:writeFloat64(0.42875)
	enc:writeTag(9, WireType.SubMsg)
	local slot = enc:reserveLen2()
	enc:writeTag(1, WireType.String)
	enc:writeString("Frankfurt")
	enc:patchLen2(slot)

	local pkt = enc:toBuffer()
	local dec = omnibuf.Decoder.new(pkt)

	local f1, w1 = dec:readTag()
	assertEq(f1, 1)
	assertEq(w1, WireType.Uint)
	local v1Lo, v1Hi = dec:readVarint64()
	assertEq(v1Lo, 64512)
	assertEq(v1Hi, 0)

	local f2, w2 = dec:readTag()
	assertEq(f2, 2)
	assertEq(w2, WireType.String)
	assertEq(dec:readString(), "love2d-defold-peer")

	local f3, w3 = dec:readTag()
	assertEq(f3, 3)
	assertEq(w3, WireType.BoolTrue)

	local f4, w4 = dec:readTag()
	assertEq(f4, 4)
	assertEq(w4, WireType.Uint)
	local v4Lo, v4Hi = dec:readVarint64()
	assertEq(v4Lo, 0xFFFFFFFF)
	assertEq(v4Hi, 0xFFFFFFFF)

	local f5, w5 = dec:readTag()
	assertEq(f5, 5)
	assertEq(w5, WireType.Sint)
	assertEq(dec:readSint32(), -62)

	local f6, w6 = dec:readTag()
	assertEq(f6, 6)
	assertEq(w6, WireType.Float64)
	assertEq(dec:readFloat64(), 0.42875)

	local f9, w9 = dec:readTag()
	assertEq(f9, 9)
	assertEq(w9, WireType.SubMsg)
	local subLen = dec:readCheckedLength()
	local sub = omnibuf.Decoder.new(dec.buf, dec.pos, dec.pos + subLen)
	local sf1, sw1 = sub:readTag()
	assertEq(sf1, 1)
	assertEq(sw1, WireType.String)
	assertEq(sub:readString(), "Frankfurt")
end)

test("omnibuf_lua54_rejects_reserved_varint_and_invalid_utf8", function()
	local badVarint = buffer.fromstring("\x08\x00")
	local ok1 = pcall(function()
		omnibuf.Decoder.new(badVarint):readVarint64()
	end)
	assertEq(ok1, false, "reserved varint rejected")

	local badUtf8 = buffer.fromstring("\xED\xA0\x80")
	assertEq(omnibuf.isValidUtf8Buffer(badUtf8, 0, 3), false, "UTF-16 surrogate rejected")
	assertEq(compat.isBuffer(badUtf8), true)
end)

test("omnibuf_lua54_writeTag_validation", function()
	local enc = omnibuf.Encoder.new()
	enc:writeTag(0, WireType.SubMsg)
	assertEq(enc:length(), 1)

	local okBadF0 = pcall(function()
		enc:writeTag(0, WireType.Uint)
	end)
	assertEq(okBadF0, false, "Field #0 non-SubMsg rejected")

	local okNeg = pcall(function()
		enc:writeTag(-1, WireType.Uint)
	end)
	assertEq(okNeg, false, "negative field number rejected")

	local okMax = pcall(function()
		enc:writeTag(WireType.MaxFieldNumber + 1, WireType.Uint)
	end)
	assertEq(okMax, false, "field number > MaxFieldNumber rejected")
end)

test("omnibuf_lua54_validatePacket_and_collections", function()
	-- Valid packet with array and map
	local enc = omnibuf.Encoder.new()
	enc:writeTag(1, WireType.Array)
	local aSlot = enc:reserveLen2()
	enc:writeByte(WireType.BoolFalse)
	enc:writeVarint(2)
	enc:writeByte(0)
	enc:writeByte(1)
	enc:patchLen2(aSlot)

	enc:writeTag(2, WireType.Map)
	local mSlot = enc:reserveLen2()
	enc:writeByte(WireType.String)
	enc:writeByte(WireType.Uint)
	enc:writeVarint(1)
	enc:writeString("k")
	enc:writeVarint(99)
	enc:patchLen2(mSlot)

	local validPkt = enc:toBuffer()
	omnibuf.validatePacket(validPkt)

	-- Verify readArrayHeader, readCollectionBool, readMapHeader directly
	local dec = omnibuf.Decoder.new(validPkt)
	local f1, w1 = dec:readTag()
	assertEq(f1, 1)
	assertEq(w1, WireType.Array)
	local aLen = dec:readCheckedLength()
	local aBody = dec:subReader(dec.pos, dec.pos + aLen)
	local elemWt, aCount = aBody:readArrayHeader()
	assertEq(elemWt, WireType.BoolFalse)
	assertEq(aCount, 2)
	assertEq(aBody:readCollectionBool(), false)
	assertEq(aBody:readCollectionBool(), true)
	dec.pos = dec.pos + aLen

	local f2, w2 = dec:readTag()
	assertEq(f2, 2)
	assertEq(w2, WireType.Map)
	local mLen = dec:readCheckedLength()
	local mBody = dec:subReader(dec.pos, dec.pos + mLen)
	local kWt, vWt, mCount = mBody:readMapHeader()
	assertEq(kWt, WireType.String)
	assertEq(vWt, WireType.Uint)
	assertEq(mCount, 1)

	-- Invalid collection bool byte must fail validatePacket
	local badBool = omnibuf.Encoder.new()
	badBool:writeTag(1, WireType.Array)
	local bSlot = badBool:reserveLen2()
	badBool:writeByte(WireType.BoolFalse)
	badBool:writeVarint(1)
	badBool:writeByte(2)
	badBool:patchLen2(bSlot)
	local okBool = pcall(function()
		omnibuf.validatePacket(badBool:toBuffer())
	end)
	assertEq(okBool, false, "non-canonical bool rejected")

	-- Trailing bytes in empty array must fail validatePacket
	local badTrail = omnibuf.Encoder.new()
	badTrail:writeTag(1, WireType.Array)
	local tSlot = badTrail:reserveLen2()
	badTrail:writeByte(WireType.Uint)
	badTrail:writeVarint(0)
	badTrail:writeByte(0xFF)
	badTrail:patchLen2(tSlot)
	local okTrail = pcall(function()
		omnibuf.validatePacket(badTrail:toBuffer())
	end)
	assertEq(okTrail, false, "empty array trailing bytes rejected")

	-- Depth 33 SubMsg must fail validatePacket
	local cur = buffer.create(0)
	for _ = 1, 33 do
		local dEnc = omnibuf.Encoder.new()
		dEnc:writeTag(1, WireType.SubMsg)
		dEnc:writeVarint(buffer.len(cur))
		if buffer.len(cur) > 0 then
			for i = 0, buffer.len(cur) - 1 do
				dEnc:writeByte(buffer.readu8(cur, i))
			end
		end
		cur = dEnc:toBuffer()
	end
	local okDepth = pcall(function()
		omnibuf.validatePacket(cur)
	end)
	assertEq(okDepth, false, "depth 33 rejected")
end)

print(string.format("Lua 5.4+ compat tests: %d passed, %d failed", passed, failed))
if failed > 0 then
	error("Lua 5.4+ compat tests failed")
end
