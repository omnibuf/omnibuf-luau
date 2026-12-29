--!strict
--!native
--!optimize 2
-- Reproducible PeerUpdate benchmark suite comparing:
--   1. OmniBuf (Luau buffer) with canonical fast path, SWAR, and Opaque splicing
--   2. Protobuf (protoc-gen-luau) generated from omnibuf.bench.PeerUpdate
--   3. JSON (Luau)
--
-- Writes canonical OmniBuf benchmark JSON to stdout so `just bench` captures it
-- into testdata/benchmarks.json.

local OmniBuf = require("../src")
local pbPeer: any = require("./proto_gen/omnibuf/bench/peer")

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

local function toPbPeerUpdate(p: PeerUpdate): any
	local nbs: { any } = table.create(#p.neighbors)
	for i = 1, #p.neighbors do
		local nb = p.neighbors[i]
		nbs[i] = pbPeer.Neighbor.new({
			peer_asn = nb.peer_asn,
			router = nb.router,
			latency_us = nb.latency_us,
			established = nb.established,
		})
	end
	return pbPeer.PeerUpdate.new({
		asn = p.asn,
		router_id = p.router_id,
		active = p.active,
		uptime_sec = p.uptime_sec,
		rssi_dbm = p.rssi_dbm,
		cpu_load = p.cpu_load,
		tags = table.clone(p.tags),
		prefixes = table.clone(p.prefixes),
		location = pbPeer.Location.new({
			region = p.location.region,
			datacenter = p.location.datacenter,
			city = p.location.city,
			rack = p.location.rack,
			latitude = p.location.latitude,
			longitude = p.location.longitude,
		}),
		neighbors = nbs,
		sequence = p.sequence,
	})
end

-- ============================================================================
-- 1. OmniBuf (Luau buffer) Canonical Fast-Path Codec
-- ============================================================================

-- Pre-encoded 1B and 2B OmniBuf tag constants:
-- Field 1..7: ((fnum << 4 | wt) << 1) | 1
-- Field 8..11: ((fnum << 4 | wt) << 2) | 2
local TAG_F1_UINT = 0x21 -- (1 << 4 | 0) << 1 | 1
local TAG_F1_STR = 0x35 -- (1 << 4 | 10) << 1 | 1
local TAG_F1_STR_1B = 0x0135
local TAG_F2_STR = 0x55 -- (2 << 4 | 10) << 1 | 1
local TAG_F2_STR_1B = 0x0155
local TAG_F3_UINT = 0x61 -- (3 << 4 | 0) << 1 | 1
local TAG_F3_BOOL_T = 0x67 -- (3 << 4 | 3) << 1 | 1
local TAG_F3_STR = 0x75 -- (3 << 4 | 10) << 1 | 1
local TAG_F3_STR_1B = 0x0175
local TAG_F4_UINT = 0x81 -- (4 << 4 | 0) << 1 | 1
local TAG_F4_UINT_1B = 0x0181
local TAG_F4_BOOL_T = 0x87 -- (4 << 4 | 3) << 1 | 1
local TAG_F5_SINT = 0xA3 -- (5 << 4 | 1) << 1 | 1
local TAG_F5_SINT_1B = 0x01A3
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

-- Overlapping 16B/4B SWAR ASCII check (zero-loop for 4..32 byte strings)
local function isAsciiFast(buf: buffer, pos: number, len: number): boolean
	if len >= 16 then
		local endPos = pos + len
		local w = bit32.bor(
			bit32.bor(buffer.readu32(buf, pos), buffer.readu32(buf, pos + 4)),
			bit32.bor(buffer.readu32(buf, pos + 8), buffer.readu32(buf, pos + 12))
		)
		local lim = endPos - 16
		local i = pos + 16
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
		if lim > pos then
			w = bit32.bor(
				w,
				bit32.bor(
					bit32.bor(buffer.readu32(buf, lim), buffer.readu32(buf, lim + 4)),
					bit32.bor(buffer.readu32(buf, lim + 8), buffer.readu32(buf, lim + 12))
				)
			)
		end
		return bit32.band(w, 0x80808080) == 0
	elseif len >= 4 then
		local endPos = pos + len
		local w = bit32.bor(buffer.readu32(buf, pos), buffer.readu32(buf, endPos - 4))
		if len > 8 then
			w = bit32.bor(
				w,
				bit32.bor(buffer.readu32(buf, pos + 4), buffer.readu32(buf, endPos - 8))
			)
		end
		return bit32.band(w, 0x80808080) == 0
	end
	for i = pos, pos + len - 1 do
		if buffer.readu8(buf, i) >= 0x80 then
			return false
		end
	end
	return true
end

-- General fallback decoder (handles out-of-order, unknown fields, Field #0, non-ASCII UTF-8)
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
			local tags: { string } = table.create(count) :: any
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
			local prefs: { number } = table.create(count) :: any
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
			local nbs: { Neighbor } = table.create(count) :: any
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

-- Go-style ascending-order canonical fast-path decoder for PeerUpdate.
-- Uses combined u16/u32 tag+length checks, overlapping 16B SWAR ASCII validation,
-- and returns nil on any mismatch so the caller falls back cleanly.
local function tryDecodePeerUpdateCanonical(buf: buffer): PeerUpdate?
	local totalLen = buffer.len(buf)
	if totalLen < 40 then
		return nil
	end
	local pos = 0

	-- F1: asn (1B tag + 1/2/4B varint)
	if buffer.readu8(buf, 0) ~= TAG_F1_UINT then
		return nil
	end
	local asn: number
	local v1 = buffer.readu32(buf, 1)
	local m1 = bit32.band(v1, 7)
	if m1 == 4 then
		asn = bit32.rshift(v1, 3)
		pos = 5
	elseif bit32.band(m1, 1) ~= 0 then
		asn = bit32.band(bit32.rshift(v1, 1), 0x7F)
		pos = 2
	elseif bit32.band(m1, 2) ~= 0 then
		asn = bit32.band(bit32.rshift(v1, 2), 0x3FFF)
		pos = 3
	else
		return nil
	end

	-- F2: router_id (u16 tag + 1B len)
	local tw = buffer.readu16(buf, pos)
	if bit32.band(tw, 0x01FF) ~= TAG_F2_STR_1B then
		return nil
	end
	local sl = bit32.rshift(tw, 9)
	local sp = pos + 2
	pos = sp + sl
	if pos + 16 > totalLen or not isAsciiFast(buf, sp, sl) then
		return nil
	end
	local routerId = buffer.readstring(buf, sp, sl)

	-- F3: active (1B bool)
	local fb = buffer.readu8(buf, pos)
	if bit32.band(fb, 0xFD) ~= 0x65 then
		return nil
	end
	local active = fb == 0x67
	pos += 1

	-- F4: uptime_sec (1B tag + 1/2/4/9B varint)
	if buffer.readu8(buf, pos) ~= TAG_F4_UINT then
		return nil
	end
	local uptimeSec: number
	local v4 = buffer.readu32(buf, pos + 1)
	local m4 = bit32.band(v4, 7)
	if m4 == 4 then
		uptimeSec = bit32.rshift(v4, 3)
		pos += 5
	elseif bit32.band(m4, 1) ~= 0 then
		uptimeSec = bit32.band(bit32.rshift(v4, 1), 0x7F)
		pos += 2
	elseif bit32.band(m4, 2) ~= 0 then
		uptimeSec = bit32.band(bit32.rshift(v4, 2), 0x3FFF)
		pos += 3
	elseif bit32.band(v4, 0xFF) == 0 and pos + 10 <= totalLen then
		uptimeSec = buffer.readu32(buf, pos + 6) * TWO32 + buffer.readu32(buf, pos + 2)
		pos += 10
	else
		return nil
	end

	-- F5: rssi_dbm (u16 tag + 1B sint)
	if pos + 16 > totalLen then
		return nil
	end
	tw = buffer.readu16(buf, pos)
	if bit32.band(tw, 0x01FF) ~= TAG_F5_SINT_1B then
		return nil
	end
	local u5 = bit32.rshift(tw, 9)
	local rssiDbm = if bit32.band(u5, 1) ~= 0 then -bit32.rshift(u5, 1) - 1 else bit32.rshift(u5, 1)
	pos += 2

	-- F6: cpu_load (1B tag + f64)
	if buffer.readu8(buf, pos) ~= TAG_F6_F64 then
		return nil
	end
	local cpuLoad = buffer.readf64(buf, pos + 1)
	pos += 9

	-- F7: tags (single u32 checks 1B tag 0xFB + 2B len + WireType.String 0x0A)
	if pos + 5 > totalLen then
		return nil
	end
	local w7 = buffer.readu32(buf, pos)
	if bit32.band(w7, 0xFF0003FF) ~= 0x0A0002FB then
		return nil
	end
	local al7 = bit32.band(bit32.rshift(w7, 10), 0x3FFF)
	local end7 = pos + 3 + al7
	if end7 > totalLen then
		return nil
	end
	local cb7 = buffer.readu8(buf, pos + 4)
	if bit32.band(cb7, 1) == 0 then
		return nil
	end
	local cnt7 = bit32.rshift(cb7, 1)
	local cur = pos + 5
	if not isAsciiFast(buf, cur, end7 - cur) then
		return nil
	end
	local tags: { string } = table.create(cnt7) :: any
	for i = 1, cnt7 do
		local sb = buffer.readu8(buf, cur)
		if bit32.band(sb, 1) == 0 then
			return nil
		end
		local len = bit32.rshift(sb, 1)
		local p = cur + 1
		cur = p + len
		if cur > end7 then
			return nil
		end
		tags[i] = buffer.readstring(buf, p, len)
	end
	if cur ~= end7 then
		return nil
	end
	pos = end7

	-- F8: prefixes (single u32 checks 2B tag 0x0236 + 2B len)
	if pos + 6 > totalLen then
		return nil
	end
	local w8 = buffer.readu32(buf, pos)
	if bit32.band(w8, 0x0003FFFF) ~= 0x00020236 then
		return nil
	end
	local al8 = bit32.rshift(w8, 18)
	local bp8 = pos + 4
	local end8 = bp8 + al8
	if end8 > totalLen then
		return nil
	end
	local h8 = buffer.readu16(buf, bp8)
	if bit32.band(h8, 0x01FF) ~= 0x0100 then
		return nil
	end
	local cnt8 = bit32.rshift(h8, 9)
	cur = bp8 + 2
	local prefixes: { number } = table.create(cnt8) :: any
	local pIdx = 1
	-- 4-lane SWAR fast path when leading elements are 1-byte varints
	while pIdx + 3 <= cnt8 and cur + 4 <= end8 do
		local w = buffer.readu32(buf, cur)
		if bit32.band(w, 0x01010101) ~= 0x01010101 then
			break
		end
		prefixes[pIdx] = bit32.band(bit32.rshift(w, 1), 0x7F)
		prefixes[pIdx + 1] = bit32.band(bit32.rshift(w, 9), 0x7F)
		prefixes[pIdx + 2] = bit32.band(bit32.rshift(w, 17), 0x7F)
		prefixes[pIdx + 3] = bit32.rshift(w, 25)
		cur += 4
		pIdx += 4
	end
	for i = pIdx, cnt8 do
		local vb = buffer.readu8(buf, cur)
		if bit32.band(vb, 4) ~= 0 and cur + 4 <= end8 then
			prefixes[i] = bit32.rshift(buffer.readu32(buf, cur), 3)
			cur += 4
		elseif vb == 0 and cur + 9 <= end8 then
			prefixes[i] = buffer.readu32(buf, cur + 1)
			cur += 9
		elseif bit32.band(vb, 1) ~= 0 then
			prefixes[i] = bit32.rshift(vb, 1)
			cur += 1
		elseif bit32.band(vb, 2) ~= 0 and cur + 2 <= end8 then
			prefixes[i] = bit32.rshift(buffer.readu16(buf, cur), 2)
			cur += 2
		else
			return nil
		end
	end
	if cur ~= end8 then
		return nil
	end
	pos = end8

	-- F9: location (single u32 checks 2B tag 0x0272 + 2B len)
	if pos + 18 > totalLen then
		return nil
	end
	local w9 = buffer.readu32(buf, pos)
	if bit32.band(w9, 0x0003FFFF) ~= 0x00020272 then
		return nil
	end
	local ml9 = bit32.rshift(w9, 18)
	local lp = pos + 4
	local end9 = lp + ml9
	if end9 > totalLen then
		return nil
	end
	local locStrStart = lp
	tw = buffer.readu16(buf, lp)
	if bit32.band(tw, 0x01FF) ~= TAG_F1_STR_1B then
		return nil
	end
	local l1 = bit32.rshift(tw, 9)
	local reg = buffer.readstring(buf, lp + 2, l1)
	lp += 2 + l1
	if lp + 2 > end9 then
		return nil
	end
	tw = buffer.readu16(buf, lp)
	if bit32.band(tw, 0x01FF) ~= TAG_F2_STR_1B then
		return nil
	end
	local l2 = bit32.rshift(tw, 9)
	local dc = buffer.readstring(buf, lp + 2, l2)
	lp += 2 + l2
	if lp + 2 > end9 then
		return nil
	end
	tw = buffer.readu16(buf, lp)
	if bit32.band(tw, 0x01FF) ~= TAG_F3_STR_1B then
		return nil
	end
	local l3 = bit32.rshift(tw, 9)
	local city = buffer.readstring(buf, lp + 2, l3)
	lp += 2 + l3
	if lp + 12 ~= end9 or not isAsciiFast(buf, locStrStart, lp - locStrStart) then
		return nil
	end
	tw = buffer.readu16(buf, lp)
	if bit32.band(tw, 0x01FF) ~= TAG_F4_UINT_1B then
		return nil
	end
	local rack = bit32.rshift(tw, 9)
	lp += 2
	if buffer.readu8(buf, lp) ~= TAG_F5_F32 or buffer.readu8(buf, lp + 5) ~= TAG_F6_F32 then
		return nil
	end
	local lat = buffer.readf32(buf, lp + 1)
	local lon = buffer.readf32(buf, lp + 6)
	pos = end9

	-- F10: neighbors (single u32 checks 2B tag 0x02B6 + 2B len)
	if pos + 6 > totalLen then
		return nil
	end
	local w10 = buffer.readu32(buf, pos)
	if bit32.band(w10, 0x0003FFFF) ~= 0x000202B6 then
		return nil
	end
	local al10 = bit32.rshift(w10, 18)
	local bp10 = pos + 4
	local end10 = bp10 + al10
	if end10 > totalLen then
		return nil
	end
	local h10 = buffer.readu16(buf, bp10)
	if bit32.band(h10, 0x01FF) ~= 0x010C then
		return nil
	end
	local cnt10 = bit32.rshift(h10, 9)
	cur = bp10 + 2
	local nbs: { Neighbor } = table.create(cnt10) :: any
	for i = 1, cnt10 do
		if cur + 6 > end10 then
			return nil
		end
		local mlw = buffer.readu16(buf, cur)
		if bit32.band(mlw, 3) ~= 2 then
			return nil
		end
		local nPos = cur + 2
		local nEnd = nPos + bit32.rshift(mlw, 2)
		if nEnd > end10 then
			return nil
		end

		local wn1 = buffer.readu32(buf, nPos)
		local pAsn: number
		if bit32.band(wn1, 0x03FF) == 0x0221 then
			pAsn = bit32.band(bit32.rshift(wn1, 10), 0x3FFF)
			nPos += 3
		elseif bit32.band(wn1, 0x01FF) == 0x0121 then
			pAsn = bit32.band(bit32.rshift(wn1, 9), 0x7F)
			nPos += 2
		else
			return nil
		end

		tw = buffer.readu16(buf, nPos)
		if bit32.band(tw, 0x01FF) ~= TAG_F2_STR_1B then
			return nil
		end
		local rLen = bit32.rshift(tw, 9)
		local rSp = nPos + 2
		nPos = rSp + rLen
		if nPos + 2 > nEnd or not isAsciiFast(buf, rSp, rLen) then
			return nil
		end
		local router = buffer.readstring(buf, rSp, rLen)

		local latUs: number
		if nPos + 3 <= nEnd then
			local wn3 = buffer.readu32(buf, nPos)
			if bit32.band(wn3, 0x03FF) == 0x0261 then
				latUs = bit32.band(bit32.rshift(wn3, 10), 0x3FFF)
				nPos += 3
			elseif bit32.band(wn3, 0x01FF) == 0x0161 then
				latUs = bit32.band(bit32.rshift(wn3, 9), 0x7F)
				nPos += 2
			else
				return nil
			end
		else
			local tw3 = buffer.readu16(buf, nPos)
			if bit32.band(tw3, 0x01FF) ~= 0x0161 then
				return nil
			end
			latUs = bit32.rshift(tw3, 9)
			nPos += 2
		end

		local est = false
		if nPos < nEnd then
			local eb = buffer.readu8(buf, nPos)
			if bit32.band(eb, 0xFD) ~= 0x85 then
				return nil
			end
			est = eb == 0x87
			nPos += 1
		end
		if nPos ~= nEnd then
			return nil
		end
		nbs[i] = {
			peer_asn = pAsn,
			router = router,
			latency_us = latUs,
			established = est,
		}
		cur = nEnd
	end
	if cur ~= end10 then
		return nil
	end
	pos = end10

	-- F11: sequence
	if pos + 3 > totalLen or buffer.readu16(buf, pos) ~= TAG_F11_UINT then
		return nil
	end
	local sequence: number
	local b11 = buffer.readu8(buf, pos + 2)
	if b11 == 0 and pos + 11 == totalLen then
		sequence = buffer.readu32(buf, pos + 7) * TWO32 + buffer.readu32(buf, pos + 3)
	elseif bit32.band(b11, 1) ~= 0 and pos + 3 == totalLen then
		sequence = bit32.rshift(b11, 1)
	elseif bit32.band(b11, 2) ~= 0 and pos + 4 == totalLen then
		sequence = bit32.rshift(buffer.readu16(buf, pos + 2), 2)
	elseif bit32.band(b11, 4) ~= 0 and pos + 6 == totalLen then
		sequence = bit32.rshift(buffer.readu32(buf, pos + 2), 3)
	else
		return nil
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
			region = reg,
			datacenter = dc,
			city = city,
			rack = rack,
			latitude = lat,
			longitude = lon,
		},
		neighbors = nbs,
		sequence = sequence,
	}
end

local function decodePeerUpdateOmniBuf(buf: buffer): PeerUpdate
	return tryDecodePeerUpdateCanonical(buf) or decodePeerUpdateOmniBufFallback(buf)
end

-- ============================================================================
-- 2. JSON (Luau) PeerUpdate Codec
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
-- Parity Verification (all 11 PeerUpdate fields across all 3 codecs)
-- ============================================================================

local function assertPeerParity(label: string, got: any, want: PeerUpdate)
	assert(got.asn == want.asn, label .. ": asn")
	assert(got.router_id == want.router_id, label .. ": router_id")
	assert(got.active == want.active, label .. ": active")
	assert(got.uptime_sec == want.uptime_sec, label .. ": uptime_sec")
	assert(got.rssi_dbm == want.rssi_dbm, label .. ": rssi_dbm")
	assert(math.abs(got.cpu_load - want.cpu_load) < 1e-12, label .. ": cpu_load")
	assert(#got.tags == #want.tags, label .. ": #tags")
	for i = 1, #want.tags do
		assert(got.tags[i] == want.tags[i], label .. ": tags[" .. tostring(i) .. "]")
	end
	assert(#got.prefixes == #want.prefixes, label .. ": #prefixes")
	for i = 1, #want.prefixes do
		assert(got.prefixes[i] == want.prefixes[i], label .. ": prefixes[" .. tostring(i) .. "]")
	end
	assert(got.location ~= nil, label .. ": location")
	assert(got.location.region == want.location.region, label .. ": location.region")
	assert(got.location.datacenter == want.location.datacenter, label .. ": location.datacenter")
	assert(got.location.city == want.location.city, label .. ": location.city")
	assert(got.location.rack == want.location.rack, label .. ": location.rack")
	assert(math.abs(got.location.latitude - want.location.latitude) < 1e-4, label .. ": lat")
	assert(math.abs(got.location.longitude - want.location.longitude) < 1e-4, label .. ": lon")
	assert(#got.neighbors == #want.neighbors, label .. ": #neighbors")
	for i = 1, #want.neighbors do
		local gn = got.neighbors[i]
		local wn = want.neighbors[i]
		assert(gn.peer_asn == wn.peer_asn, label .. ": neighbor.peer_asn")
		assert(gn.router == wn.router, label .. ": neighbor.router")
		assert(gn.latency_us == wn.latency_us, label .. ": neighbor.latency_us")
		assert(gn.established == wn.established, label .. ": neighbor.established")
	end
	assert(got.sequence == want.sequence, label .. ": sequence")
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

local pbSample = toPbPeerUpdate(sample)
local pbLarge = toPbPeerUpdate(large)
local pbManyNb = toPbPeerUpdate(manyNb)

local obEnc = encoder.new(1024)
encodePeerUpdateOmniBuf(obEnc, sample)
local obSampleWire = obEnc:toBuffer()

local obLargeEnc = encoder.new(65536)
encodePeerUpdateOmniBuf(obLargeEnc, large)
local obLargeWire = obLargeEnc:toBuffer()

local obManyEnc = encoder.new(4096)
encodePeerUpdateOmniBuf(obManyEnc, manyNb)
local obManyWire = obManyEnc:toBuffer()

local pbSampleWire: buffer = pbSample:encode()
local pbLargeWire: buffer = pbLarge:encode()
local pbManyWire: buffer = pbManyNb:encode()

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

local pbGrowCheck = pbPeer.PeerUpdate.decode(pbManyWire)
pbGrowCheck.location.datacenter = grownDatacenter
local pbGrownLen = buffer.len(pbGrowCheck:encode())

local jsonGrowCheck = decodePeerUpdateJson(jsonManyWire)
jsonGrowCheck.location.datacenter = grownDatacenter
local jsonGrownLen = #encodePeerUpdateJson(jsonGrowCheck)

-- Verify full 11-field parity across OmniBuf, protoc-gen-luau, and JSON before benchmarking
assertPeerParity("OmniBuf", decodePeerUpdateOmniBuf(obSampleWire), sample)
assertPeerParity("Protobuf (protoc-gen-luau)", pbPeer.PeerUpdate.decode(pbSampleWire), sample)
assertPeerParity("JSON (Luau)", decodePeerUpdateJson(jsonSampleWire), sample)
assert(opaque.readSubMsgString(obSampleWire, 9, 3) == "Frankfurt")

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
		runBench("Protobuf (protoc-gen-luau)", function()
			return buffer.len(pbSample:encode())
		end, buffer.len(pbSampleWire)),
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
		runBench("Protobuf (protoc-gen-luau)", function()
			return pbPeer.PeerUpdate.decode(pbSampleWire).asn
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
		runBench("Protobuf (protoc-gen-luau)", function()
			local msg = pbPeer.PeerUpdate.decode(pbSampleWire)
			return #msg.location.city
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
		runBench("Protobuf (protoc-gen-luau)", function()
			local msg = pbPeer.PeerUpdate.decode(pbSampleWire)
			msg.sequence += 1
			return buffer.len(msg:encode())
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
		runBench("Protobuf (protoc-gen-luau)", function()
			return buffer.len(pbLarge:encode())
		end, buffer.len(pbLargeWire)),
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
		runBench("Protobuf (protoc-gen-luau)", function()
			local msg = pbPeer.PeerUpdate.decode(pbManyWire)
			msg.location.datacenter = grownDatacenter
			return buffer.len(msg:encode())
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
