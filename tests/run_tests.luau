--!strict
-- Comprehensive unit test suite for omnibuf-luau run directly by the Luau CLI.

local OmniBuf = require("../src")

local wire = OmniBuf.wire
local WireType = OmniBuf.WireType
local encoder = OmniBuf.encoder
local decoder = OmniBuf.decoder
local blind = OmniBuf.blind
local opaque = OmniBuf.opaque
local structCodec = OmniBuf.struct
local roblox = OmniBuf.roblox

local passed = 0
local failed = 0

local function test(name: string, fn: () -> ())
	local ok, err = pcall(fn)
	if ok then
		passed += 1
	else
		failed += 1
		print(string.format("FAIL [%s]: %s", name, tostring(err)))
	end
end

local function assertEq(actual: any, expected: any, label: string?)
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

local function assertTrue(cond: boolean, label: string?)
	if not cond then
		error(label or "expected true")
	end
end

local function assertThrows(fn: () -> (), pattern: string?, label: string?)
	local ok, err = pcall(fn)
	if ok then
		error((label or "assertThrows") .. ": expected error, but succeeded")
	end
	if pattern ~= nil and string.find(tostring(err), pattern, 1, true) == nil then
		error(
			string.format(
				"%s: expected error containing %q, got %q",
				label or "assertThrows",
				pattern,
				tostring(err)
			)
		)
	end
end

-- 1. Prefix-Varint boundaries & exact 64-bit precision

test("varint_boundaries_1_2_4_9_bytes", function()
	local cases: { { lo: number, hi: number, width: number } } = {
		{ lo = 0, hi = 0, width = 1 },
		{ lo = 127, hi = 0, width = 1 },
		{ lo = 128, hi = 0, width = 2 },
		{ lo = 16383, hi = 0, width = 2 },
		{ lo = 16384, hi = 0, width = 4 },
		{ lo = 536870911, hi = 0, width = 4 },
		{ lo = 536870912, hi = 0, width = 9 },
		{ lo = 0xFFFFFFFF, hi = 0, width = 9 },
		{ lo = 0, hi = 0x80000000, width = 9 },
		{ lo = 0xFFFFFFFF, hi = 0xFFFFFFFF, width = 9 },
	}
	for _, c in ipairs(cases) do
		local enc = encoder.new()
		enc:writeVarint64(c.lo, c.hi)
		assertEq(enc:length(), c.width, "varint width")
		local dec = decoder.new(enc:toBuffer())
		local lo, hi = dec:readVarint64()
		assertEq(lo, c.lo, "varint lo")
		assertEq(hi, c.hi, "varint hi")
		assertTrue(not dec:hasMore(), "no trailing bytes")
	end
end)

test("varint_rejects_reserved_markers", function()
	local reserved = { 0x08, 0x10, 0x18, 0x20, 0x40, 0x80, 0xF8 }
	for _, marker in ipairs(reserved) do
		local b = buffer.create(10)
		buffer.writeu8(b, 0, marker)
		local dec = decoder.new(b)
		assertThrows(function()
			dec:readVarint64()
		end, "reserved", string.format("reserved 0x%02x", marker))
	end
end)

test("varint_accepts_non_minimal_encoding", function()
	-- Value 0 encoded in 2 bytes: (0 << 2) | 2 = 0x02, 0x00
	local b = buffer.fromstring("\x02\x00")
	local dec = decoder.new(b)
	local lo, hi = dec:readVarint64()
	assertEq(lo, 0, "non-minimal 2B zero lo")
	assertEq(hi, 0, "non-minimal 2B zero hi")
end)

test("u64_i64_decimal_and_zigzag64_exact", function()
	assertEq(wire.u64ToDecimal(0xFFFFFFFF, 0xFFFFFFFF), "18446744073709551615")
	assertEq(wire.u64ToDecimal(0, 0x80000000), "9223372036854775808")
	assertEq(wire.i64ToDecimal(0xFFFFFFFF, 0x7FFFFFFF), "9223372036854775807")
	assertEq(wire.i64ToDecimal(0, 0x80000000), "-9223372036854775808")
	assertEq(wire.i64ToDecimal(0xFFFFFFFF, 0xFFFFFFFF), "-1")

	local parsedMax = wire.u64FromDecimal("18446744073709551615")
	assertEq(parsedMax.lo, 0xFFFFFFFF)
	assertEq(parsedMax.hi, 0xFFFFFFFF)

	local parsedMin = wire.i64FromDecimal("-9223372036854775808")
	assertEq(parsedMin.lo, 0)
	assertEq(parsedMin.hi, 0x80000000)

	-- ZigZag64 round-trip for MinInt64 and MaxInt64
	local zLo, zHi = wire.zigzag64Encode(0, 0x80000000)
	assertEq(zLo, 0xFFFFFFFF)
	assertEq(zHi, 0xFFFFFFFF)
	local dLo, dHi = wire.zigzag64Decode(zLo, zHi)
	assertEq(dLo, 0)
	assertEq(dHi, 0x80000000)

	-- ZigZag32 round-trip
	assertEq(wire.zigzag32Encode(0), 0)
	assertEq(wire.zigzag32Encode(-1), 1)
	assertEq(wire.zigzag32Encode(1), 2)
	assertEq(wire.zigzag32Encode(-2147483648), 0xFFFFFFFF)
	assertEq(wire.zigzag32Decode(0xFFFFFFFF), -2147483648)
end)

-- 2. Strict UTF-8 validation

test("strict_utf8_valid_and_invalid_sequences", function()
	assertTrue(wire.isValidUtf8String("hello world"))
	assertTrue(wire.isValidUtf8String("🚀_astral_1f680"))
	assertTrue(wire.isValidUtf8String("日本語テスト"))

	-- Overlong 2-byte NUL (C0 80)
	assertTrue(not wire.isValidUtf8String("\xC0\x80"), "overlong NUL")
	-- UTF-16 surrogate U+D800 (ED A0 80)
	assertTrue(not wire.isValidUtf8String("\xED\xA0\x80"), "high surrogate")
	-- UTF-16 surrogate U+DFFF (ED BF BF)
	assertTrue(not wire.isValidUtf8String("\xED\xBF\xBF"), "low surrogate")
	-- Above U+10FFFF (F4 90 80 80)
	assertTrue(not wire.isValidUtf8String("\xF4\x90\x80\x80"), "above U+10FFFF")
	-- Truncated 3-byte sequence
	assertTrue(not wire.isValidUtf8String("\xE2\x82"), "truncated 3B")
	-- Bare continuation byte
	assertTrue(not wire.isValidUtf8String("\x80"), "bare continuation")
end)

-- 3. Single-pass container backpatching (>16 KiB shift)

test("encoder_backpatching_widens_past_16kib", function()
	local bigStr = string.rep("A", 20000)
	local enc = encoder.new(64)
	enc:writeTag(1, WireType.SubMsg)
	local slot = enc:reserveLen2()
	enc:writeTag(1, WireType.String)
	enc:writeString(bigStr)
	enc:patchLen2(slot)

	local pkt = enc:toBuffer()
	local res = blind.decodeBlind(pkt)
	assertEq(res.field_1.field_1, bigStr)
end)

-- 4. Decoder structural invariants

test("decoder_rejects_non_canonical_collection_bools", function()
	local enc = encoder.new()
	enc:writeTag(1, WireType.Array)
	local slot = enc:reserveLen2()
	enc:writeByte(WireType.BoolFalse)
	enc:writeVarint(1)
	enc:writeByte(0x02) -- invalid bool byte
	enc:patchLen2(slot)

	assertThrows(function()
		decoder.validatePacket(enc:toBuffer())
	end, "boolean")
end)

test("decoder_rejects_empty_container_trailing_bytes", function()
	local enc = encoder.new()
	enc:writeTag(1, WireType.Array)
	local slot = enc:reserveLen2()
	enc:writeByte(WireType.Uint)
	enc:writeVarint(0)
	enc:writeByte(0x99) -- illegal trailing byte on Count=0
	enc:patchLen2(slot)

	assertThrows(function()
		decoder.validatePacket(enc:toBuffer())
	end, "trailing")
end)

test("decoder_rejects_zero_length_wire_extended", function()
	local enc = encoder.new()
	enc:writeTag(1, WireType.Extended)
	enc:writeVarint(0)

	assertThrows(function()
		decoder.validatePacket(enc:toBuffer())
	end, "WireExtended")
end)

test("decoder_enforces_max_nesting_depth_32", function()
	local function buildNested(depth: number): buffer
		local cur = buffer.create(0)
		for _ = 1, depth do
			local enc = encoder.new(buffer.len(cur) + 8)
			enc:writeTag(1, WireType.SubMsg)
			enc:writeBytes(cur)
			cur = enc:toBuffer()
		end
		return cur
	end

	-- Depth 32 is valid
	decoder.validatePacket(buildNested(32))

	-- Depth 33 must fail
	assertThrows(function()
		decoder.validatePacket(buildNested(33))
	end, "depth")
end)

-- 5. Blind decoding with trailing Field #0 SchemaMeta

test("blind_decode_trailing_field0_resolves_earlier_fields", function()
	local enc = encoder.new()
	enc:writeTag(1, WireType.Uint)
	enc:writeVarint(42)
	enc:writeTag(2, WireType.String)
	enc:writeString("roblox-server")
	enc:writeSchemaMeta({
		typeName = "ServerStatus",
		fields = { [1] = "player_count", [2] = "region" },
		children = {},
	})

	local decoded = blind.decodeBlind(enc:toBuffer())
	assertEq(decoded.player_count, 42)
	assertEq(decoded.region, "roblox-server")

	local json = blind.decodeBlindJson(enc:toBuffer())
	assertEq(json, '{"player_count":42,"region":"roblox-server"}')
end)

-- 6. Opaque lazy header-hop views & in-place splicing

test("opaque_header_hop_and_in_place_splicing", function()
	local LocationSchema = structCodec.defineSchema("Location", {
		{ id = 1, name = "region", kind = "string" },
		{ id = 2, name = "datacenter", kind = "string" },
		{ id = 3, name = "city", kind = "string" },
	})
	local PeerSchema = structCodec.defineSchema("Peer", {
		{ id = 1, name = "asn", kind = "uint32" },
		{ id = 2, name = "router_id", kind = "string" },
		{
			id = 9,
			name = "location",
			kind = "message",
			subSchema = function()
				return LocationSchema
			end,
		},
		{ id = 11, name = "sequence", kind = "uint64" },
	})

	local wireBuf = PeerSchema:encode({
		asn = 64512,
		router_id = "edge-rtr-01",
		location = { region = "eu-central", datacenter = "FR5", city = "Frankfurt" },
		sequence = wire.u64FromNumber(9876543210),
	})

	local view = opaque.new(wireBuf)
	assertEq(view:getUint32(1), 64512)
	assertEq(view:getString(2), "edge-rtr-01")
	local locView = view:getSubMsg(9)
	assertTrue(locView ~= nil, "location submsg exists")
	assertEq((locView :: OmniBuf.OpaqueView):getString(3), "Frankfurt")

	-- Splice sequence + 1 and grow nested location.datacenter
	local seq = view:getUint64(11)
	view:setUint64(11, wire.u64AddNumber(seq, 1))
	local grownDc = string.rep("d", 20000);
	(locView :: OmniBuf.OpaqueView):setString(2, grownDc)
	view:setSubMsg(9, locView :: OmniBuf.OpaqueView)

	local patched = view:marshal(true)
	local decoded = PeerSchema:decode(patched)
	assertEq(decoded.asn, 64512)
	assertEq(decoded.router_id, "edge-rtr-01")
	assertEq(decoded.location.city, "Frankfurt")
	assertEq(decoded.location.datacenter, grownDc)
	assertEq(wire.u64ToDecimal(decoded.sequence.lo, decoded.sequence.hi), "9876543211")
end)

-- 7. Struct schema codec + deterministic map ordering + DataStore/RemoteEvent helpers

test("struct_schema_datastore_and_remote_event_helpers", function()
	local PlayerSchema = structCodec.defineSchema("PlayerSave", {
		{ id = 1, name = "user_id", kind = "uint64" },
		{ id = 2, name = "name", kind = "string" },
		{ id = 3, name = "coins", kind = "sint32" },
		{ id = 4, name = "vip", kind = "bool" },
		{ id = 5, name = "inventory", kind = "map", keyKind = "string", valueKind = "uint32" },
	})

	local save = {
		user_id = wire.u64FromDecimal("18446744073709551610"),
		name = "Builder99",
		coins = -250,
		vip = true,
		inventory = { sword = 1, potion = 12, shield = 2 },
	}

	local dsPayload = structCodec.encodeForDataStore(PlayerSchema, save, { selfDescribing = true })
	local fromDs = structCodec.decodeFromDataStore(PlayerSchema, dsPayload)
	assertEq(wire.u64ToDecimal(fromDs.user_id.lo, fromDs.user_id.hi), "18446744073709551610")
	assertEq(fromDs.name, "Builder99")
	assertEq(fromDs.coins, -250)
	assertEq(fromDs.vip, true)
	assertEq(fromDs.inventory.potion, 12)

	local remoteBuf = structCodec.encodeForRemote(PlayerSchema, save)
	local fromRemote = structCodec.decodeFromRemote(PlayerSchema, remoteBuf)
	assertEq(fromRemote.name, "Builder99")
	assertEq(fromRemote.inventory.sword, 1)

	-- Enforces RemoteEvent maxBytes budget
	assertThrows(function()
		structCodec.encodeForRemote(PlayerSchema, save, 4)
	end, "maxBytes")
end)

-- 8. Roblox datatype adapters (Vector2, Vector3, CFrame, Color3, UDim2)

test("roblox_types_round_trip", function()
	local v2 = roblox.MockVector2.new(12.5, -3.25)
	local d2 = roblox.decodeVector2(roblox.encodeVector2(v2))
	assertEq(d2.X, 12.5)
	assertEq(d2.Y, -3.25)

	local v3 = roblox.MockVector3.new(1.5, -20.25, 300.75)
	local d3 = roblox.decodeVector3(roblox.encodeVector3(v3))
	assertEq(d3.X, 1.5)
	assertEq(d3.Y, -20.25)
	assertEq(d3.Z, 300.75)

	local cf = roblox.MockCFrame.new(10, 20, 30, 0, 1, 0, -1, 0, 0, 0, 0, 1)
	local dcf = roblox.decodeCFrame(roblox.encodeCFrame(cf))
	local x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22 = dcf:GetComponents()
	assertEq(x, 10)
	assertEq(y, 20)
	assertEq(z, 30)
	assertEq(r00, 0)
	assertEq(r01, 1)
	assertEq(r02, 0)
	assertEq(r10, -1)
	assertEq(r11, 0)
	assertEq(r12, 0)
	assertEq(r20, 0)
	assertEq(r21, 0)
	assertEq(r22, 1)

	local col = roblox.MockColor3.new(0.25, 0.5, 0.75)
	local dcol = roblox.decodeColor3(roblox.encodeColor3(col))
	assertEq(dcol.R, 0.25)
	assertEq(dcol.G, 0.5)
	assertEq(dcol.B, 0.75)

	local ud = roblox.MockUDim2.new(0.5, -120, 1.0, 48)
	local dud = roblox.decodeUDim2(roblox.encodeUDim2(ud))
	assertEq(dud.X.Scale, 0.5)
	assertEq(dud.X.Offset, -120)
	assertEq(dud.Y.Scale, 1.0)
	assertEq(dud.Y.Offset, 48)
end)

-- 9. SWAR bulk helpers & canonical fast-path / fallback tests

test("swar_ascii_bool_and_varint_helpers", function()
	local asciiBuf = buffer.fromstring("abcdefghijklmnopqrstuvwxyz0123456789")
	assertTrue(wire.isAsciiSWAR(asciiBuf, 0, buffer.len(asciiBuf)), "valid ASCII")
	local utf8Buf = buffer.fromstring("hello world 🚀 tail")
	assertTrue(not wire.isAsciiSWAR(utf8Buf, 0, buffer.len(utf8Buf)), "non-ASCII detected")

	local boolsOk =
		buffer.fromstring("\x00\x01\x01\x00\x01\x00\x01\x01\x00\x01\x00\x01\x01\x00\x00\x01\x01")
	assertTrue(wire.validBoolBytesSWAR(boolsOk, 0, buffer.len(boolsOk)), "canonical bools")
	local boolsBad = buffer.fromstring("\x00\x01\x01\x00\x01\x02\x01\x01")
	assertTrue(not wire.validBoolBytesSWAR(boolsBad, 0, buffer.len(boolsBad)), "invalid bool byte")

	-- 4-lane 1B prefix-varint uint32 SWAR decode
	local enc = encoder.new(32)
	local vals = { 0, 1, 42, 127, 15, 30, 60, 120, 999 }
	for _, v in ipairs(vals) do
		enc:writeVarint(v)
	end
	local vb = enc:toBuffer()
	local dst = table.create(9, 0)
	local countDecoded, nextPos = wire.decode1BVarintsUint32SWAR(vb, 0, buffer.len(vb), dst, 1, 9)
	assertEq(countDecoded, 8, "first 8 1B varints decoded in 2 SWAR lanes")
	assertEq(nextPos, 8)
	assertEq(dst[1], 0)
	assertEq(dst[3], 42)
	assertEq(dst[4], 127)
	assertEq(dst[8], 120)

	-- 4-lane 1B prefix-varint sint32 SWAR decode
	local encS = encoder.new(16)
	local sVals = { 0, -1, 1, -64 }
	for _, v in ipairs(sVals) do
		encS:writeSint32(v)
	end
	local sb = encS:toBuffer()
	local sDst = table.create(4, 0)
	local sCount, sPos = wire.decode1BVarintsSint32SWAR(sb, 0, buffer.len(sb), sDst, 1, 4)
	assertEq(sCount, 4)
	assertEq(sPos, 4)
	assertEq(sDst[1], 0)
	assertEq(sDst[2], -1)
	assertEq(sDst[3], 1)
	assertEq(sDst[4], -64)
end)

test("opaque_fast_readSubMsgString_and_uintNumber_splice", function()
	local InnerSchema = structCodec.defineSchema("Inner", {
		{ id = 1, name = "a", kind = "string" },
		{ id = 3, name = "city", kind = "string" },
	})
	local OuterSchema = structCodec.defineSchema("Outer", {
		{ id = 1, name = "id", kind = "uint32" },
		{
			id = 9,
			name = "inner",
			kind = "message",
			subSchema = function()
				return InnerSchema
			end,
		},
		{ id = 11, name = "seq", kind = "uint64" },
	})
	local pkt = OuterSchema:encode({
		id = 7,
		inner = { a = "x", city = "Tokyo" },
		seq = 9876543210,
	})
	assertEq(opaque.readSubMsgString(pkt, 9, 3), "Tokyo")

	local view = opaque.new(pkt)
	assertEq(view:getUintNumber(11), 9876543210)
	view:setUintNumber(11, 9876543211)
	local patched = view:marshal(true)
	local dec = OuterSchema:decode(patched)
	assertEq(dec.id, 7)
	assertEq(dec.inner.city, "Tokyo")
	assertEq(wire.u64ToDecimal(dec.seq.lo, dec.seq.hi), "9876543211")
end)

test("struct_canonical_fast_path_and_out_of_order_fallback", function()
	local ItemSchema = structCodec.defineSchema("Item", {
		{ id = 1, name = "id", kind = "uint32" },
		{ id = 2, name = "label", kind = "string" },
		{ id = 3, name = "active", kind = "bool" },
		{ id = 4, name = "nums", kind = "repeated", elementKind = "uint32" },
	})

	-- Canonical order triggers fast path
	local canonBuf = ItemSchema:encode({
		id = 55,
		label = "sword",
		active = true,
		nums = { 1, 2, 3, 4, 5, 1000 },
	})
	local canonDec = ItemSchema:decode(canonBuf)
	assertEq(canonDec.id, 55)
	assertEq(canonDec.label, "sword")
	assertEq(canonDec.active, true)
	assertEq(#canonDec.nums, 6)
	assertEq(canonDec.nums[6], 1000)

	-- Out-of-order + non-ASCII falls back cleanly
	local enc = encoder.new(64)
	enc:writeTag(2, WireType.String)
	enc:writeString("剣_katana")
	enc:writeTag(1, WireType.Uint)
	enc:writeVarint(99)
	local fallbackDec = ItemSchema:decode(enc:toBuffer())
	assertEq(fallbackDec.id, 99)
	assertEq(fallbackDec.label, "剣_katana")
end)

print(string.format("Luau unit tests: %d passed, %d failed", passed, failed))
if failed > 0 then
	error("unit test suite failed")
end
