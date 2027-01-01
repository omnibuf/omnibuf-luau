--!strict
-- OmniBuf v1 Luau public entrypoint.

local blind = require("@self/blind")
local decoder = require("@self/decoder")
local encoder = require("@self/encoder")
local opaque = require("@self/opaque")
local robloxTypes = require("@self/roblox_types")
local structCodec = require("@self/struct")
local wire = require("@self/wire")

export type Int64 = wire.Int64
export type SchemaMeta = encoder.SchemaMeta
export type Encoder = encoder.Encoder
export type Decoder = decoder.Decoder
export type DecodeOptions = decoder.DecodeOptions
export type EncodeOptions = structCodec.EncodeOptions
export type FieldDef = structCodec.FieldDef
export type FieldKind = structCodec.FieldKind
export type Schema = structCodec.Schema
export type FieldPatch = opaque.FieldPatch
export type OpaqueView = opaque.OpaqueView

local OmniBuf = {
	WireType = wire.WireType,
	wire = wire,
	encoder = encoder,
	decoder = decoder,
	blind = blind,
	opaque = opaque,
	struct = structCodec,
	roblox = robloxTypes,

	-- Top-level convenience exports
	newEncoder = encoder.new,
	newDecoder = decoder.new,
	newOpaque = opaque.new,
	defineSchema = structCodec.defineSchema,
	decodeBlind = blind.decodeBlind,
	decodeBlindJson = blind.decodeBlindJson,
	ErrNonFiniteFloat = blind.ErrNonFiniteFloat,
	spliceFields = opaque.spliceFields,
	validatePacket = decoder.validatePacket,
	readField0SchemaMeta = decoder.readField0SchemaMeta,
	encodeForDataStore = structCodec.encodeForDataStore,
	decodeFromDataStore = structCodec.decodeFromDataStore,
	encodeForRemote = structCodec.encodeForRemote,
	decodeFromRemote = structCodec.decodeFromRemote,
	u64 = wire.u64,
	i64 = wire.i64,
	u64FromNumber = wire.u64FromNumber,
	i64FromNumber = wire.i64FromNumber,
	u64FromDecimal = wire.u64FromDecimal,
	i64FromDecimal = wire.i64FromDecimal,
	u64ToDecimal = wire.u64ToDecimal,
	i64ToDecimal = wire.i64ToDecimal,
}

return OmniBuf
