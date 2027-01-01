--!strict
-- OmniBuf Luau cross-language conformance adapter (Tier 3 Struct + Tier 4 Blind).
-- Executed directly by the Luau VM via conformance/run_adapter.py.

local OmniBuf = require("../src")

local wire = OmniBuf.wire
local defineSchema = OmniBuf.defineSchema

-- Protocol framing schemas (matching omnibuf-go/internal/conformance/protocol.go)

local ConformanceRequestSchema = defineSchema("ConformanceRequest", {
	{ id = 1, name = "test_name", kind = "string" },
	{ id = 2, name = "message_type", kind = "string" },
	{ id = 3, name = "tier", kind = "uint32" },
	{ id = 4, name = "requested_output_format", kind = "uint32" },
	{ id = 5, name = "omnibuf_payload", kind = "bytes" },
	{ id = 6, name = "json_payload", kind = "string" },
	{ id = 7, name = "self_describing", kind = "bool" },
	{ id = 8, name = "test_opaque_splice", kind = "bool" },
	{ id = 9, name = "test_opaque_splice_shrink", kind = "bool" },
})

local ConformanceResponseSchema = defineSchema("ConformanceResponse", {
	{ id = 1, name = "parse_error", kind = "string" },
	{ id = 2, name = "serialize_error", kind = "string" },
	{ id = 3, name = "runtime_error", kind = "string" },
	{ id = 4, name = "skipped", kind = "string" },
	{ id = 5, name = "omnibuf_payload", kind = "bytes" },
	{ id = 6, name = "json_payload", kind = "string" },
})

-- Canonical Tier 3 Conformance Schemas

local LocationSchema = defineSchema("Location", {
	{ id = 1, name = "region", kind = "string" },
	{ id = 2, name = "datacenter", kind = "string" },
	{ id = 3, name = "city", kind = "string" },
	{ id = 4, name = "rack", kind = "uint32" },
	{ id = 5, name = "latitude", kind = "float32" },
	{ id = 6, name = "longitude", kind = "float32" },
})

local NeighborSchema = defineSchema("Neighbor", {
	{ id = 1, name = "peer_asn", kind = "uint32" },
	{ id = 2, name = "router", kind = "string" },
	{ id = 3, name = "latency_us", kind = "uint32" },
	{ id = 4, name = "established", kind = "bool" },
})

local PeerUpdateSchema = defineSchema("PeerUpdate", {
	{ id = 1, name = "asn", kind = "uint32" },
	{ id = 2, name = "router_id", kind = "string" },
	{ id = 3, name = "active", kind = "bool" },
	{ id = 4, name = "uptime_sec", kind = "uint64" },
	{ id = 5, name = "rssi_dbm", kind = "sint32" },
	{ id = 6, name = "cpu_load", kind = "float64" },
	{ id = 7, name = "tags", kind = "repeated", elementKind = "string" },
	{ id = 8, name = "prefixes", kind = "repeated", elementKind = "uint32" },
	{
		id = 9,
		name = "location",
		kind = "message",
		subSchema = function()
			return LocationSchema
		end,
	},
	{
		id = 10,
		name = "neighbors",
		kind = "repeated",
		elementKind = "message",
		subSchema = function()
			return NeighborSchema
		end,
	},
	{ id = 11, name = "sequence", kind = "uint64" },
})

local AllTypesSubMsgSchema = defineSchema("AllTypesSubMsg", {
	{ id = 1, name = "id", kind = "uint32" },
	{ id = 2, name = "label", kind = "string" },
	{ id = 3, name = "flag", kind = "bool" },
	{ id = 4, name = "score", kind = "sint64" },
})

local TestAllTypesSchema = defineSchema("TestAllTypes", {
	{ id = 1, name = "f1_uint32", kind = "uint32" },
	{ id = 2, name = "f2_uint64", kind = "uint64" },
	{ id = 3, name = "f3_sint32", kind = "sint32" },
	{ id = 4, name = "f4_sint64", kind = "sint64" },
	{ id = 5, name = "f5_bool", kind = "bool" },
	{ id = 6, name = "f6_string", kind = "string" },
	{ id = 7, name = "f7_bytes", kind = "bytes" },
	{
		id = 8,
		name = "f8_sub_msg",
		kind = "message",
		subSchema = function()
			return AllTypesSubMsgSchema
		end,
	},
	{ id = 9, name = "f9_string_arr", kind = "repeated", elementKind = "string" },
	{ id = 10, name = "f10_uint32_arr", kind = "repeated", elementKind = "uint32" },
	{
		id = 11,
		name = "f11_sub_msg_arr",
		kind = "repeated",
		elementKind = "message",
		subSchema = function()
			return AllTypesSubMsgSchema
		end,
	},
	{
		id = 12,
		name = "f12_map_str_uint",
		kind = "map",
		keyKind = "string",
		valueKind = "uint64",
	},
	{ id = 13, name = "f13_float32", kind = "float32" },
	{ id = 14, name = "f14_float64", kind = "float64" },
	{ id = 15, name = "f15_fixed32", kind = "fixed32" },
	{ id = 16, name = "f16_fixed64", kind = "fixed64" },
	{ id = 20, name = "f20_overflow_str", kind = "string" },
})

local TreeNodeSchema: OmniBuf.Schema
TreeNodeSchema = defineSchema("TreeNode", {
	{ id = 1, name = "id", kind = "uint32" },
	{ id = 2, name = "name", kind = "string" },
	{ id = 3, name = "weight", kind = "sint64" },
	{
		id = 4,
		name = "primary",
		kind = "message",
		subSchema = function()
			return TreeNodeSchema
		end,
	},
	{
		id = 5,
		name = "children",
		kind = "repeated",
		elementKind = "message",
		preserveEmpty = true,
		subSchema = function()
			return TreeNodeSchema
		end,
	},
	{
		id = 6,
		name = "branches",
		kind = "repeated",
		elementKind = "message",
		preserveEmpty = true,
		subSchema = function()
			return TreeNodeSchema
		end,
	},
	{
		id = 7,
		name = "labels",
		kind = "map",
		keyKind = "string",
		valueKind = "uint64",
		preserveEmpty = true,
	},
})

local NestedNICSchema = defineSchema("NestedNIC", {
	{ id = 1, name = "if_index", kind = "uint32" },
	{ id = 2, name = "mac", kind = "string" },
	{ id = 3, name = "ips", kind = "repeated", elementKind = "uint32" },
})

local NestedServerSchema = defineSchema("NestedServer", {
	{ id = 1, name = "server_id", kind = "uint32" },
	{ id = 2, name = "hostname", kind = "string" },
	{
		id = 3,
		name = "nics",
		kind = "repeated",
		elementKind = "message",
		subSchema = function()
			return NestedNICSchema
		end,
	},
})

local NestedRackSchema = defineSchema("NestedRack", {
	{ id = 1, name = "rack_id", kind = "uint32" },
	{ id = 2, name = "zone", kind = "string" },
	{
		id = 3,
		name = "servers",
		kind = "repeated",
		elementKind = "message",
		subSchema = function()
			return NestedServerSchema
		end,
	},
})

local NestedClusterSchema = defineSchema("NestedCluster", {
	{ id = 1, name = "cluster_name", kind = "string" },
	{
		id = 2,
		name = "racks",
		kind = "repeated",
		elementKind = "message",
		subSchema = function()
			return NestedRackSchema
		end,
	},
	{ id = 3, name = "epoch", kind = "uint64" },
})

local SCHEMAS: { [string]: OmniBuf.Schema } = {
	["omnibuf.bench.PeerUpdate"] = PeerUpdateSchema,
	["omnibuf.conformance.TestAllTypes"] = TestAllTypesSchema,
	["omnibuf.conformance.TreeNode"] = TreeNodeSchema,
	["omnibuf.conformance.NestedCluster"] = NestedClusterSchema,
}

local function processRequest(req: { [string]: any }): { [string]: any }
	local tier = (req.tier :: number?) or 0
	local payload: buffer = if typeof(req.omnibuf_payload) == "buffer"
		then req.omnibuf_payload
		else buffer.create(0)

	if tier == 4 then
		-- TIER_BLIND
		local outFmt = (req.requested_output_format :: number?) or 0
		if outFmt == 2 then
			local ok, result = pcall(function()
				return OmniBuf.decodeBlindJson(payload)
			end)
			if not ok then
				local errStr = tostring(result)
				if string.find(errStr, OmniBuf.ErrNonFiniteFloat, 1, true) ~= nil then
					return { json_payload = "{}" }
				end
				return { parse_error = errStr }
			end
			return { json_payload = result }
		end
		local ok, result = pcall(function()
			OmniBuf.decodeBlind(payload)
		end)
		if not ok then
			return { parse_error = tostring(result) }
		end
		return {}
	elseif tier == 3 then
		-- TIER_ANNOTATED_STRUCT
		local msgType = (req.message_type :: string?) or "omnibuf.conformance.TestAllTypes"
		local schema = SCHEMAS[msgType]
		if schema == nil then
			return { skipped = "unsupported message_type: " .. msgType }
		end
		local okDecode, decoded = pcall(function()
			return schema:decode(payload)
		end)
		if not okDecode then
			return { parse_error = tostring(decoded) }
		end
		local selfDescribing = req.self_describing == true
		local okEncode, encoded = pcall(function()
			return schema:encode(decoded, {
				selfDescribing = selfDescribing,
				deterministicMaps = true,
			})
		end)
		if not okEncode then
			return { serialize_error = tostring(encoded) }
		end
		return { omnibuf_payload = encoded }
	end

	return { skipped = "tier not implemented: " .. tostring(tier) }
end

function handleFrameHex(hexPayload: string)
	local reqBuf = wire.fromHex(hexPayload)
	local okReq, req = pcall(function()
		return ConformanceRequestSchema:decode(reqBuf)
	end)
	local resp: { [string]: any }
	if not okReq then
		resp = { runtime_error = "decode request failed: " .. tostring(req) }
	else
		resp = processRequest(req)
	end
	local respBuf = ConformanceResponseSchema:encode(resp)
	print("RESP:" .. wire.toHex(respBuf))
end

print("READY")
return handleFrameHex
