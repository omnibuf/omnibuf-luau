--!strict
--!native
--!optimize 2
-- Reproducible PeerUpdate benchmark suite comparing:
--   1. OmniBuf (Luau buffer) with canonical fast path, SWAR, and Opaque splicing
--   2. Protobuf (Luau LEB128 Wire)
--   3. JSON (Luau)
--
-- Writes canonical OmniBuf benchmark JSON to stdout so `just bench` captures it
-- into testdata/benchmarks.json.

local OmniBuf = require("../src")

local wire = OmniBuf.wire
local WireType = OmniBuf.WireType
local encoder = OmniBuf.encoder
local decoder = OmniBuf.decoder
local opaque = OmniBuf.opaque
local escapeJsonString = OmniBuf.blind.escapeJsonString

type Location = {
	region: string,
	datacenter: string,
	city: string,
	rack: number,
	latitude: number,
	longitude: number,
}

type Neighbor = {
	peer_asn: number,
	router: string,
	latency_us: number,
	established: boolean,
}

type PeerUpdate = {
	asn: number,
	router_id: string,
	active: boolean,
	uptime_sec: number,
	rssi_dbm: number,
	cpu_load: number,
	tags: { string },
	prefixes: { number },
	location: Location,
	neighbors: { Neighbor },
	sequence: number,
}

-- ============================================================================
-- Canonical PeerUpdate Fixtures (matching omnibuf-go / omnibuf-cs / omnibuf-cpp)
-- ============================================================================

local function createSamplePeerUpdate(): PeerUpdate
	return {
		asn = 64512,
		router_id = "edge-rtr-fra01.core.backbone.net",
		active = true,
		uptime_sec = 1849203,
		rssi_dbm = -62,
		cpu_load = 0.42875,
		tags = { "tier1", "ebgp", "eu-central", "ixp-de-cix" },
		prefixes = {
			167772160,
			172032000,
			3232235520,
			2886729728,
			134744072,
			134743040,
		},
		location = {
			region = "eu-central-1",
			datacenter = "FRA-Equinix-FR5",
			city = "Frankfurt",
			rack = 42,
			latitude = 50.1109,
			longitude = 8.6821,
		},
		neighbors = {
			{
				peer_asn = 3356,
				router = "ae0.fra1.level3.net",
				latency_us = 850,
				established = true,
			},
			{
				peer_asn = 1299,
				router = "ffm-b5-link.telia.net",
				latency_us = 920,
				established = true,
			},
			{
				peer_asn = 174,
				router = "be2040.ccr41.fra03.atlas.cogentco.com",
				latency_us = 1120,
				established = true,
			},
			{
				peer_asn = 2914,
				router = "ae-12.r24.frnkge08.de.bb.gin.ntt.net",
				latency_us = 980,
				established = false,
			},
		},
		sequence = 9876543210,
	}
end

local function createLargeNestedPeerUpdate(): PeerUpdate
	local p = createSamplePeerUpdate()
	p.location.datacenter = string.rep("d", 20480)
	p.neighbors[1].router = string.rep("n", 18432)
	return p
end

local function createManyNeighborsPeerUpdate(): PeerUpdate
	local p = createSamplePeerUpdate()
	local base = p.neighbors
	local expanded: { Neighbor } = {}
	for _ = 1, 8 do
		for _, nb in ipairs(base) do
			table.insert(expanded, {
				peer_asn = nb.peer_asn,
				router = nb.router,
				latency_us = nb.latency_us,
				established = nb.established,
			})
		end
	end
	p.neighbors = expanded
	return p
end

-- ============================================================================
-- 1. OmniBuf (Luau buffer) Canonical Fast-Path Codec
-- ============================================================================

-- Pre-encoded 1B and 2B OmniBuf tag constants:
-- Field 1..7: ((fnum << 4 | wt) << 1) | 1
-- Field 8..11: ((fnum << 4 | wt) << 2) | 2
local TAG_F1_UINT = 0x21 -- (1 << 4 | 0) << 1 | 1
local TAG_F1_STR = 0x35 -- (1 << 4 | 10) << 1 | 1
local TAG_F2_STR = 0x55 -- (2 << 4 | 10) << 1 | 1
local TAG_F3_UINT = 0x61 -- (3 << 4 | 0) << 1 | 1
local TAG_F3_BOOL_T = 0x67 -- (3 << 4 | 3) << 1 | 1
local TAG_F3_STR = 0x75 -- (3 << 4 | 10) << 1 | 1
local TAG_F4_UINT = 0x81 -- (4 << 4 | 0) << 1 | 1
local TAG_F4_BOOL_T = 0x87 -- (4 << 4 | 3) << 1 | 1
local TAG_F5_SINT = 0xA3 -- (5 << 4 | 1) << 1 | 1
local TAG_F5_F32 = 0xB1 -- (5 << 4 | 8) << 1 | 1
local TAG_F6_F32 = 0xD1 -- (6 << 4 | 8) << 1 | 1
local TAG_F6_F64 = 0xD3 -- (6 << 4 | 9) << 1 | 1
local TAG_F7_ARR = 0xFB -- (7 << 4 | 13) << 1 | 1
local TAG_F8_ARR = 0x0236 -- (8 << 4 | 13) << 2 | 2
local TAG_F9_SUB = 0x0272 -- (9 << 4 | 12) << 2 | 2
local TAG_F10_ARR = 0x02B6 -- (10 << 4 | 13) << 2 | 2
local TAG_F11_UINT = 0x02C2 -- (11 << 4 | 0) << 2 | 2

local TWO32 = 4294967296

local function obEnsure(enc: OmniBuf.Encoder, pos: number, needed: number): buffer
	local req = pos + needed
	if req <= enc._cap then
		return enc._buf
	end
	local newCap = enc._cap
	while newCap < req do
		newCap *= 2
	end
	local nb = buffer.create(newCap)
	if pos > 0 then
		buffer.copy(nb, 0, enc._buf, 0, pos)
	end
	enc._buf = nb
	enc._cap = newCap
	return nb
end

local function obWriteVarintFast(buf: buffer, pos: number, v: number): number
	if v < 128 then
		buffer.writeu8(buf, pos, bit32.bor(bit32.lshift(v, 1), 1))
		return pos + 1
	elseif v < 16384 then
		buffer.writeu16(buf, pos, bit32.bor(bit32.lshift(v, 2), 2))
		return pos + 2
	elseif v < 536870912 then
		buffer.writeu32(buf, pos, bit32.bor(bit32.lshift(v, 3), 4))
		return pos + 4
	end
	buffer.writeu8(buf, pos, 0)
	buffer.writeu32(buf, pos + 1, v % TWO32)
	buffer.writeu32(buf, pos + 5, math.floor(v / TWO32) % TWO32)
	return pos + 9
end

local function obWriteStrFast(enc: OmniBuf.Encoder, pos: number, tag: number, s: string): number
	local len = #s
	if len == 0 then
		return pos
	end
	local buf = obEnsure(enc, pos, 5 + len)
	buffer.writeu8(buf, pos, tag)
	pos += 1
	if len < 128 then
		buffer.writeu8(buf, pos, bit32.bor(bit32.lshift(len, 1), 1))
		pos += 1
	elseif len < 16384 then
		buffer.writeu16(buf, pos, bit32.bor(bit32.lshift(len, 2), 2))
		pos += 2
	else
		buffer.writeu32(buf, pos, bit32.bor(bit32.lshift(len, 3), 4))
		pos += 4
	end
	buffer.writestring(buf, pos, s, len)
	return pos + len
end

local function obWriteLocationFast(enc: OmniBuf.Encoder, pos: number, loc: Location): number
	local est = #loc.region + #loc.datacenter + #loc.city + 32
	local buf = obEnsure(enc, pos, est + 8)
	buffer.writeu16(buf, pos, TAG_F9_SUB)
	pos += 2
	local useLen4 = est >= 16384
	local slot = pos
	pos += if useLen4 then 4 else 2

	pos = obWriteStrFast(enc, pos, TAG_F1_STR, loc.region)
	pos = obWriteStrFast(enc, pos, TAG_F2_STR, loc.datacenter)
	pos = obWriteStrFast(enc, pos, TAG_F3_STR, loc.city)
	buf = obEnsure(enc, pos, 24)
	if loc.rack ~= 0 then
		buffer.writeu8(buf, pos, TAG_F4_UINT)
		pos = obWriteVarintFast(buf, pos + 1, loc.rack)
	end
	if loc.latitude ~= 0 then
		buffer.writeu8(buf, pos, TAG_F5_F32)
		buffer.writef32(buf, pos + 1, loc.latitude)
		pos += 5
	end
	if loc.longitude ~= 0 then
		buffer.writeu8(buf, pos, TAG_F6_F32)
		buffer.writef32(buf, pos + 1, loc.longitude)
		pos += 5
	end

	buf = enc._buf
	if useLen4 then
		local bodyLen = pos - (slot + 4)
		buffer.writeu32(buf, slot, bit32.bor(bit32.lshift(bodyLen, 3), 4))
	else
		local bodyLen = pos - (slot + 2)
		if bodyLen < 16384 then
			buffer.writeu16(buf, slot, bit32.bor(bit32.lshift(bodyLen, 2), 2))
		else
			buf = obEnsure(enc, pos, 2)
			buffer.copy(buf, slot + 4, buf, slot + 2, bodyLen)
			buffer.writeu32(buf, slot, bit32.bor(bit32.lshift(bodyLen, 3), 4))
			pos += 2
		end
	end
	return pos
end

local function encodePeerUpdateOmniBuf(enc: OmniBuf.Encoder, msg: PeerUpdate)
	local pos = 0
	local buf = obEnsure(enc, 0, 128)
	if msg.asn ~= 0 then
		buffer.writeu8(buf, pos, TAG_F1_UINT)
		pos = obWriteVarintFast(buf, pos + 1, msg.asn)
	end
	pos = obWriteStrFast(enc, pos, TAG_F2_STR, msg.router_id)
	buf = obEnsure(enc, pos, 48)
	if msg.active then
		buffer.writeu8(buf, pos, TAG_F3_BOOL_T)
		pos += 1
	end
	if msg.uptime_sec ~= 0 then
		buffer.writeu8(buf, pos, TAG_F4_UINT)
		pos = obWriteVarintFast(buf, pos + 1, msg.uptime_sec)
	end
	if msg.rssi_dbm ~= 0 then
		buffer.writeu8(buf, pos, TAG_F5_SINT)
		local n32 = bit32.band(msg.rssi_dbm, 0xFFFFFFFF)
		local zz =
			bit32.bxor(bit32.lshift(n32, 1), if bit32.btest(n32, 0x80000000) then 0xFFFFFFFF else 0)
		pos = obWriteVarintFast(buf, pos + 1, zz)
	end
	if msg.cpu_load ~= 0 then
		buffer.writeu8(buf, pos, TAG_F6_F64)
		buffer.writef64(buf, pos + 1, msg.cpu_load)
		pos += 9
	end

	local tags = msg.tags
	local nTags = #tags
	if nTags > 0 then
		buf = obEnsure(enc, pos, 16)
		buffer.writeu8(buf, pos, TAG_F7_ARR)
		local slot = pos + 1
		pos = slot + 2
		buffer.writeu8(buf, pos, WireType.String)
		pos = obWriteVarintFast(buf, pos + 1, nTags)
		for i = 1, nTags do
			local s = tags[i]
			local sl = #s
			buf = obEnsure(enc, pos, 5 + sl)
			if sl < 128 then
				buffer.writeu8(buf, pos, bit32.bor(bit32.lshift(sl, 1), 1))
				pos += 1
			else
				pos = obWriteVarintFast(buf, pos, sl)
			end
			if sl > 0 then
				buffer.writestring(buf, pos, s, sl)
				pos += sl
			end
		end
		local bodyLen = pos - (slot + 2)
		if bodyLen < 16384 then
			buffer.writeu16(buf, slot, bit32.bor(bit32.lshift(bodyLen, 2), 2))
		else
			buf = obEnsure(enc, pos, 2)
			buffer.copy(buf, slot + 4, buf, slot + 2, bodyLen)
			buffer.writeu32(buf, slot, bit32.bor(bit32.lshift(bodyLen, 3), 4))
			pos += 2
		end
	end

	local prefixes = msg.prefixes
	local nPrefs = #prefixes
	if nPrefs > 0 then
		buf = obEnsure(enc, pos, 16 + nPrefs * 9)
		buffer.writeu16(buf, pos, TAG_F8_ARR)
		local slot = pos + 2
		pos = slot + 2
		buffer.writeu8(buf, pos, WireType.Uint)
		pos = obWriteVarintFast(buf, pos + 1, nPrefs)
		for i = 1, nPrefs do
			pos = obWriteVarintFast(buf, pos, prefixes[i])
		end
		local bodyLen = pos - (slot + 2)
		if bodyLen < 16384 then
			buffer.writeu16(buf, slot, bit32.bor(bit32.lshift(bodyLen, 2), 2))
		else
			buf = obEnsure(enc, pos, 2)
			buffer.copy(buf, slot + 4, buf, slot + 2, bodyLen)
			buffer.writeu32(buf, slot, bit32.bor(bit32.lshift(bodyLen, 3), 4))
			pos += 2
		end
	end

	if msg.location ~= nil then
		pos = obWriteLocationFast(enc, pos, msg.location)
	end

	local neighbors = msg.neighbors
	local nNbs = #neighbors
	if nNbs > 0 then
		-- Estimate neighbor array size so >16 KiB payloads reserve 4-byte length upfront (zero shift)
		local estArr = nNbs * 24
		for i = 1, nNbs do
			estArr += #neighbors[i].router
		end
		local useArrLen4 = estArr >= 16384
		buf = obEnsure(enc, pos, estArr + 32)
		buffer.writeu16(buf, pos, TAG_F10_ARR)
		local arrSlot = pos + 2
		pos = arrSlot + (if useArrLen4 then 4 else 2)
		buffer.writeu8(buf, pos, WireType.SubMsg)
		pos = obWriteVarintFast(buf, pos + 1, nNbs)
		for i = 1, nNbs do
			local nb = neighbors[i]
			local rLen = #nb.router
			local useNbLen4 = rLen + 24 >= 16384
			buf = obEnsure(enc, pos, rLen + 36)
			local nbSlot = pos
			pos += if useNbLen4 then 4 else 2
			if nb.peer_asn ~= 0 then
				buffer.writeu8(buf, pos, TAG_F1_UINT)
				pos = obWriteVarintFast(buf, pos + 1, nb.peer_asn)
			end
			if rLen > 0 then
				buffer.writeu8(buf, pos, TAG_F2_STR)
				pos += 1
				if rLen < 128 then
					buffer.writeu8(buf, pos, bit32.bor(bit32.lshift(rLen, 1), 1))
					pos += 1
				elseif rLen < 16384 then
					buffer.writeu16(buf, pos, bit32.bor(bit32.lshift(rLen, 2), 2))
					pos += 2
				else
					buffer.writeu32(buf, pos, bit32.bor(bit32.lshift(rLen, 3), 4))
					pos += 4
				end
				buffer.writestring(buf, pos, nb.router, rLen)
				pos += rLen
			end
			if nb.latency_us ~= 0 then
				buffer.writeu8(buf, pos, TAG_F3_UINT)
				pos = obWriteVarintFast(buf, pos + 1, nb.latency_us)
			end
			if nb.established then
				buffer.writeu8(buf, pos, TAG_F4_BOOL_T)
				pos += 1
			end
			if useNbLen4 then
				local nbLen = pos - (nbSlot + 4)
				buffer.writeu32(buf, nbSlot, bit32.bor(bit32.lshift(nbLen, 3), 4))
			else
				local nbLen = pos - (nbSlot + 2)
				if nbLen < 16384 then
					buffer.writeu16(buf, nbSlot, bit32.bor(bit32.lshift(nbLen, 2), 2))
				else
					buf = obEnsure(enc, pos, 2)
					buffer.copy(buf, nbSlot + 4, buf, nbSlot + 2, nbLen)
					buffer.writeu32(buf, nbSlot, bit32.bor(bit32.lshift(nbLen, 3), 4))
					pos += 2
				end
			end
		end
		buf = enc._buf
		if useArrLen4 then
			local arrLen = pos - (arrSlot + 4)
			buffer.writeu32(buf, arrSlot, bit32.bor(bit32.lshift(arrLen, 3), 4))
		else
			local arrLen = pos - (arrSlot + 2)
			if arrLen < 16384 then
				buffer.writeu16(buf, arrSlot, bit32.bor(bit32.lshift(arrLen, 2), 2))
			else
				buf = obEnsure(enc, pos, 2)
				buffer.copy(buf, arrSlot + 4, buf, arrSlot + 2, arrLen)
				buffer.writeu32(buf, arrSlot, bit32.bor(bit32.lshift(arrLen, 3), 4))
				pos += 2
			end
		end
	end

	if msg.sequence ~= 0 then
		buf = obEnsure(enc, pos, 12)
		buffer.writeu16(buf, pos, TAG_F11_UINT)
		pos = obWriteVarintFast(buf, pos + 2, msg.sequence)
	end
	enc._pos = pos
end

-- Inline TZCNT prefix-varint reader for canonical fast decode (zero table allocations)
local function obReadVarintNum(buf: buffer, pos: number, endPos: number): (number?, number)
	if pos >= endPos then
		return nil, pos
	end
	local b0 = buffer.readu8(buf, pos)
	if bit32.btest(b0, 1) then
		return bit32.rshift(b0, 1), pos + 1
	elseif bit32.btest(b0, 2) then
		if pos + 2 > endPos then
			return nil, pos
		end
		return bit32.rshift(buffer.readu16(buf, pos), 2), pos + 2
	elseif bit32.btest(b0, 4) then
		if pos + 4 > endPos then
			return nil, pos
		end
		return bit32.rshift(buffer.readu32(buf, pos), 3), pos + 4
	elseif b0 == 0 then
		if pos + 9 > endPos then
			return nil, pos
		end
		local lo = buffer.readu32(buf, pos + 1)
		local hi = buffer.readu32(buf, pos + 5)
		return hi * TWO32 + lo, pos + 9
	end
	return nil, pos
end

local function isAsciiInline(buf: buffer, offset: number, length: number): boolean
	local i = offset
	local endPos = offset + length
	while i + 16 <= endPos do
		local w0 = buffer.readu32(buf, i)
		local w1 = buffer.readu32(buf, i + 4)
		local w2 = buffer.readu32(buf, i + 8)
		local w3 = buffer.readu32(buf, i + 12)
		if bit32.btest(bit32.bor(w0, w1, w2, w3), 0x80808080) then
			return false
		end
		i += 16
	end
	while i + 4 <= endPos do
		if bit32.btest(buffer.readu32(buf, i), 0x80808080) then
			return false
		end
		i += 4
	end
	while i < endPos do
		if buffer.readu8(buf, i) >= 0x80 then
			return false
		end
		i += 1
	end
	return true
end

-- General fallback decoder (handles out-of-order, unknown fields, non-ASCII UTF-8)
local function decodePeerUpdateOmniBufFallback(buf: buffer): PeerUpdate
	local totalLen = buffer.len(buf)
	local r = decoder.new(buf, 0, totalLen)
	local msg: PeerUpdate = {
		asn = 0,
		router_id = "",
		active = false,
		uptime_sec = 0,
		rssi_dbm = 0,
		cpu_load = 0,
		tags = {},
		prefixes = {},
		location = {
			region = "",
			datacenter = "",
			city = "",
			rack = 0,
			latitude = 0,
			longitude = 0,
		},
		neighbors = {},
		sequence = 0,
	}
	while r.pos < totalLen do
		local fnum, wt = r:readTag()
		if fnum == 1 and wt == WireType.Uint then
			msg.asn = r:readUint32()
		elseif fnum == 2 and wt == WireType.String then
			msg.router_id = r:readString()
		elseif fnum == 3 and (wt == WireType.BoolTrue or wt == WireType.BoolFalse) then
			msg.active = wt == WireType.BoolTrue
		elseif fnum == 4 and wt == WireType.Uint then
			msg.uptime_sec = r:readVarintNumber()
		elseif fnum == 5 and wt == WireType.Sint then
			msg.rssi_dbm = r:readSint32()
		elseif fnum == 6 and wt == WireType.Float64 then
			msg.cpu_load = r:readFloat64()
		elseif fnum == 7 and wt == WireType.Array then
			local len = r:readCheckedLength()
			local bodyEnd = r.pos + len
			r.endPos = bodyEnd
			local _, count = r:readArrayHeader()
			local tags = table.create(count, "")
			for i = 1, count do
				tags[i] = r:readString()
			end
			msg.tags = tags
			r.pos = bodyEnd
			r.endPos = totalLen
		elseif fnum == 8 and wt == WireType.Array then
			local len = r:readCheckedLength()
			local bodyEnd = r.pos + len
			r.endPos = bodyEnd
			local _, count = r:readArrayHeader()
			local prefs = table.create(count, 0)
			for i = 1, count do
				prefs[i] = r:readUint32()
			end
			msg.prefixes = prefs
			r.pos = bodyEnd
			r.endPos = totalLen
		elseif fnum == 9 and wt == WireType.SubMsg then
			local len = r:readCheckedLength()
			local subEnd = r.pos + len
			local lr = decoder.new(buf, r.pos, subEnd)
			local loc = msg.location
			while lr.pos < subEnd do
				local lf, lw = lr:readTag()
				if lf == 1 and lw == WireType.String then
					loc.region = lr:readString()
				elseif lf == 2 and lw == WireType.String then
					loc.datacenter = lr:readString()
				elseif lf == 3 and lw == WireType.String then
					loc.city = lr:readString()
				elseif lf == 4 and lw == WireType.Uint then
					loc.rack = lr:readUint32()
				elseif lf == 5 and lw == WireType.Float32 then
					loc.latitude = lr:readFloat32()
				elseif lf == 6 and lw == WireType.Float32 then
					loc.longitude = lr:readFloat32()
				else
					decoder.fastSkipValue(lr, lw)
				end
			end
			r.pos = subEnd
		elseif fnum == 10 and wt == WireType.Array then
			local len = r:readCheckedLength()
			local bodyEnd = r.pos + len
			r.endPos = bodyEnd
			local _, count = r:readArrayHeader()
			local nbs: { Neighbor } = {}
			for i = 1, count do
				local nLen = r:readCheckedLength()
				local nEnd = r.pos + nLen
				local nr = decoder.new(buf, r.pos, nEnd)
				local nb: Neighbor =
					{ peer_asn = 0, router = "", latency_us = 0, established = false }
				while nr.pos < nEnd do
					local nf, nw = nr:readTag()
					if nf == 1 and nw == WireType.Uint then
						nb.peer_asn = nr:readUint32()
					elseif nf == 2 and nw == WireType.String then
						nb.router = nr:readString()
					elseif nf == 3 and nw == WireType.Uint then
						nb.latency_us = nr:readUint32()
					elseif nf == 4 and (nw == WireType.BoolTrue or nw == WireType.BoolFalse) then
						nb.established = nw == WireType.BoolTrue
					else
						decoder.fastSkipValue(nr, nw)
					end
				end
				nbs[i] = nb
				r.pos = nEnd
			end
			msg.neighbors = nbs
			r.pos = bodyEnd
			r.endPos = totalLen
		elseif fnum == 11 and wt == WireType.Uint then
			msg.sequence = r:readVarintNumber()
		else
			decoder.fastSkipValue(r, wt)
		end
	end
	return msg
end

-- Go-style ascending-order canonical fast-path decoder for PeerUpdate
local function decodePeerUpdateOmniBuf(buf: buffer): PeerUpdate
	local totalLen = buffer.len(buf)
	local pos = 0

	local asn = 0
	local routerId = ""
	local active = false
	local uptimeSec = 0
	local rssiDbm = 0
	local cpuLoad = 0
	local tags: { string } = {}
	local prefixes: { number } = {}
	local locRegion = ""
	local locDc = ""
	local locCity = ""
	local locRack = 0
	local locLat = 0
	local locLon = 0
	local neighbors: { Neighbor } = {}
	local sequence = 0

	-- Field 1: asn (uint32)
	if pos < totalLen and buffer.readu8(buf, pos) == TAG_F1_UINT then
		local v, np = obReadVarintNum(buf, pos + 1, totalLen)
		if v == nil then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		asn = v
		pos = np
	end

	-- Field 2: router_id (string)
	if pos < totalLen and buffer.readu8(buf, pos) == TAG_F2_STR then
		local sl, np = obReadVarintNum(buf, pos + 1, totalLen)
		if sl == nil or sl > totalLen - np or not isAsciiInline(buf, np, sl) then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		routerId = buffer.readstring(buf, np, sl)
		pos = np + sl
	end

	-- Field 3: active (bool)
	if pos < totalLen then
		local b = buffer.readu8(buf, pos)
		if bit32.band(b, 0xFD) == 0x65 then
			active = bit32.btest(b, 2)
			pos += 1
		end
	end

	-- Field 4: uptime_sec (uint64)
	if pos < totalLen and buffer.readu8(buf, pos) == TAG_F4_UINT then
		local v, np = obReadVarintNum(buf, pos + 1, totalLen)
		if v == nil then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		uptimeSec = v
		pos = np
	end

	-- Field 5: rssi_dbm (sint32)
	if pos < totalLen and buffer.readu8(buf, pos) == TAG_F5_SINT then
		local u, np = obReadVarintNum(buf, pos + 1, totalLen)
		if u == nil then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		rssiDbm = if bit32.btest(u, 1) then -bit32.rshift(u, 1) - 1 else bit32.rshift(u, 1)
		pos = np
	end

	-- Field 6: cpu_load (float64)
	if pos + 9 <= totalLen and buffer.readu8(buf, pos) == TAG_F6_F64 then
		cpuLoad = buffer.readf64(buf, pos + 1)
		pos += 9
	end

	-- Field 7: tags (WireArray<WireString>)
	if pos < totalLen and buffer.readu8(buf, pos) == TAG_F7_ARR then
		local al, np = obReadVarintNum(buf, pos + 1, totalLen)
		if al == nil or al > totalLen - np then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		local bodyEnd = np + al
		if np >= bodyEnd or buffer.readu8(buf, np) ~= WireType.String then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		local cnt, bp = obReadVarintNum(buf, np + 1, bodyEnd)
		if cnt == nil or cnt > bodyEnd - bp then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		-- Bulk SWAR ASCII check across entire string array body
		if not isAsciiInline(buf, bp, bodyEnd - bp) then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		tags = table.create(cnt, "")
		local cur = bp
		for i = 1, cnt do
			local b0 = buffer.readu8(buf, cur)
			local sl: number
			if bit32.btest(b0, 1) then
				sl = bit32.rshift(b0, 1)
				cur += 1
			else
				local v, ncur = obReadVarintNum(buf, cur, bodyEnd)
				if v == nil then
					return decodePeerUpdateOmniBufFallback(buf)
				end
				sl = v
				cur = ncur
			end
			if sl > bodyEnd - cur then
				return decodePeerUpdateOmniBufFallback(buf)
			end
			tags[i] = buffer.readstring(buf, cur, sl)
			cur += sl
		end
		if cur ~= bodyEnd then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		pos = bodyEnd
	end

	-- Field 8: prefixes (WireArray<WireUint>)
	if pos + 2 <= totalLen and buffer.readu16(buf, pos) == TAG_F8_ARR then
		local al, np = obReadVarintNum(buf, pos + 2, totalLen)
		if al == nil or al > totalLen - np then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		local bodyEnd = np + al
		if np >= bodyEnd or buffer.readu8(buf, np) ~= WireType.Uint then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		local cnt, bp = obReadVarintNum(buf, np + 1, bodyEnd)
		if cnt == nil or cnt > bodyEnd - bp then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		prefixes = table.create(cnt, 0)
		local decoded, cur = wire.decode1BVarintsUint32SWAR(buf, bp, bodyEnd, prefixes, 1, cnt)
		for i = decoded + 1, cnt do
			local v, ncur = obReadVarintNum(buf, cur, bodyEnd)
			if v == nil then
				return decodePeerUpdateOmniBufFallback(buf)
			end
			prefixes[i] = v
			cur = ncur
		end
		if cur ~= bodyEnd then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		pos = bodyEnd
	end

	-- Field 9: location (WireSubMsg)
	if pos + 2 <= totalLen and buffer.readu16(buf, pos) == TAG_F9_SUB then
		local ml, np = obReadVarintNum(buf, pos + 2, totalLen)
		if ml == nil or ml > totalLen - np then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		local subEnd = np + ml
		local lp = np
		if lp < subEnd and buffer.readu8(buf, lp) == TAG_F1_STR then
			local sl, nlp = obReadVarintNum(buf, lp + 1, subEnd)
			if sl == nil or sl > subEnd - nlp or not isAsciiInline(buf, nlp, sl) then
				return decodePeerUpdateOmniBufFallback(buf)
			end
			locRegion = buffer.readstring(buf, nlp, sl)
			lp = nlp + sl
		end
		if lp < subEnd and buffer.readu8(buf, lp) == TAG_F2_STR then
			local sl, nlp = obReadVarintNum(buf, lp + 1, subEnd)
			if sl == nil or sl > subEnd - nlp or not isAsciiInline(buf, nlp, sl) then
				return decodePeerUpdateOmniBufFallback(buf)
			end
			locDc = buffer.readstring(buf, nlp, sl)
			lp = nlp + sl
		end
		if lp < subEnd and buffer.readu8(buf, lp) == TAG_F3_STR then
			local sl, nlp = obReadVarintNum(buf, lp + 1, subEnd)
			if sl == nil or sl > subEnd - nlp or not isAsciiInline(buf, nlp, sl) then
				return decodePeerUpdateOmniBufFallback(buf)
			end
			locCity = buffer.readstring(buf, nlp, sl)
			lp = nlp + sl
		end
		if lp < subEnd and buffer.readu8(buf, lp) == TAG_F4_UINT then
			local v, nlp = obReadVarintNum(buf, lp + 1, subEnd)
			if v == nil then
				return decodePeerUpdateOmniBufFallback(buf)
			end
			locRack = v
			lp = nlp
		end
		if lp + 5 <= subEnd and buffer.readu8(buf, lp) == TAG_F5_F32 then
			locLat = buffer.readf32(buf, lp + 1)
			lp += 5
		end
		if lp + 5 <= subEnd and buffer.readu8(buf, lp) == TAG_F6_F32 then
			locLon = buffer.readf32(buf, lp + 1)
			lp += 5
		end
		if lp ~= subEnd then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		pos = subEnd
	end

	-- Field 10: neighbors (WireArray<WireSubMsg>)
	if pos + 2 <= totalLen and buffer.readu16(buf, pos) == TAG_F10_ARR then
		local al, np = obReadVarintNum(buf, pos + 2, totalLen)
		if al == nil or al > totalLen - np then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		local bodyEnd = np + al
		if np >= bodyEnd or buffer.readu8(buf, np) ~= WireType.SubMsg then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		local cnt, bp = obReadVarintNum(buf, np + 1, bodyEnd)
		if cnt == nil or cnt > bodyEnd - bp then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		local cur = bp
		for i = 1, cnt do
			local ml, ncur = obReadVarintNum(buf, cur, bodyEnd)
			if ml == nil or ml > bodyEnd - ncur then
				return decodePeerUpdateOmniBufFallback(buf)
			end
			local nEnd = ncur + ml
			local nPos = ncur
			local pAsn = 0
			local router = ""
			local lat = 0
			local est = false
			if nPos < nEnd and buffer.readu8(buf, nPos) == TAG_F1_UINT then
				local v, nn = obReadVarintNum(buf, nPos + 1, nEnd)
				if v == nil then
					return decodePeerUpdateOmniBufFallback(buf)
				end
				pAsn = v
				nPos = nn
			end
			if nPos < nEnd and buffer.readu8(buf, nPos) == TAG_F2_STR then
				local sl, nn = obReadVarintNum(buf, nPos + 1, nEnd)
				if sl == nil or sl > nEnd - nn or not isAsciiInline(buf, nn, sl) then
					return decodePeerUpdateOmniBufFallback(buf)
				end
				router = buffer.readstring(buf, nn, sl)
				nPos = nn + sl
			end
			if nPos < nEnd and buffer.readu8(buf, nPos) == TAG_F3_UINT then
				local v, nn = obReadVarintNum(buf, nPos + 1, nEnd)
				if v == nil then
					return decodePeerUpdateOmniBufFallback(buf)
				end
				lat = v
				nPos = nn
			end
			if nPos < nEnd then
				local b = buffer.readu8(buf, nPos)
				if bit32.band(b, 0xFD) == 0x85 then
					est = bit32.btest(b, 2)
					nPos += 1
				end
			end
			if nPos ~= nEnd then
				return decodePeerUpdateOmniBufFallback(buf)
			end
			neighbors[i] = {
				peer_asn = pAsn,
				router = router,
				latency_us = lat,
				established = est,
			}
			cur = nEnd
		end
		if cur ~= bodyEnd then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		pos = bodyEnd
	end

	-- Field 11: sequence (uint64)
	if pos + 2 <= totalLen and buffer.readu16(buf, pos) == TAG_F11_UINT then
		local v, np = obReadVarintNum(buf, pos + 2, totalLen)
		if v == nil then
			return decodePeerUpdateOmniBufFallback(buf)
		end
		sequence = v
		pos = np
	end

	if pos ~= totalLen then
		return decodePeerUpdateOmniBufFallback(buf)
	end

	return {
		asn = asn,
		router_id = routerId,
		active = active,
		uptime_sec = uptimeSec,
		rssi_dbm = rssiDbm,
		cpu_load = cpuLoad,
		tags = tags,
		prefixes = prefixes,
		location = {
			region = locRegion,
			datacenter = locDc,
			city = locCity,
			rack = locRack,
			latitude = locLat,
			longitude = locLon,
		},
		neighbors = neighbors,
		sequence = sequence,
	}
end

-- ============================================================================
-- 2. Protobuf (Luau LEB128 Wire) PeerUpdate Codec
-- ============================================================================

type PbWriter = {
	buf: buffer,
	cap: number,
	pos: number,
}

local function pbNewWriter(cap: number): PbWriter
	return { buf = buffer.create(cap), cap = cap, pos = 0 }
end

local function pbEnsure(w: PbWriter, needed: number)
	local req = w.pos + needed
	if req <= w.cap then
		return
	end
	local newCap = w.cap
	while newCap < req do
		newCap *= 2
	end
	local nb = buffer.create(newCap)
	if w.pos > 0 then
		buffer.copy(nb, 0, w.buf, 0, w.pos)
	end
	w.buf = nb
	w.cap = newCap
end

local function pbVarintSize(v: number): number
	if v < 128 then
		return 1
	elseif v < 16384 then
		return 2
	elseif v < 2097152 then
		return 3
	elseif v < 268435456 then
		return 4
	elseif v < 34359738368 then
		return 5
	elseif v < 4398046511104 then
		return 6
	else
		return 7
	end
end

local function pbWriteVarint(w: PbWriter, v: number)
	pbEnsure(w, 10)
	local cur = v
	while cur >= 128 do
		local low = cur % 128
		buffer.writeu8(w.buf, w.pos, low + 128)
		w.pos += 1
		cur = math.floor(cur / 128)
	end
	buffer.writeu8(w.buf, w.pos, cur)
	w.pos += 1
end

local function pbWriteString(w: PbWriter, tag: number, s: string)
	local len = #s
	if len == 0 then
		return
	end
	pbWriteVarint(w, tag)
	pbWriteVarint(w, len)
	pbEnsure(w, len)
	buffer.writestring(w.buf, w.pos, s, len)
	w.pos += len
end

local function pbLocationSize(loc: Location): number
	local sz = 0
	if #loc.region > 0 then
		sz += 1 + pbVarintSize(#loc.region) + #loc.region
	end
	if #loc.datacenter > 0 then
		sz += 1 + pbVarintSize(#loc.datacenter) + #loc.datacenter
	end
	if #loc.city > 0 then
		sz += 1 + pbVarintSize(#loc.city) + #loc.city
	end
	if loc.rack ~= 0 then
		sz += 1 + pbVarintSize(loc.rack)
	end
	if loc.latitude ~= 0 then
		sz += 5
	end
	if loc.longitude ~= 0 then
		sz += 5
	end
	return sz
end

local function pbWriteLocation(w: PbWriter, loc: Location)
	pbWriteString(w, 0x0A, loc.region)
	pbWriteString(w, 0x12, loc.datacenter)
	pbWriteString(w, 0x1A, loc.city)
	if loc.rack ~= 0 then
		pbWriteVarint(w, 0x20)
		pbWriteVarint(w, loc.rack)
	end
	if loc.latitude ~= 0 then
		pbWriteVarint(w, 0x2D)
		pbEnsure(w, 4)
		buffer.writef32(w.buf, w.pos, loc.latitude)
		w.pos += 4
	end
	if loc.longitude ~= 0 then
		pbWriteVarint(w, 0x35)
		pbEnsure(w, 4)
		buffer.writef32(w.buf, w.pos, loc.longitude)
		w.pos += 4
	end
end

local function pbNeighborSize(nb: Neighbor): number
	local sz = 0
	if nb.peer_asn ~= 0 then
		sz += 1 + pbVarintSize(nb.peer_asn)
	end
	if #nb.router > 0 then
		sz += 1 + pbVarintSize(#nb.router) + #nb.router
	end
	if nb.latency_us ~= 0 then
		sz += 1 + pbVarintSize(nb.latency_us)
	end
	if nb.established then
		sz += 2
	end
	return sz
end

local function pbWriteNeighbor(w: PbWriter, nb: Neighbor)
	if nb.peer_asn ~= 0 then
		pbWriteVarint(w, 0x08)
		pbWriteVarint(w, nb.peer_asn)
	end
	pbWriteString(w, 0x12, nb.router)
	if nb.latency_us ~= 0 then
		pbWriteVarint(w, 0x18)
		pbWriteVarint(w, nb.latency_us)
	end
	if nb.established then
		pbWriteVarint(w, 0x20)
		pbWriteVarint(w, 1)
	end
end

local function encodePeerUpdateProtobuf(w: PbWriter, msg: PeerUpdate)
	w.pos = 0
	if msg.asn ~= 0 then
		pbWriteVarint(w, 0x08)
		pbWriteVarint(w, msg.asn)
	end
	pbWriteString(w, 0x12, msg.router_id)
	if msg.active then
		pbWriteVarint(w, 0x18)
		pbWriteVarint(w, 1)
	end
	if msg.uptime_sec ~= 0 then
		pbWriteVarint(w, 0x20)
		pbWriteVarint(w, msg.uptime_sec)
	end
	if msg.rssi_dbm ~= 0 then
		pbWriteVarint(w, 0x28)
		pbWriteVarint(w, wire.zigzag32Encode(msg.rssi_dbm))
	end
	if msg.cpu_load ~= 0 then
		pbWriteVarint(w, 0x31)
		pbEnsure(w, 8)
		buffer.writef64(w.buf, w.pos, msg.cpu_load)
		w.pos += 8
	end
	for i = 1, #msg.tags do
		pbWriteString(w, 0x3A, msg.tags[i])
	end
	if #msg.prefixes > 0 then
		local packSz = 0
		for i = 1, #msg.prefixes do
			packSz += pbVarintSize(msg.prefixes[i])
		end
		pbWriteVarint(w, 0x42)
		pbWriteVarint(w, packSz)
		for i = 1, #msg.prefixes do
			pbWriteVarint(w, msg.prefixes[i])
		end
	end
	if msg.location ~= nil then
		local locSz = pbLocationSize(msg.location)
		pbWriteVarint(w, 0x4A)
		pbWriteVarint(w, locSz)
		pbWriteLocation(w, msg.location)
	end
	for i = 1, #msg.neighbors do
		local nb = msg.neighbors[i]
		local nbSz = pbNeighborSize(nb)
		pbWriteVarint(w, 0x52)
		pbWriteVarint(w, nbSz)
		pbWriteNeighbor(w, nb)
	end
	if msg.sequence ~= 0 then
		pbWriteVarint(w, 0x58)
		pbWriteVarint(w, msg.sequence)
	end
end

local function pbReadVarint(buf: buffer, pos: number): (number, number)
	local b0 = buffer.readu8(buf, pos)
	if b0 < 128 then
		return b0, pos + 1
	end
	local res = b0 - 128
	local mult = 128
	local p = pos + 1
	while true do
		local b = buffer.readu8(buf, p)
		p += 1
		if b < 128 then
			return res + b * mult, p
		end
		res += (b - 128) * mult
		mult *= 128
	end
end

local function pbSkipField(buf: buffer, pos: number, wireType: number): number
	if wireType == 0 then
		local _, nextPos = pbReadVarint(buf, pos)
		return nextPos
	elseif wireType == 1 then
		return pos + 8
	elseif wireType == 2 then
		local len, nextPos = pbReadVarint(buf, pos)
		return nextPos + len
	elseif wireType == 5 then
		return pos + 4
	end
	error("unsupported protobuf wire type")
end

local function decodeLocationProtobuf(buf: buffer, startPos: number, endPos: number): Location
	local loc: Location = {
		region = "",
		datacenter = "",
		city = "",
		rack = 0,
		latitude = 0,
		longitude = 0,
	}
	local pos = startPos
	while pos < endPos do
		local tag, nextPos = pbReadVarint(buf, pos)
		pos = nextPos
		local fnum = math.floor(tag / 8)
		local wt = tag % 8
		if fnum == 1 and wt == 2 then
			local len, p = pbReadVarint(buf, pos)
			loc.region = buffer.readstring(buf, p, len)
			pos = p + len
		elseif fnum == 2 and wt == 2 then
			local len, p = pbReadVarint(buf, pos)
			loc.datacenter = buffer.readstring(buf, p, len)
			pos = p + len
		elseif fnum == 3 and wt == 2 then
			local len, p = pbReadVarint(buf, pos)
			loc.city = buffer.readstring(buf, p, len)
			pos = p + len
		elseif fnum == 4 and wt == 0 then
			local v, p = pbReadVarint(buf, pos)
			loc.rack = v
			pos = p
		elseif fnum == 5 and wt == 5 then
			loc.latitude = buffer.readf32(buf, pos)
			pos += 4
		elseif fnum == 6 and wt == 5 then
			loc.longitude = buffer.readf32(buf, pos)
			pos += 4
		else
			pos = pbSkipField(buf, pos, wt)
		end
	end
	return loc
end

local function decodeNeighborProtobuf(buf: buffer, startPos: number, endPos: number): Neighbor
	local nb: Neighbor = {
		peer_asn = 0,
		router = "",
		latency_us = 0,
		established = false,
	}
	local pos = startPos
	while pos < endPos do
		local tag, nextPos = pbReadVarint(buf, pos)
		pos = nextPos
		local fnum = math.floor(tag / 8)
		local wt = tag % 8
		if fnum == 1 and wt == 0 then
			local v, p = pbReadVarint(buf, pos)
			nb.peer_asn = v
			pos = p
		elseif fnum == 2 and wt == 2 then
			local len, p = pbReadVarint(buf, pos)
			nb.router = buffer.readstring(buf, p, len)
			pos = p + len
		elseif fnum == 3 and wt == 0 then
			local v, p = pbReadVarint(buf, pos)
			nb.latency_us = v
			pos = p
		elseif fnum == 4 and wt == 0 then
			local v, p = pbReadVarint(buf, pos)
			nb.established = v ~= 0
			pos = p
		else
			pos = pbSkipField(buf, pos, wt)
		end
	end
	return nb
end

local function decodePeerUpdateProtobuf(buf: buffer, totalLen: number): PeerUpdate
	local msg: PeerUpdate = {
		asn = 0,
		router_id = "",
		active = false,
		uptime_sec = 0,
		rssi_dbm = 0,
		cpu_load = 0,
		tags = {},
		prefixes = {},
		location = {
			region = "",
			datacenter = "",
			city = "",
			rack = 0,
			latitude = 0,
			longitude = 0,
		},
		neighbors = {},
		sequence = 0,
	}
	local pos = 0
	while pos < totalLen do
		local tag, nextPos = pbReadVarint(buf, pos)
		pos = nextPos
		local fnum = math.floor(tag / 8)
		local wt = tag % 8
		if fnum == 1 and wt == 0 then
			local v, p = pbReadVarint(buf, pos)
			msg.asn = v
			pos = p
		elseif fnum == 2 and wt == 2 then
			local len, p = pbReadVarint(buf, pos)
			msg.router_id = buffer.readstring(buf, p, len)
			pos = p + len
		elseif fnum == 3 and wt == 0 then
			local v, p = pbReadVarint(buf, pos)
			msg.active = v ~= 0
			pos = p
		elseif fnum == 4 and wt == 0 then
			local v, p = pbReadVarint(buf, pos)
			msg.uptime_sec = v
			pos = p
		elseif fnum == 5 and wt == 0 then
			local v, p = pbReadVarint(buf, pos)
			msg.rssi_dbm = wire.zigzag32Decode(v)
			pos = p
		elseif fnum == 6 and wt == 1 then
			msg.cpu_load = buffer.readf64(buf, pos)
			pos += 8
		elseif fnum == 7 and wt == 2 then
			local len, p = pbReadVarint(buf, pos)
			table.insert(msg.tags, buffer.readstring(buf, p, len))
			pos = p + len
		elseif fnum == 8 and wt == 2 then
			local len, p = pbReadVarint(buf, pos)
			local packEnd = p + len
			while p < packEnd do
				local v, np = pbReadVarint(buf, p)
				table.insert(msg.prefixes, v)
				p = np
			end
			pos = packEnd
		elseif fnum == 9 and wt == 2 then
			local len, p = pbReadVarint(buf, pos)
			msg.location = decodeLocationProtobuf(buf, p, p + len)
			pos = p + len
		elseif fnum == 10 and wt == 2 then
			local len, p = pbReadVarint(buf, pos)
			table.insert(msg.neighbors, decodeNeighborProtobuf(buf, p, p + len))
			pos = p + len
		elseif fnum == 11 and wt == 0 then
			local v, p = pbReadVarint(buf, pos)
			msg.sequence = v
			pos = p
		else
			pos = pbSkipField(buf, pos, wt)
		end
	end
	return msg
end

-- ============================================================================
-- 3. JSON (Luau) PeerUpdate Codec
-- ============================================================================

local function encodePeerUpdateJson(msg: PeerUpdate): string
	local parts: { string } = {}
	table.insert(parts, '{"asn":')
	table.insert(parts, tostring(msg.asn))
	table.insert(parts, ',"router_id":')
	table.insert(parts, escapeJsonString(msg.router_id))
	table.insert(parts, ',"active":')
	table.insert(parts, if msg.active then "true" else "false")
	table.insert(parts, ',"uptime_sec":')
	table.insert(parts, tostring(msg.uptime_sec))
	table.insert(parts, ',"rssi_dbm":')
	table.insert(parts, tostring(msg.rssi_dbm))
	table.insert(parts, ',"cpu_load":')
	table.insert(parts, tostring(msg.cpu_load))
	table.insert(parts, ',"tags":[')
	for i = 1, #msg.tags do
		if i > 1 then
			table.insert(parts, ",")
		end
		table.insert(parts, escapeJsonString(msg.tags[i]))
	end
	table.insert(parts, '],"prefixes":[')
	for i = 1, #msg.prefixes do
		if i > 1 then
			table.insert(parts, ",")
		end
		table.insert(parts, tostring(msg.prefixes[i]))
	end
	local loc = msg.location
	table.insert(parts, '],"location":{"region":')
	table.insert(parts, escapeJsonString(loc.region))
	table.insert(parts, ',"datacenter":')
	table.insert(parts, escapeJsonString(loc.datacenter))
	table.insert(parts, ',"city":')
	table.insert(parts, escapeJsonString(loc.city))
	table.insert(parts, ',"rack":')
	table.insert(parts, tostring(loc.rack))
	table.insert(parts, ',"latitude":')
	table.insert(parts, tostring(loc.latitude))
	table.insert(parts, ',"longitude":')
	table.insert(parts, tostring(loc.longitude))
	table.insert(parts, '},"neighbors":[')
	for i = 1, #msg.neighbors do
		local nb = msg.neighbors[i]
		if i > 1 then
			table.insert(parts, ",")
		end
		table.insert(parts, '{"peer_asn":')
		table.insert(parts, tostring(nb.peer_asn))
		table.insert(parts, ',"router":')
		table.insert(parts, escapeJsonString(nb.router))
		table.insert(parts, ',"latency_us":')
		table.insert(parts, tostring(nb.latency_us))
		table.insert(parts, ',"established":')
		table.insert(parts, if nb.established then "true" else "false")
		table.insert(parts, "}")
	end
	table.insert(parts, '],"sequence":')
	table.insert(parts, tostring(msg.sequence))
	table.insert(parts, "}")
	return table.concat(parts)
end

local function jsonSkipWs(s: string, pos: number): number
	local _, e = string.find(s, "^[ \t\r\n]*", pos)
	return (e or (pos - 1)) + 1
end

local function jsonParseString(s: string, pos: number): (string, number)
	local closePos = string.find(s, '"', pos + 1, true)
	local slashPos = string.find(s, "\\", pos + 1, true)
	if closePos ~= nil and (slashPos == nil or slashPos > closePos) then
		return string.sub(s, pos + 1, closePos - 1), closePos + 1
	end
	local out: { string } = {}
	local i = pos + 1
	local len = #s
	while i <= len do
		local b = string.byte(s, i)
		if b == 34 then
			return table.concat(out), i + 1
		elseif b == 92 then
			local nxt = string.byte(s, i + 1)
			if nxt == 34 then
				table.insert(out, '"')
			elseif nxt == 92 then
				table.insert(out, "\\")
			elseif nxt == 110 then
				table.insert(out, "\n")
			elseif nxt == 114 then
				table.insert(out, "\r")
			elseif nxt == 116 then
				table.insert(out, "\t")
			else
				table.insert(out, string.char(nxt))
			end
			i += 2
		else
			table.insert(out, string.char(b))
			i += 1
		end
	end
	error("unterminated json string")
end

local jsonParseValue: (s: string, pos: number) -> (any, number)

local function jsonParseArray(s: string, pos: number): ({ any }, number)
	local arr: { any } = {}
	local p = jsonSkipWs(s, pos + 1)
	if string.byte(s, p) == 93 then
		return arr, p + 1
	end
	while true do
		local val, np = jsonParseValue(s, p)
		table.insert(arr, val)
		p = jsonSkipWs(s, np)
		local ch = string.byte(s, p)
		if ch == 93 then
			return arr, p + 1
		elseif ch == 44 then
			p = jsonSkipWs(s, p + 1)
		else
			error("expected , or ] in json array")
		end
	end
end

local function jsonParseObject(s: string, pos: number): ({ [string]: any }, number)
	local obj: { [string]: any } = {}
	local p = jsonSkipWs(s, pos + 1)
	if string.byte(s, p) == 125 then
		return obj, p + 1
	end
	while true do
		local key, np = jsonParseString(s, p)
		p = jsonSkipWs(s, np)
		if string.byte(s, p) ~= 58 then
			error("expected : in json object")
		end
		p = jsonSkipWs(s, p + 1)
		local val, vp = jsonParseValue(s, p)
		obj[key] = val
		p = jsonSkipWs(s, vp)
		local ch = string.byte(s, p)
		if ch == 125 then
			return obj, p + 1
		elseif ch == 44 then
			p = jsonSkipWs(s, p + 1)
		else
			error("expected , or } in json object")
		end
	end
end

jsonParseValue = function(s: string, pos: number): (any, number)
	local p = jsonSkipWs(s, pos)
	local ch = string.byte(s, p)
	if ch == 34 then
		return jsonParseString(s, p)
	elseif ch == 123 then
		return jsonParseObject(s, p)
	elseif ch == 91 then
		return jsonParseArray(s, p)
	elseif ch == 116 then
		return true, p + 4
	elseif ch == 102 then
		return false, p + 5
	elseif ch == 110 then
		return nil, p + 4
	else
		local sIdx, eIdx = string.find(s, "^%-?%d+%.?%d*[eE]?[%+%-]?%d*", p)
		if sIdx == nil or eIdx == nil then
			error("invalid json number")
		end
		local num = tonumber(string.sub(s, sIdx, eIdx))
		return num, eIdx + 1
	end
end

local function decodePeerUpdateJson(s: string): PeerUpdate
	local obj, _ = jsonParseObject(s, 1)
	return obj :: any
end

-- ============================================================================
-- Benchmark Harness
-- ============================================================================

type BenchResult = {
	name: string,
	nsPerOp: number,
	opsPerSec: number,
	wireBytes: number?,
	highlight: boolean?,
	baseline: boolean?,
}

type BenchCategory = {
	id: string,
	title: string,
	unit: string,
	results: { BenchResult },
}

local sink = 0

local function runBench(
	name: string,
	fn: () -> number,
	wireBytes: number?,
	highlight: boolean?,
	baseline: boolean?,
	minSec: number?
): BenchResult
	local targetSec = minSec or 0.25
	local warmStart = os.clock()
	local warmIters = 0
	while os.clock() - warmStart < 0.04 or warmIters < 100 do
		sink = bit32.bxor(sink, fn())
		warmIters += 1
	end

	local t0 = os.clock()
	local iters = 0
	while os.clock() - t0 < targetSec do
		for _ = 1, 32 do
			sink = bit32.bxor(sink, fn())
		end
		iters += 32
	end
	local elapsed = os.clock() - t0
	local nsPerOp = math.floor((elapsed * 1e9) / iters + 0.5)
	if nsPerOp < 1 then
		nsPerOp = 1
	end
	local opsPerSec = math.floor(1e9 / nsPerOp + 0.5)
	return {
		name = name,
		nsPerOp = nsPerOp,
		opsPerSec = opsPerSec,
		wireBytes = wireBytes,
		highlight = highlight,
		baseline = baseline,
	}
end

-- ============================================================================
-- Execute All 6 Canonical Benchmark Categories
-- ============================================================================

local argRuntime, argPlatform, argArch, argCpu = ...
local runtimeStr = if type(argRuntime) == "string" and #argRuntime > 0
	then argRuntime
	else "Luau 0.751 (native codegen)"
local platformStr = if type(argPlatform) == "string" and #argPlatform > 0
	then argPlatform
	else "darwin"
local archStr = if type(argArch) == "string" and #argArch > 0 then argArch else "arm64"
local cpuStr = if type(argCpu) == "string" and #argCpu > 0 then argCpu else "unknown"

local sample = createSamplePeerUpdate()
local large = createLargeNestedPeerUpdate()
local manyNb = createManyNeighborsPeerUpdate()
local grownDatacenter = string.rep("d", 20480)

local obEnc = encoder.new(1024)
encodePeerUpdateOmniBuf(obEnc, sample)
local obSampleWire = obEnc:toBuffer()

local obLargeEnc = encoder.new(65536)
encodePeerUpdateOmniBuf(obLargeEnc, large)
local obLargeWire = obLargeEnc:toBuffer()

local obManyEnc = encoder.new(4096)
encodePeerUpdateOmniBuf(obManyEnc, manyNb)
local obManyWire = obManyEnc:toBuffer()

local pbWriter = pbNewWriter(1024)
encodePeerUpdateProtobuf(pbWriter, sample)
local pbSampleLen = pbWriter.pos
local pbSampleWire = buffer.create(pbSampleLen)
buffer.copy(pbSampleWire, 0, pbWriter.buf, 0, pbSampleLen)

local pbLargeWriter = pbNewWriter(65536)
encodePeerUpdateProtobuf(pbLargeWriter, large)
local pbLargeLen = pbLargeWriter.pos

local pbManyWriter = pbNewWriter(4096)
encodePeerUpdateProtobuf(pbManyWriter, manyNb)
local pbManyLen = pbManyWriter.pos
local pbManyWire = buffer.create(pbManyLen)
buffer.copy(pbManyWire, 0, pbManyWriter.buf, 0, pbManyLen)

local jsonSampleWire = encodePeerUpdateJson(sample)
local jsonLargeWire = encodePeerUpdateJson(large)
local jsonManyWire = encodePeerUpdateJson(manyNb)

local growEnc = encoder.new(65536)
local growViewCheck = opaque.new(obManyWire)
local growLocCheck = growViewCheck:getSubMsg(9) :: OmniBuf.OpaqueView
growLocCheck:setString(2, grownDatacenter)
growViewCheck:setSubMsg(9, growLocCheck)
growViewCheck:marshalInto(growEnc, false)
local obGrownLen = growEnc:length()

local pbGrowCheck = decodePeerUpdateProtobuf(pbManyWire, pbManyLen)
pbGrowCheck.location.datacenter = grownDatacenter
encodePeerUpdateProtobuf(pbLargeWriter, pbGrowCheck)
local pbGrownLen = pbLargeWriter.pos

local jsonGrowCheck = decodePeerUpdateJson(jsonManyWire)
jsonGrowCheck.location.datacenter = grownDatacenter
local jsonGrownLen = #encodePeerUpdateJson(jsonGrowCheck)

-- Verify decode accuracy before benchmarking
local checkOb = decodePeerUpdateOmniBuf(obSampleWire)
assert(checkOb.asn == 64512)
assert(checkOb.location.city == "Frankfurt")
assert(checkOb.sequence == 9876543210)
assert(opaque.readSubMsgString(obSampleWire, 9, 3) == "Frankfurt")
assert(decodePeerUpdateProtobuf(pbSampleWire, pbSampleLen).location.city == "Frankfurt")
assert(decodePeerUpdateJson(jsonSampleWire).location.city == "Frankfurt")

local categories: { BenchCategory } = {}

-- 1. encode
table.insert(categories, {
	id = "encode",
	title = "Full Message Encode Speed",
	unit = "ns",
	results = {
		runBench("OmniBuf (Luau buffer)", function()
			obEnc:reset()
			encodePeerUpdateOmniBuf(obEnc, sample)
			return obEnc._pos
		end, buffer.len(obSampleWire), true, true),
		runBench("Protobuf (Luau LEB128 Wire)", function()
			encodePeerUpdateProtobuf(pbWriter, sample)
			return pbWriter.pos
		end, pbSampleLen),
		runBench("JSON (Luau)", function()
			return #encodePeerUpdateJson(sample)
		end, #jsonSampleWire),
	},
})

-- 2. decode
table.insert(categories, {
	id = "decode",
	title = "Full Message Decode Speed",
	unit = "ns",
	results = {
		runBench("OmniBuf (Luau buffer)", function()
			return decodePeerUpdateOmniBuf(obSampleWire).asn
		end, nil, true, true),
		runBench("Protobuf (Luau LEB128 Wire)", function()
			return decodePeerUpdateProtobuf(pbSampleWire, pbSampleLen).asn
		end),
		runBench("JSON (Luau)", function()
			return decodePeerUpdateJson(jsonSampleWire).asn
		end),
	},
})

-- 3. lookup_city
table.insert(categories, {
	id = "lookup_city",
	title = "Read a Single Nested Field",
	unit = "ns",
	results = {
		runBench("OmniBuf (Luau buffer)", function()
			return #opaque.readSubMsgString(obSampleWire, 9, 3)
		end, nil, true, true),
		runBench("Protobuf (Luau LEB128 Wire)", function()
			return #decodePeerUpdateProtobuf(pbSampleWire, pbSampleLen).location.city
		end),
		runBench("JSON (Luau)", function()
			return #decodePeerUpdateJson(jsonSampleWire).location.city
		end),
	},
})

-- 4. mutate_sequence
table.insert(categories, {
	id = "mutate_sequence",
	title = "Selective Single-Field Mutation",
	unit = "ns",
	results = {
		runBench("OmniBuf (Luau buffer)", function()
			local view = opaque.new(obSampleWire)
			local seq = view:getUintNumber(11)
			view:setUintNumber(11, seq + 1)
			obEnc:reset()
			view:marshalInto(obEnc, false)
			return obEnc._pos
		end, nil, true, true),
		runBench("Protobuf (Luau LEB128 Wire)", function()
			local msg = decodePeerUpdateProtobuf(pbSampleWire, pbSampleLen)
			msg.sequence += 1
			encodePeerUpdateProtobuf(pbWriter, msg)
			return pbWriter.pos
		end),
		runBench("JSON (Luau)", function()
			local msg = decodePeerUpdateJson(jsonSampleWire)
			msg.sequence += 1
			return #encodePeerUpdateJson(msg)
		end),
	},
})

-- 5. encode_nested_shift
table.insert(categories, {
	id = "encode_nested_shift",
	title = "Large Embedded Message Encode",
	unit = "ns",
	results = {
		runBench("OmniBuf (Luau buffer)", function()
			obLargeEnc:reset()
			encodePeerUpdateOmniBuf(obLargeEnc, large)
			return obLargeEnc._pos
		end, buffer.len(obLargeWire), true, true),
		runBench("Protobuf (Luau LEB128 Wire)", function()
			encodePeerUpdateProtobuf(pbLargeWriter, large)
			return pbLargeWriter.pos
		end, pbLargeLen),
		runBench("JSON (Luau)", function()
			return #encodePeerUpdateJson(large)
		end, #jsonLargeWire),
	},
})

-- 6. mutate_embedded_grow
table.insert(categories, {
	id = "mutate_embedded_grow",
	title = "Embedded Message Growth",
	unit = "ns",
	results = {
		runBench("OmniBuf (Luau buffer)", function()
			local view = opaque.new(obManyWire)
			local loc = view:getSubMsg(9) :: OmniBuf.OpaqueView
			loc:setString(2, grownDatacenter)
			view:setSubMsg(9, loc)
			growEnc:reset()
			view:marshalInto(growEnc, false)
			return growEnc._pos
		end, obGrownLen, true, true),
		runBench("Protobuf (Luau LEB128 Wire)", function()
			local msg = decodePeerUpdateProtobuf(pbManyWire, pbManyLen)
			msg.location.datacenter = grownDatacenter
			encodePeerUpdateProtobuf(pbLargeWriter, msg)
			return pbLargeWriter.pos
		end, pbGrownLen),
		runBench("JSON (Luau)", function()
			local msg = decodePeerUpdateJson(jsonManyWire)
			msg.location.datacenter = grownDatacenter
			return #encodePeerUpdateJson(msg)
		end, jsonGrownLen),
	},
})

local lines: { string } = {}
table.insert(lines, "{")
table.insert(lines, '  "language": "luau",')
table.insert(lines, '  "runtime": ' .. escapeJsonString(runtimeStr) .. ",")
table.insert(lines, '  "platform": ' .. escapeJsonString(platformStr) .. ",")
table.insert(lines, '  "arch": ' .. escapeJsonString(archStr) .. ",")
table.insert(lines, '  "cpu": ' .. escapeJsonString(cpuStr) .. ",")
table.insert(lines, '  "workload": "PeerUpdate",')
table.insert(lines, '  "categories": [')
for ci, cat in ipairs(categories) do
	table.insert(lines, "    {")
	table.insert(lines, '      "id": ' .. escapeJsonString(cat.id) .. ",")
	table.insert(lines, '      "title": ' .. escapeJsonString(cat.title) .. ",")
	table.insert(lines, '      "unit": ' .. escapeJsonString(cat.unit) .. ",")
	table.insert(lines, '      "results": [')
	for ri, res in ipairs(cat.results) do
		table.insert(lines, "        {")
		local fields: { string } = {}
		table.insert(fields, '          "name": ' .. escapeJsonString(res.name))
		table.insert(fields, '          "nsPerOp": ' .. tostring(res.nsPerOp))
		table.insert(fields, '          "opsPerSec": ' .. tostring(res.opsPerSec))
		if res.wireBytes ~= nil then
			table.insert(fields, '          "wireBytes": ' .. tostring(res.wireBytes))
		end
		if res.highlight then
			table.insert(fields, '          "highlight": true')
		end
		if res.baseline then
			table.insert(fields, '          "baseline": true')
		end
		table.insert(lines, table.concat(fields, ",\n"))
		table.insert(lines, if ri < #cat.results then "        }," else "        }")
	end
	table.insert(lines, "      ]")
	table.insert(lines, if ci < #categories then "    }," else "    }")
end
table.insert(lines, "  ]")
table.insert(lines, "}")

if sink == -123456789 then
	error("unreachable")
end

print(table.concat(lines, "\n"))
