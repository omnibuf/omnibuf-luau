--!strict
-- Roblox math and UI datatype adapters (Vector2, Vector3, CFrame, Color3, UDim2)
-- with pure-Luau mock fallbacks for headless CLI and Lune testing.

local decoder = require("./decoder")
local encoder = require("./encoder")
local wire = require("./wire")

local WireType = wire.WireType

export type Vector2Like = {
	X: number,
	Y: number,
}

export type Vector3Like = {
	X: number,
	Y: number,
	Z: number,
}

export type CFrameLike = {
	GetComponents: (
		self: CFrameLike
	) -> (
		number,
		number,
		number,
		number,
		number,
		number,
		number,
		number,
		number,
		number,
		number,
		number
	),
}

export type Color3Like = {
	R: number,
	G: number,
	B: number,
}

export type UDimLike = {
	Scale: number,
	Offset: number,
}

export type UDim2Like = {
	X: UDimLike,
	Y: UDimLike,
}

-- Pure-Luau mock fallback constructors when running outside Roblox Studio/Engine

local MockVector2 = {}
MockVector2.__index = MockVector2

function MockVector2.new(x: number?, y: number?): Vector2Like
	return setmetatable({ X = x or 0, Y = y or 0 }, MockVector2) :: any
end

local MockVector3 = {}
MockVector3.__index = MockVector3

function MockVector3.new(x: number?, y: number?, z: number?): Vector3Like
	return setmetatable({ X = x or 0, Y = y or 0, Z = z or 0 }, MockVector3) :: any
end

local MockCFrame = {}
MockCFrame.__index = MockCFrame

function MockCFrame.new(
	x: number?,
	y: number?,
	z: number?,
	r00: number?,
	r01: number?,
	r02: number?,
	r10: number?,
	r11: number?,
	r12: number?,
	r20: number?,
	r21: number?,
	r22: number?
): CFrameLike
	local self = {
		_c = {
			x or 0,
			y or 0,
			z or 0,
			if r00 ~= nil then r00 else 1,
			r01 or 0,
			r02 or 0,
			r10 or 0,
			if r11 ~= nil then r11 else 1,
			r12 or 0,
			r20 or 0,
			r21 or 0,
			if r22 ~= nil then r22 else 1,
		},
	}
	return setmetatable(self, MockCFrame) :: any
end

function MockCFrame.GetComponents(self: any): (
	number,
	number,
	number,
	number,
	number,
	number,
	number,
	number,
	number,
	number,
	number,
	number
)
	local c = self._c
	return c[1], c[2], c[3], c[4], c[5], c[6], c[7], c[8], c[9], c[10], c[11], c[12]
end

local MockColor3 = {}
MockColor3.__index = MockColor3

function MockColor3.new(r: number?, g: number?, b: number?): Color3Like
	return setmetatable({ R = r or 0, G = g or 0, B = b or 0 }, MockColor3) :: any
end

local MockUDim = {}
MockUDim.__index = MockUDim

function MockUDim.new(scale: number?, offset: number?): UDimLike
	return setmetatable({ Scale = scale or 0, Offset = offset or 0 }, MockUDim) :: any
end

local MockUDim2 = {}
MockUDim2.__index = MockUDim2

function MockUDim2.new(
	xScale: number?,
	xOffset: number?,
	yScale: number?,
	yOffset: number?
): UDim2Like
	return setmetatable({
		X = MockUDim.new(xScale, xOffset),
		Y = MockUDim.new(yScale, yOffset),
	}, MockUDim2) :: any
end

-- Resolve host Roblox globals if present, otherwise use pure-Luau mocks
local env: any = _G
local Vector2Ctor: any = if env.Vector2 ~= nil then env.Vector2 else MockVector2
local Vector3Ctor: any = if env.Vector3 ~= nil then env.Vector3 else MockVector3
local CFrameCtor: any = if env.CFrame ~= nil then env.CFrame else MockCFrame
local Color3Ctor: any = if env.Color3 ~= nil then env.Color3 else MockColor3
local UDim2Ctor: any = if env.UDim2 ~= nil then env.UDim2 else MockUDim2

local robloxTypes = {}

robloxTypes.MockVector2 = MockVector2
robloxTypes.MockVector3 = MockVector3
robloxTypes.MockCFrame = MockCFrame
robloxTypes.MockColor3 = MockColor3
robloxTypes.MockUDim2 = MockUDim2

-- Vector2: field 1 = x (f32), field 2 = y (f32)

function robloxTypes.encodeVector2Into(enc: encoder.Encoder, v: Vector2Like)
	if v.X ~= 0 then
		enc:writeTag(1, WireType.Float32)
		enc:writeFloat32(v.X)
	end
	if v.Y ~= 0 then
		enc:writeTag(2, WireType.Float32)
		enc:writeFloat32(v.Y)
	end
end

function robloxTypes.encodeVector2(v: Vector2Like): buffer
	local enc = encoder.new(16)
	robloxTypes.encodeVector2Into(enc, v)
	return enc:toBuffer()
end

function robloxTypes.decodeVector2(buf: buffer): Vector2Like
	local r = decoder.new(buf)
	local budget = decoder.newBudget()
	local x = 0
	local y = 0
	while r:hasMore() do
		local fnum, wt = r:readTag()
		if fnum == 1 and wt == WireType.Float32 then
			x = r:readFloat32()
		elseif fnum == 2 and wt == WireType.Float32 then
			y = r:readFloat32()
		elseif fnum == 0 then
			decoder.decodeSchemaMetaSubMsg(r, 0, WireType.MaxNestingDepth, budget)
		else
			decoder.skipAndValidateValue(r, wt, 0, WireType.MaxNestingDepth, false, true, budget)
		end
	end
	return Vector2Ctor.new(x, y)
end

-- Vector3: field 1 = x (f32), field 2 = y (f32), field 3 = z (f32)

function robloxTypes.encodeVector3Into(enc: encoder.Encoder, v: Vector3Like)
	if v.X ~= 0 then
		enc:writeTag(1, WireType.Float32)
		enc:writeFloat32(v.X)
	end
	if v.Y ~= 0 then
		enc:writeTag(2, WireType.Float32)
		enc:writeFloat32(v.Y)
	end
	if v.Z ~= 0 then
		enc:writeTag(3, WireType.Float32)
		enc:writeFloat32(v.Z)
	end
end

function robloxTypes.encodeVector3(v: Vector3Like): buffer
	local enc = encoder.new(24)
	robloxTypes.encodeVector3Into(enc, v)
	return enc:toBuffer()
end

function robloxTypes.decodeVector3(buf: buffer): Vector3Like
	local r = decoder.new(buf)
	local budget = decoder.newBudget()
	local x = 0
	local y = 0
	local z = 0
	while r:hasMore() do
		local fnum, wt = r:readTag()
		if fnum == 1 and wt == WireType.Float32 then
			x = r:readFloat32()
		elseif fnum == 2 and wt == WireType.Float32 then
			y = r:readFloat32()
		elseif fnum == 3 and wt == WireType.Float32 then
			z = r:readFloat32()
		elseif fnum == 0 then
			decoder.decodeSchemaMetaSubMsg(r, 0, WireType.MaxNestingDepth, budget)
		else
			decoder.skipAndValidateValue(r, wt, 0, WireType.MaxNestingDepth, false, true, budget)
		end
	end
	return Vector3Ctor.new(x, y, z)
end

-- CFrame: field 1 = packed WireArray(Float32) of 12 components (x,y,z, r00..r22)

function robloxTypes.encodeCFrameInto(enc: encoder.Encoder, cf: CFrameLike)
	local x, y, z, r00, r01, r02, r10, r11, r12, r20, r21, r22 = cf:GetComponents()
	enc:writeTag(1, WireType.Array)
	local slot = enc:reserveLen2()
	enc:writeByte(WireType.Float32)
	enc:writeVarint(12)
	enc:writeFloat32(x)
	enc:writeFloat32(y)
	enc:writeFloat32(z)
	enc:writeFloat32(r00)
	enc:writeFloat32(r01)
	enc:writeFloat32(r02)
	enc:writeFloat32(r10)
	enc:writeFloat32(r11)
	enc:writeFloat32(r12)
	enc:writeFloat32(r20)
	enc:writeFloat32(r21)
	enc:writeFloat32(r22)
	enc:patchLen2(slot)
end

function robloxTypes.encodeCFrame(cf: CFrameLike): buffer
	local enc = encoder.new(64)
	robloxTypes.encodeCFrameInto(enc, cf)
	return enc:toBuffer()
end

function robloxTypes.decodeCFrame(buf: buffer): CFrameLike
	local r = decoder.new(buf)
	local budget = decoder.newBudget()
	local c = { 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1 }
	while r:hasMore() do
		local fnum, wt = r:readTag()
		if fnum == 1 and wt == WireType.Array then
			local len = r:readCheckedLength()
			local bodyEnd = r.pos + len
			local body = r:subReader(r.pos, bodyEnd)
			local elemWt, count = body:readArrayHeader(12)
			if elemWt ~= WireType.Float32 or count ~= 12 then
				error("CFrame expects 12 Float32 components")
			end
			for i = 1, 12 do
				c[i] = body:readFloat32()
			end
			r.pos = bodyEnd
		elseif fnum == 0 then
			decoder.decodeSchemaMetaSubMsg(r, 0, WireType.MaxNestingDepth, budget)
		else
			decoder.skipAndValidateValue(r, wt, 0, WireType.MaxNestingDepth, false, true, budget)
		end
	end
	return CFrameCtor.new(c[1], c[2], c[3], c[4], c[5], c[6], c[7], c[8], c[9], c[10], c[11], c[12])
end

-- Color3: field 1 = r (f32), field 2 = g (f32), field 3 = b (f32)

function robloxTypes.encodeColor3Into(enc: encoder.Encoder, c: Color3Like)
	if c.R ~= 0 then
		enc:writeTag(1, WireType.Float32)
		enc:writeFloat32(c.R)
	end
	if c.G ~= 0 then
		enc:writeTag(2, WireType.Float32)
		enc:writeFloat32(c.G)
	end
	if c.B ~= 0 then
		enc:writeTag(3, WireType.Float32)
		enc:writeFloat32(c.B)
	end
end

function robloxTypes.encodeColor3(c: Color3Like): buffer
	local enc = encoder.new(24)
	robloxTypes.encodeColor3Into(enc, c)
	return enc:toBuffer()
end

function robloxTypes.decodeColor3(buf: buffer): Color3Like
	local r = decoder.new(buf)
	local budget = decoder.newBudget()
	local cr = 0
	local cg = 0
	local cb = 0
	while r:hasMore() do
		local fnum, wt = r:readTag()
		if fnum == 1 and wt == WireType.Float32 then
			cr = r:readFloat32()
		elseif fnum == 2 and wt == WireType.Float32 then
			cg = r:readFloat32()
		elseif fnum == 3 and wt == WireType.Float32 then
			cb = r:readFloat32()
		elseif fnum == 0 then
			decoder.decodeSchemaMetaSubMsg(r, 0, WireType.MaxNestingDepth, budget)
		else
			decoder.skipAndValidateValue(r, wt, 0, WireType.MaxNestingDepth, false, true, budget)
		end
	end
	return Color3Ctor.new(cr, cg, cb)
end

-- UDim2: field 1 = xScale (f32), field 2 = xOffset (sint32), field 3 = yScale (f32), field 4 = yOffset (sint32)

function robloxTypes.encodeUDim2Into(enc: encoder.Encoder, u: UDim2Like)
	if u.X.Scale ~= 0 then
		enc:writeTag(1, WireType.Float32)
		enc:writeFloat32(u.X.Scale)
	end
	if u.X.Offset ~= 0 then
		enc:writeTag(2, WireType.Sint)
		enc:writeSint32(u.X.Offset)
	end
	if u.Y.Scale ~= 0 then
		enc:writeTag(3, WireType.Float32)
		enc:writeFloat32(u.Y.Scale)
	end
	if u.Y.Offset ~= 0 then
		enc:writeTag(4, WireType.Sint)
		enc:writeSint32(u.Y.Offset)
	end
end

function robloxTypes.encodeUDim2(u: UDim2Like): buffer
	local enc = encoder.new(24)
	robloxTypes.encodeUDim2Into(enc, u)
	return enc:toBuffer()
end

function robloxTypes.decodeUDim2(buf: buffer): UDim2Like
	local r = decoder.new(buf)
	local budget = decoder.newBudget()
	local xs = 0
	local xo = 0
	local ys = 0
	local yo = 0
	while r:hasMore() do
		local fnum, wt = r:readTag()
		if fnum == 1 and wt == WireType.Float32 then
			xs = r:readFloat32()
		elseif fnum == 2 and wt == WireType.Sint then
			xo = r:readSint32()
		elseif fnum == 3 and wt == WireType.Float32 then
			ys = r:readFloat32()
		elseif fnum == 4 and wt == WireType.Sint then
			yo = r:readSint32()
		elseif fnum == 0 then
			decoder.decodeSchemaMetaSubMsg(r, 0, WireType.MaxNestingDepth, budget)
		else
			decoder.skipAndValidateValue(r, wt, 0, WireType.MaxNestingDepth, false, true, budget)
		end
	end
	return UDim2Ctor.new(xs, xo, ys, yo)
end

return robloxTypes
