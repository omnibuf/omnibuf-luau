--!strict
--!native
--!optimize 2
-- Lazy O(fields) header-hop Opaque views and zero-copy in-place field splicing.

local decoder = require("./decoder")
local encoder = require("./encoder")
local wire = require("./wire")

local WireType = wire.WireType

export type Int64 = wire.Int64

export type FieldSlice = {
	valStart: number,
	valEnd: number,
	wireType: number,
}

export type FieldPatch = {
	fieldNumber: number,
	encodedField: buffer?,
}

-- Patch kind tags for zero-allocation single-field fast path:
-- 0 = none, 1 = uint number, 2 = string, 3 = child OpaqueView, 4 = raw buffer, 5 = delete
export type OpaqueView = {
	rawBuffer: buffer,
	_offset: number,
	_endPos: number,
	_singleField: number?,
	_singleKind: number,
	_singleNum: number,
	_singleStr: string,
	_singleBuf: buffer?,
	_singleChild: OpaqueView?,
	_dirty: { [number]: any }?,
	estimatedSize: (self: OpaqueView) -> number,
	getUint32: (self: OpaqueView, fieldNumber: number, defaultVal: number?) -> number,
	getUintNumber: (self: OpaqueView, fieldNumber: number, defaultVal: number?) -> number,
	getUint64: (self: OpaqueView, fieldNumber: number) -> Int64,
	getSint32: (self: OpaqueView, fieldNumber: number, defaultVal: number?) -> number,
	getSint64: (self: OpaqueView, fieldNumber: number) -> Int64,
	getBool: (self: OpaqueView, fieldNumber: number, defaultVal: boolean?) -> boolean,
	getFloat32: (self: OpaqueView, fieldNumber: number, defaultVal: number?) -> number,
	getFloat64: (self: OpaqueView, fieldNumber: number, defaultVal: number?) -> number,
	getString: (self: OpaqueView, fieldNumber: number, defaultVal: string?) -> string,
	getBytes: (self: OpaqueView, fieldNumber: number) -> buffer,
	getSubMsg: (self: OpaqueView, fieldNumber: number) -> OpaqueView?,
	setPatch: (self: OpaqueView, fieldNumber: number, encodedField: buffer?) -> (),
	deleteField: (self: OpaqueView, fieldNumber: number) -> (),
	setUint32: (self: OpaqueView, fieldNumber: number, value: number) -> (),
	setUintNumber: (self: OpaqueView, fieldNumber: number, value: number) -> (),
	setUint64: (self: OpaqueView, fieldNumber: number, value: number | Int64) -> (),
	setSint32: (self: OpaqueView, fieldNumber: number, value: number) -> (),
	setSint64: (self: OpaqueView, fieldNumber: number, value: number | Int64) -> (),
	setBool: (self: OpaqueView, fieldNumber: number, value: boolean) -> (),
	setFloat32: (self: OpaqueView, fieldNumber: number, value: number) -> (),
	setFloat64: (self: OpaqueView, fieldNumber: number, value: number) -> (),
	setString: (self: OpaqueView, fieldNumber: number, value: string) -> (),
	setBytes: (self: OpaqueView, fieldNumber: number, value: buffer) -> (),
	setSubMsg: (self: OpaqueView, fieldNumber: number, child: OpaqueView) -> (),
	hasDirty: (self: OpaqueView) -> boolean,
	clearPatches: (self: OpaqueView) -> (),
	marshal: (self: OpaqueView, validate: boolean?) -> buffer,
	marshalInto: (self: OpaqueView, enc: encoder.Encoder, validate: boolean?) -> (),
}

-- Zero-allocation inline varint and value skip helpers for O(fields) header hopping

local function readVarintInline(buf: buffer, pos: number, endPos: number): (number, number, number)
	if pos >= endPos then
		error("unexpected EOF reading prefix-varint")
	end
	local b0 = buffer.readu8(buf, pos)
	if bit32.btest(b0, 1) then
		return bit32.rshift(b0, 1), 0, pos + 1
	elseif bit32.btest(b0, 2) then
		if pos + 2 > endPos then
			error("truncated 2-byte prefix-varint")
		end
		return bit32.rshift(buffer.readu16(buf, pos), 2), 0, pos + 2
	elseif bit32.btest(b0, 4) then
		if pos + 4 > endPos then
			error("truncated 4-byte prefix-varint")
		end
		return bit32.rshift(buffer.readu32(buf, pos), 3), 0, pos + 4
	elseif b0 == 0 then
		if pos + 9 > endPos then
			error("truncated 9-byte prefix-varint")
		end
		return buffer.readu32(buf, pos + 1), buffer.readu32(buf, pos + 5), pos + 9
	end
	error(string.format("reserved prefix-varint first byte 0x%02x", b0))
end

local function skipValueInline(buf: buffer, pos: number, endPos: number, wt: number): number
	if wt == WireType.Uint or wt == WireType.Sint then
		if pos >= endPos then
			error("unexpected EOF reading prefix-varint")
		end
		local b0 = buffer.readu8(buf, pos)
		if bit32.btest(b0, 1) then
			return pos + 1
		elseif bit32.btest(b0, 2) then
			if pos + 2 > endPos then
				error("truncated 2-byte prefix-varint")
			end
			return pos + 2
		elseif bit32.btest(b0, 4) then
			if pos + 4 > endPos then
				error("truncated 4-byte prefix-varint")
			end
			return pos + 4
		elseif b0 == 0 then
			if pos + 9 > endPos then
				error("truncated 9-byte prefix-varint")
			end
			return pos + 9
		end
		error(string.format("reserved prefix-varint first byte 0x%02x", b0))
	elseif wt == WireType.BoolFalse or wt == WireType.BoolTrue then
		return pos
	elseif wt == WireType.Fixed32 or wt == WireType.Sfixed32 or wt == WireType.Float32 then
		if pos + 4 > endPos then
			error("truncated 4-byte fixed value")
		end
		return pos + 4
	elseif wt == WireType.Fixed64 or wt == WireType.Sfixed64 or wt == WireType.Float64 then
		if pos + 8 > endPos then
			error("truncated 8-byte fixed value")
		end
		return pos + 8
	elseif
		wt == WireType.String
		or wt == WireType.Bytes
		or wt == WireType.SubMsg
		or wt == WireType.Array
		or wt == WireType.Map
	then
		if pos >= endPos then
			error("unexpected EOF reading length")
		end
		local b0 = buffer.readu8(buf, pos)
		local len: number
		local nextPos: number
		if bit32.btest(b0, 1) then
			len = bit32.rshift(b0, 1)
			nextPos = pos + 1
		elseif bit32.btest(b0, 2) then
			if pos + 2 > endPos then
				error("truncated 2-byte length")
			end
			len = bit32.rshift(buffer.readu16(buf, pos), 2)
			nextPos = pos + 2
		elseif bit32.btest(b0, 4) then
			if pos + 4 > endPos then
				error("truncated 4-byte length")
			end
			len = bit32.rshift(buffer.readu32(buf, pos), 3)
			nextPos = pos + 4
		else
			local lenLo, lenHi, np = readVarintInline(buf, pos, endPos)
			if lenHi ~= 0 then
				error("length prefix exceeds remaining container bounds")
			end
			len = lenLo
			nextPos = np
		end
		if len > endPos - nextPos then
			error("length prefix exceeds remaining container bounds")
		end
		return nextPos + len
	elseif wt == WireType.Extended then
		local lenLo, lenHi, nextPos = readVarintInline(buf, pos, endPos)
		if lenHi ~= 0 or lenLo < 1 or lenLo > endPos - nextPos then
			error("WireExtended requires valid ByteLen >= 1")
		end
		return nextPos + lenLo
	end
	error("unknown wire type: " .. tostring(wt))
end

local function readTagInline(buf: buffer, pos: number, endPos: number): (number, number, number)
	if pos >= endPos then
		error("unexpected EOF reading tag")
	end
	local b0 = buffer.readu8(buf, pos)
	if bit32.btest(b0, 1) then
		local tag = bit32.rshift(b0, 1)
		local fnum = bit32.rshift(tag, 4)
		local wt = bit32.band(tag, 0x0F)
		if fnum == 0 and wt ~= WireType.SubMsg then
			error("Field #0 must use WireSubMsg (12)")
		end
		return fnum, wt, pos + 1
	elseif bit32.btest(b0, 2) then
		if pos + 2 > endPos then
			error("truncated 2-byte tag")
		end
		local tag = bit32.rshift(buffer.readu16(buf, pos), 2)
		local fnum = bit32.rshift(tag, 4)
		local wt = bit32.band(tag, 0x0F)
		if fnum == 0 and wt ~= WireType.SubMsg then
			error("Field #0 must use WireSubMsg (12)")
		end
		return fnum, wt, pos + 2
	end
	local lo, hi, nextPos = readVarintInline(buf, pos, endPos)
	if hi > 1 then
		error("field tag out of valid range")
	end
	local fnum = bit32.bor(bit32.rshift(lo, 4), bit32.lshift(hi, 28))
	local wt = bit32.band(lo, 0x0F)
	if fnum == 0 and wt ~= WireType.SubMsg then
		error("Field #0 must use WireSubMsg (12)")
	end
	return fnum, wt, nextPos
end

local function findLastFieldInSlice(
	src: buffer,
	startOffset: number,
	endOffset: number,
	targetFieldNumber: number
): (number?, number?, number?)
	local pos = startOffset
	local foundStart: number? = nil
	local foundEnd: number? = nil
	local foundWt: number? = nil
	while pos < endOffset do
		local fnum, wt, valStart = readTagInline(src, pos, endOffset)
		local valEnd = skipValueInline(src, valStart, endOffset, wt)
		if fnum == targetFieldNumber then
			foundStart = valStart
			foundEnd = valEnd
			foundWt = wt
		end
		pos = valEnd
	end
	return foundStart, foundEnd, foundWt
end

local function findLastField(src: buffer, targetFieldNumber: number): (number?, number?, number?)
	return findLastFieldInSlice(src, 0, buffer.len(src), targetFieldNumber)
end

local function findAllFields(src: buffer, targetFieldNumber: number): { FieldSlice }
	local pos = 0
	local endOffset = buffer.len(src)
	local found: { FieldSlice } = {}
	while pos < endOffset do
		local fnum, wt, valStart = readTagInline(src, pos, endOffset)
		local valEnd = skipValueInline(src, valStart, endOffset, wt)
		if fnum == targetFieldNumber then
			table.insert(found, {
				valStart = valStart,
				valEnd = valEnd,
				wireType = wt,
			})
		end
		pos = valEnd
	end
	return found
end

local function findLastFieldWithWireType(
	src: buffer,
	startOffset: number,
	endOffset: number,
	targetFieldNumber: number,
	expectedWt: number
): (number?, number?)
	local pos = startOffset
	local foundStart: number? = nil
	local foundEnd: number? = nil
	while pos < endOffset do
		local b0 = buffer.readu8(src, pos)
		local fnum: number
		local wt: number
		local valStart: number
		if bit32.btest(b0, 1) then
			local tag = bit32.rshift(b0, 1)
			fnum = bit32.rshift(tag, 4)
			wt = bit32.band(tag, 0x0F)
			valStart = pos + 1
			if fnum == 0 and wt ~= WireType.SubMsg then
				error("Field #0 must use WireSubMsg (12)")
			end
		elseif bit32.btest(b0, 2) then
			if pos + 2 > endOffset then
				error("truncated 2-byte tag")
			end
			local tag = bit32.rshift(buffer.readu16(src, pos), 2)
			fnum = bit32.rshift(tag, 4)
			wt = bit32.band(tag, 0x0F)
			valStart = pos + 2
			if fnum == 0 and wt ~= WireType.SubMsg then
				error("Field #0 must use WireSubMsg (12)")
			end
		else
			fnum, wt, valStart = readTagInline(src, pos, endOffset)
		end

		local valEnd: number
		if wt <= 1 then
			-- WireUint / WireSint
			if valStart >= endOffset then
				error("unexpected EOF reading prefix-varint")
			end
			local vb = buffer.readu8(src, valStart)
			if bit32.btest(vb, 1) then
				valEnd = valStart + 1
			elseif bit32.btest(vb, 2) then
				valEnd = valStart + 2
			elseif bit32.btest(vb, 4) then
				valEnd = valStart + 4
			elseif vb == 0 then
				valEnd = valStart + 9
			else
				error(string.format("reserved prefix-varint first byte 0x%02x", vb))
			end
			if valEnd > endOffset then
				error("truncated prefix-varint")
			end
		elseif wt <= 3 then
			-- WireBoolFalse / WireBoolTrue
			valEnd = valStart
		elseif wt >= 10 and wt <= 14 then
			-- Length-prefixed (String, Bytes, SubMsg, Array, Map)
			if valStart >= endOffset then
				error("unexpected EOF reading length")
			end
			local lb = buffer.readu8(src, valStart)
			if bit32.btest(lb, 1) then
				valEnd = valStart + 1 + bit32.rshift(lb, 1)
			elseif bit32.btest(lb, 2) then
				if valStart + 2 > endOffset then
					error("truncated 2-byte length")
				end
				valEnd = valStart + 2 + bit32.rshift(buffer.readu16(src, valStart), 2)
			elseif bit32.btest(lb, 4) then
				if valStart + 4 > endOffset then
					error("truncated 4-byte length")
				end
				valEnd = valStart + 4 + bit32.rshift(buffer.readu32(src, valStart), 3)
			else
				valEnd = skipValueInline(src, valStart, endOffset, wt)
			end
			if valEnd > endOffset then
				error("length prefix exceeds remaining container bounds")
			end
		elseif wt == 4 or wt == 6 or wt == 8 then
			valEnd = valStart + 4
			if valEnd > endOffset then
				error("truncated 4-byte fixed value")
			end
		elseif wt == 5 or wt == 7 or wt == 9 then
			valEnd = valStart + 8
			if valEnd > endOffset then
				error("truncated 8-byte fixed value")
			end
		else
			valEnd = skipValueInline(src, valStart, endOffset, wt)
		end

		if fnum == targetFieldNumber and wt == expectedWt then
			foundStart = valStart
			foundEnd = valEnd
		end
		pos = valEnd
	end
	return foundStart, foundEnd
end

local function findLastBoolField(
	src: buffer,
	startOffset: number,
	endOffset: number,
	targetFieldNumber: number
): number?
	local pos = startOffset
	local foundWt: number? = nil
	while pos < endOffset do
		local fnum, wt, valStart = readTagInline(src, pos, endOffset)
		pos = skipValueInline(src, valStart, endOffset, wt)
		if fnum == targetFieldNumber and (wt == WireType.BoolFalse or wt == WireType.BoolTrue) then
			foundWt = wt
		end
	end
	return foundWt
end

-- Zero-allocation helper to read a nested submessage string in two hops
local function readSubMsgString(
	src: buffer,
	outerField: number,
	innerField: number,
	defaultVal: string?
): string
	local valStart, valEnd =
		findLastFieldWithWireType(src, 0, buffer.len(src), outerField, WireType.SubMsg)
	if valStart == nil or valEnd == nil then
		return defaultVal or ""
	end
	local lenLo, lenHi, bodyStart = readVarintInline(src, valStart, valEnd)
	if lenHi ~= 0 or lenLo > valEnd - bodyStart then
		error("submsg length out of bounds")
	end
	local sStart, sEnd =
		findLastFieldWithWireType(src, bodyStart, bodyStart + lenLo, innerField, WireType.String)
	if sStart == nil or sEnd == nil then
		return defaultVal or ""
	end
	local strLen, strHi, strStart = readVarintInline(src, sStart, sEnd)
	if strHi ~= 0 or strLen > sEnd - strStart then
		error("string length out of bounds")
	end
	if strLen == 0 then
		return ""
	end
	if not wire.isValidUtf8Buffer(src, strStart, strLen) then
		error("invalid UTF-8 string")
	end
	return buffer.readstring(src, strStart, strLen)
end

local estimatedSizeInternal: (self: OpaqueView, depth: number, visiting: { [OpaqueView]: boolean }) -> number

local marshalIntoInternal: (
	self: OpaqueView,
	enc: encoder.Encoder,
	doValidate: boolean,
	depth: number,
	visiting: { [OpaqueView]: boolean }
) -> ()

local function emitPatchEntry(
	enc: encoder.Encoder,
	fieldNumber: number,
	entry: any,
	depth: number,
	visiting: { [OpaqueView]: boolean },
	doValidate: boolean
)
	if entry == false then
		return
	elseif typeof(entry) == "buffer" then
		if buffer.len(entry) > 0 then
			enc:writeRawBuffer(entry)
		end
	elseif type(entry) == "table" then
		local kind = entry._pkind
		if kind == 1 then
			enc:writeTag(fieldNumber, WireType.Uint)
			enc:writeVarint(entry.num)
		elseif kind == 2 then
			enc:writeTag(fieldNumber, WireType.String)
			enc:writeString(entry.str)
		elseif kind == 3 then
			local child = entry.child :: OpaqueView
			enc:writeTag(fieldNumber, WireType.SubMsg)
			local handle = enc:reserveLenAuto(estimatedSizeInternal(child, depth + 1, visiting))
			marshalIntoInternal(child, enc, doValidate, depth + 1, visiting)
			enc:patchLenAuto(handle)
		end
	end
end

local function emitSinglePatch(
	enc: encoder.Encoder,
	fieldNumber: number,
	kind: number,
	numVal: number,
	strVal: string,
	bufVal: buffer?,
	childVal: OpaqueView?,
	depth: number,
	visiting: { [OpaqueView]: boolean },
	doValidate: boolean
)
	if kind == 1 then
		enc:writeTag(fieldNumber, WireType.Uint)
		enc:writeVarint(numVal)
	elseif kind == 2 then
		enc:writeTag(fieldNumber, WireType.String)
		enc:writeString(strVal)
	elseif kind == 3 and childVal ~= nil then
		enc:writeTag(fieldNumber, WireType.SubMsg)
		local handle = enc:reserveLenAuto(estimatedSizeInternal(childVal, depth + 1, visiting))
		marshalIntoInternal(childVal, enc, doValidate, depth + 1, visiting)
		enc:patchLenAuto(handle)
	elseif kind == 4 and bufVal ~= nil then
		if buffer.len(bufVal) > 0 then
			enc:writeRawBuffer(bufVal)
		end
	end
end

local function spliceSingleIntoEncoder(
	src: buffer,
	startOffset: number,
	endOffset: number,
	targetField: number,
	kind: number,
	numVal: number,
	strVal: string,
	bufVal: buffer?,
	childVal: OpaqueView?,
	enc: encoder.Encoder,
	validate: boolean,
	depth: number,
	visiting: { [OpaqueView]: boolean }
)
	if validate then
		if startOffset == 0 and endOffset == buffer.len(src) then
			decoder.validatePacket(src)
		else
			local slice = buffer.create(endOffset - startOffset)
			buffer.copy(slice, 0, src, startOffset, endOffset - startOffset)
			decoder.validatePacket(slice)
		end
	end

	local pos = startOffset
	local copyStart = startOffset
	local emitted = false

	while pos < endOffset do
		local fieldStart = pos
		local b0 = buffer.readu8(src, pos)
		local fnum: number
		local wt: number
		local valStart: number
		if bit32.btest(b0, 1) then
			local tag = bit32.rshift(b0, 1)
			fnum = bit32.rshift(tag, 4)
			wt = bit32.band(tag, 0x0F)
			valStart = pos + 1
			if fnum == 0 and wt ~= WireType.SubMsg then
				error("Field #0 must use WireSubMsg (12)")
			end
		elseif bit32.btest(b0, 2) then
			if pos + 2 > endOffset then
				error("truncated 2-byte tag")
			end
			local tag = bit32.rshift(buffer.readu16(src, pos), 2)
			fnum = bit32.rshift(tag, 4)
			wt = bit32.band(tag, 0x0F)
			valStart = pos + 2
			if fnum == 0 and wt ~= WireType.SubMsg then
				error("Field #0 must use WireSubMsg (12)")
			end
		else
			fnum, wt, valStart = readTagInline(src, pos, endOffset)
		end

		local fieldEnd: number
		if wt <= 1 then
			if valStart >= endOffset then
				error("unexpected EOF reading prefix-varint")
			end
			local vb = buffer.readu8(src, valStart)
			if bit32.btest(vb, 1) then
				fieldEnd = valStart + 1
			elseif bit32.btest(vb, 2) then
				fieldEnd = valStart + 2
			elseif bit32.btest(vb, 4) then
				fieldEnd = valStart + 4
			elseif vb == 0 then
				fieldEnd = valStart + 9
			else
				error(string.format("reserved prefix-varint first byte 0x%02x", vb))
			end
			if fieldEnd > endOffset then
				error("truncated prefix-varint")
			end
		elseif wt <= 3 then
			fieldEnd = valStart
		elseif wt >= 10 and wt <= 14 then
			if valStart >= endOffset then
				error("unexpected EOF reading length")
			end
			local lb = buffer.readu8(src, valStart)
			if bit32.btest(lb, 1) then
				fieldEnd = valStart + 1 + bit32.rshift(lb, 1)
			elseif bit32.btest(lb, 2) then
				if valStart + 2 > endOffset then
					error("truncated 2-byte length")
				end
				fieldEnd = valStart + 2 + bit32.rshift(buffer.readu16(src, valStart), 2)
			elseif bit32.btest(lb, 4) then
				if valStart + 4 > endOffset then
					error("truncated 4-byte length")
				end
				fieldEnd = valStart + 4 + bit32.rshift(buffer.readu32(src, valStart), 3)
			else
				fieldEnd = skipValueInline(src, valStart, endOffset, wt)
			end
			if fieldEnd > endOffset then
				error("length prefix exceeds remaining container bounds")
			end
		elseif wt == 4 or wt == 6 or wt == 8 then
			fieldEnd = valStart + 4
			if fieldEnd > endOffset then
				error("truncated 4-byte fixed value")
			end
		elseif wt == 5 or wt == 7 or wt == 9 then
			fieldEnd = valStart + 8
			if fieldEnd > endOffset then
				error("truncated 8-byte fixed value")
			end
		else
			fieldEnd = skipValueInline(src, valStart, endOffset, wt)
		end

		if fnum == targetField then
			if fieldStart > copyStart then
				enc:writeRawBuffer(src, copyStart, fieldStart - copyStart)
			end
			if not emitted then
				emitted = true
				emitSinglePatch(
					enc,
					targetField,
					kind,
					numVal,
					strVal,
					bufVal,
					childVal,
					depth,
					visiting,
					validate
				)
			end
			copyStart = fieldEnd
		end
		pos = fieldEnd
	end

	if endOffset > copyStart then
		enc:writeRawBuffer(src, copyStart, endOffset - copyStart)
	end
	if not emitted then
		emitSinglePatch(
			enc,
			targetField,
			kind,
			numVal,
			strVal,
			bufVal,
			childVal,
			depth,
			visiting,
			validate
		)
	end
end

local function spliceIntoEncoder(
	src: buffer,
	startOffset: number,
	endOffset: number,
	patchMap: { [number]: any },
	enc: encoder.Encoder,
	validate: boolean,
	depth: number,
	visiting: { [OpaqueView]: boolean }
)
	if validate then
		if startOffset == 0 and endOffset == buffer.len(src) then
			decoder.validatePacket(src)
		else
			local slice = buffer.create(endOffset - startOffset)
			buffer.copy(slice, 0, src, startOffset, endOffset - startOffset)
			decoder.validatePacket(slice)
		end
	end

	local hasPatches = false
	for _ in pairs(patchMap) do
		hasPatches = true
		break
	end
	if not hasPatches then
		if not validate then
			local pos = startOffset
			while pos < endOffset do
				local _, wt, valStart = readTagInline(src, pos, endOffset)
				pos = skipValueInline(src, valStart, endOffset, wt)
			end
		end
		enc:writeRawBuffer(src, startOffset, endOffset - startOffset)
		return
	end

	local emitted: { [number]: boolean } = {}
	local pos = startOffset
	local copyStart = startOffset

	while pos < endOffset do
		local fieldStart = pos
		local fnum, wt, valStart = readTagInline(src, pos, endOffset)
		local fieldEnd = skipValueInline(src, valStart, endOffset, wt)
		local patch = patchMap[fnum]
		if patch ~= nil then
			if fieldStart > copyStart then
				enc:writeRawBuffer(src, copyStart, fieldStart - copyStart)
			end
			if not emitted[fnum] then
				emitted[fnum] = true
				emitPatchEntry(enc, fnum, patch, depth, visiting, validate)
			end
			copyStart = fieldEnd
		end
		pos = fieldEnd
	end

	if endOffset > copyStart then
		enc:writeRawBuffer(src, copyStart, endOffset - copyStart)
	end

	local remaining: { number } = {}
	for fnum in pairs(patchMap) do
		if not emitted[fnum] then
			table.insert(remaining, fnum)
		end
	end
	if #remaining > 0 then
		table.sort(remaining)
		for _, fnum in ipairs(remaining) do
			local patch = patchMap[fnum]
			if patch ~= nil then
				emitPatchEntry(enc, fnum, patch, depth, visiting, validate)
			end
		end
	end
end

local function spliceFields(src: buffer, patches: { FieldPatch }, validate: boolean?): buffer
	local doValidate = if validate == nil then true else validate
	local patchMap: { [number]: any } = {}
	for _, p in ipairs(patches) do
		if p.encodedField == nil or buffer.len(p.encodedField) == 0 then
			patchMap[p.fieldNumber] = false
		else
			patchMap[p.fieldNumber] = p.encodedField
		end
	end
	local enc = encoder.new(buffer.len(src) + 64)
	spliceIntoEncoder(src, 0, buffer.len(src), patchMap, enc, doValidate, 0, {})
	return enc:toBuffer()
end

-- OpaqueView class

local OpaqueImpl = {}
OpaqueImpl.__index = OpaqueImpl

local function promoteToDirtyMap(self: OpaqueView): { [number]: any }
	local dirty = self._dirty
	if dirty ~= nil then
		return dirty
	end
	local m: { [number]: any } = {}
	local sf = self._singleField
	if sf ~= nil then
		local kind = self._singleKind
		if kind == 1 then
			m[sf] = { _pkind = 1, num = self._singleNum }
		elseif kind == 2 then
			m[sf] = { _pkind = 2, str = self._singleStr }
		elseif kind == 3 then
			m[sf] = { _pkind = 3, child = self._singleChild }
		elseif kind == 4 then
			m[sf] = self._singleBuf
		elseif kind == 5 then
			m[sf] = false
		end
		self._singleField = nil
		self._singleKind = 0
		self._singleBuf = nil
		self._singleChild = nil
	end
	self._dirty = m
	return m
end

function OpaqueImpl.new(buf: buffer, offset: number?, endPos: number?): OpaqueView
	local s = offset or 0
	local e = endPos or buffer.len(buf)
	local self: any = setmetatable({
		rawBuffer = buf,
		_offset = s,
		_endPos = e,
		_singleField = nil,
		_singleKind = 0,
		_singleNum = 0,
		_singleStr = "",
		_singleBuf = nil,
		_singleChild = nil,
		_dirty = nil,
	}, OpaqueImpl)
	return self :: OpaqueView
end

estimatedSizeInternal = function(
	self: OpaqueView,
	depth: number,
	visiting: { [OpaqueView]: boolean }
): number
	if depth > WireType.MaxNestingDepth or visiting[self] then
		error("OpaqueView cycle or nesting depth limit exceeded")
	end
	visiting[self] = true
	local base = self._endPos - self._offset
	local kind = self._singleKind
	local result: number
	if kind == 2 then
		result = base + #self._singleStr + 8
	elseif kind == 3 and self._singleChild ~= nil then
		result = base + estimatedSizeInternal(self._singleChild, depth + 1, visiting) + 8
	elseif kind == 4 and self._singleBuf ~= nil then
		result = base + buffer.len(self._singleBuf)
	elseif self._dirty ~= nil then
		local extra = 0
		for _, v in pairs(self._dirty) do
			if typeof(v) == "buffer" then
				extra += buffer.len(v)
			elseif type(v) == "table" then
				if v._pkind == 2 then
					extra += #(v.str :: string) + 8
				elseif v._pkind == 3 then
					extra += estimatedSizeInternal(v.child :: OpaqueView, depth + 1, visiting) + 8
				end
			end
		end
		result = base + extra
	else
		result = base + 16
	end
	visiting[self] = nil
	return result
end

function OpaqueImpl.estimatedSize(self: OpaqueView): number
	return estimatedSizeInternal(self, 0, {})
end

function OpaqueImpl.getUint32(self: OpaqueView, fieldNumber: number, defaultVal: number?): number
	local valStart, valEnd = findLastFieldWithWireType(
		self.rawBuffer,
		self._offset,
		self._endPos,
		fieldNumber,
		WireType.Uint
	)
	if valStart == nil or valEnd == nil then
		return defaultVal or 0
	end
	local lo = readVarintInline(self.rawBuffer, valStart, valEnd)
	return lo
end

function OpaqueImpl.getUintNumber(
	self: OpaqueView,
	fieldNumber: number,
	defaultVal: number?
): number
	local valStart, valEnd = findLastFieldWithWireType(
		self.rawBuffer,
		self._offset,
		self._endPos,
		fieldNumber,
		WireType.Uint
	)
	if valStart == nil or valEnd == nil then
		return defaultVal or 0
	end
	local lo, hi = readVarintInline(self.rawBuffer, valStart, valEnd)
	if hi == 0 then
		return lo
	end
	return hi * wire.TWO32 + lo
end

function OpaqueImpl.getUint64(self: OpaqueView, fieldNumber: number): Int64
	local valStart, valEnd = findLastFieldWithWireType(
		self.rawBuffer,
		self._offset,
		self._endPos,
		fieldNumber,
		WireType.Uint
	)
	if valStart == nil or valEnd == nil then
		return wire.u64(0, 0)
	end
	local lo, hi = readVarintInline(self.rawBuffer, valStart, valEnd)
	return { lo = lo, hi = hi, signed = false }
end

function OpaqueImpl.getSint32(self: OpaqueView, fieldNumber: number, defaultVal: number?): number
	local valStart, valEnd = findLastFieldWithWireType(
		self.rawBuffer,
		self._offset,
		self._endPos,
		fieldNumber,
		WireType.Sint
	)
	if valStart == nil or valEnd == nil then
		return defaultVal or 0
	end
	local lo, hi = readVarintInline(self.rawBuffer, valStart, valEnd)
	local dLo = wire.zigzag64Decode(lo, hi)
	return wire.toInt32(dLo)
end

function OpaqueImpl.getSint64(self: OpaqueView, fieldNumber: number): Int64
	local valStart, valEnd = findLastFieldWithWireType(
		self.rawBuffer,
		self._offset,
		self._endPos,
		fieldNumber,
		WireType.Sint
	)
	if valStart == nil or valEnd == nil then
		return wire.i64(0, 0)
	end
	local lo, hi = readVarintInline(self.rawBuffer, valStart, valEnd)
	local dLo, dHi = wire.zigzag64Decode(lo, hi)
	return { lo = dLo, hi = dHi, signed = true }
end

function OpaqueImpl.getBool(self: OpaqueView, fieldNumber: number, defaultVal: boolean?): boolean
	local wt = findLastBoolField(self.rawBuffer, self._offset, self._endPos, fieldNumber)
	if wt == nil then
		return defaultVal or false
	end
	return wt == WireType.BoolTrue
end

function OpaqueImpl.getFloat32(self: OpaqueView, fieldNumber: number, defaultVal: number?): number
	local valStart, valEnd = findLastFieldWithWireType(
		self.rawBuffer,
		self._offset,
		self._endPos,
		fieldNumber,
		WireType.Float32
	)
	if valStart == nil or valEnd == nil then
		return defaultVal or 0
	end
	return buffer.readf32(self.rawBuffer, valStart)
end

function OpaqueImpl.getFloat64(self: OpaqueView, fieldNumber: number, defaultVal: number?): number
	local valStart, valEnd = findLastFieldWithWireType(
		self.rawBuffer,
		self._offset,
		self._endPos,
		fieldNumber,
		WireType.Float64
	)
	if valStart == nil or valEnd == nil then
		return defaultVal or 0
	end
	return buffer.readf64(self.rawBuffer, valStart)
end

function OpaqueImpl.getString(self: OpaqueView, fieldNumber: number, defaultVal: string?): string
	local valStart, valEnd = findLastFieldWithWireType(
		self.rawBuffer,
		self._offset,
		self._endPos,
		fieldNumber,
		WireType.String
	)
	if valStart == nil or valEnd == nil then
		return defaultVal or ""
	end
	local lenLo, lenHi, strStart = readVarintInline(self.rawBuffer, valStart, valEnd)
	if lenHi ~= 0 or lenLo > valEnd - strStart then
		error("string length out of bounds")
	end
	if lenLo == 0 then
		return ""
	end
	if not wire.isValidUtf8Buffer(self.rawBuffer, strStart, lenLo) then
		error("invalid UTF-8 string")
	end
	return buffer.readstring(self.rawBuffer, strStart, lenLo)
end

function OpaqueImpl.getBytes(self: OpaqueView, fieldNumber: number): buffer
	local valStart, valEnd = findLastFieldWithWireType(
		self.rawBuffer,
		self._offset,
		self._endPos,
		fieldNumber,
		WireType.Bytes
	)
	if valStart == nil or valEnd == nil then
		return buffer.create(0)
	end
	local lenLo, lenHi, dataStart = readVarintInline(self.rawBuffer, valStart, valEnd)
	if lenHi ~= 0 or lenLo > valEnd - dataStart then
		error("bytes length out of bounds")
	end
	local out = buffer.create(lenLo)
	if lenLo > 0 then
		buffer.copy(out, 0, self.rawBuffer, dataStart, lenLo)
	end
	return out
end

function OpaqueImpl.getSubMsg(self: OpaqueView, fieldNumber: number): OpaqueView?
	local valStart, valEnd = findLastFieldWithWireType(
		self.rawBuffer,
		self._offset,
		self._endPos,
		fieldNumber,
		WireType.SubMsg
	)
	if valStart == nil or valEnd == nil then
		return nil
	end
	local lenLo, lenHi, bodyStart = readVarintInline(self.rawBuffer, valStart, valEnd)
	if lenHi ~= 0 or lenLo > valEnd - bodyStart then
		error("submsg length out of bounds")
	end
	return OpaqueImpl.new(self.rawBuffer, bodyStart, bodyStart + lenLo)
end

function OpaqueImpl.setPatch(self: OpaqueView, fieldNumber: number, encodedField: buffer?)
	local isDelete = encodedField == nil or buffer.len(encodedField) == 0
	if self._dirty == nil and (self._singleField == nil or self._singleField == fieldNumber) then
		self._singleField = fieldNumber
		if isDelete then
			self._singleKind = 5
			self._singleBuf = nil
		else
			self._singleKind = 4
			self._singleBuf = encodedField
		end
		return
	end
	local dirty = promoteToDirtyMap(self)
	dirty[fieldNumber] = if isDelete then false else encodedField
end

function OpaqueImpl.deleteField(self: OpaqueView, fieldNumber: number)
	self:setPatch(fieldNumber, nil)
end

function OpaqueImpl.setUintNumber(self: OpaqueView, fieldNumber: number, value: number)
	if self._dirty == nil and (self._singleField == nil or self._singleField == fieldNumber) then
		self._singleField = fieldNumber
		self._singleKind = 1
		self._singleNum = value
		return
	end
	local dirty = promoteToDirtyMap(self)
	dirty[fieldNumber] = { _pkind = 1, num = value }
end

function OpaqueImpl.setUint32(self: OpaqueView, fieldNumber: number, value: number)
	self:setUintNumber(fieldNumber, bit32.band(value, 0xFFFFFFFF))
end

function OpaqueImpl.setUint64(self: OpaqueView, fieldNumber: number, value: number | Int64)
	if type(value) == "number" then
		self:setUintNumber(fieldNumber, value)
		return
	end
	local enc = encoder.new(16)
	enc:writeTag(fieldNumber, WireType.Uint)
	enc:writeVarint64(value.lo, value.hi)
	self:setPatch(fieldNumber, enc:toBuffer())
end

function OpaqueImpl.setSint32(self: OpaqueView, fieldNumber: number, value: number)
	local enc = encoder.new(16)
	enc:writeTag(fieldNumber, WireType.Sint)
	enc:writeSint32(value)
	self:setPatch(fieldNumber, enc:toBuffer())
end

function OpaqueImpl.setSint64(self: OpaqueView, fieldNumber: number, value: number | Int64)
	local enc = encoder.new(16)
	enc:writeTag(fieldNumber, WireType.Sint)
	enc:writeSint64(value)
	self:setPatch(fieldNumber, enc:toBuffer())
end

function OpaqueImpl.setBool(self: OpaqueView, fieldNumber: number, value: boolean)
	local enc = encoder.new(8)
	enc:writeTag(fieldNumber, if value then WireType.BoolTrue else WireType.BoolFalse)
	self:setPatch(fieldNumber, enc:toBuffer())
end

function OpaqueImpl.setFloat32(self: OpaqueView, fieldNumber: number, value: number)
	local enc = encoder.new(12)
	enc:writeTag(fieldNumber, WireType.Float32)
	enc:writeFloat32(value)
	self:setPatch(fieldNumber, enc:toBuffer())
end

function OpaqueImpl.setFloat64(self: OpaqueView, fieldNumber: number, value: number)
	local enc = encoder.new(16)
	enc:writeTag(fieldNumber, WireType.Float64)
	enc:writeFloat64(value)
	self:setPatch(fieldNumber, enc:toBuffer())
end

function OpaqueImpl.setString(self: OpaqueView, fieldNumber: number, value: string)
	if self._dirty == nil and (self._singleField == nil or self._singleField == fieldNumber) then
		self._singleField = fieldNumber
		self._singleKind = 2
		self._singleStr = value
		return
	end
	local dirty = promoteToDirtyMap(self)
	dirty[fieldNumber] = { _pkind = 2, str = value }
end

function OpaqueImpl.setBytes(self: OpaqueView, fieldNumber: number, value: buffer)
	local enc = encoder.new(buffer.len(value) + 16)
	enc:writeTag(fieldNumber, WireType.Bytes)
	enc:writeBytes(value)
	self:setPatch(fieldNumber, enc:toBuffer())
end

function OpaqueImpl.setSubMsg(self: OpaqueView, fieldNumber: number, child: OpaqueView)
	if self._dirty == nil and (self._singleField == nil or self._singleField == fieldNumber) then
		self._singleField = fieldNumber
		self._singleKind = 3
		self._singleChild = child
		return
	end
	local dirty = promoteToDirtyMap(self)
	dirty[fieldNumber] = { _pkind = 3, child = child }
end

function OpaqueImpl.hasDirty(self: OpaqueView): boolean
	if self._singleField ~= nil then
		return true
	end
	if self._dirty ~= nil then
		for _ in pairs(self._dirty) do
			return true
		end
	end
	return false
end

function OpaqueImpl.clearPatches(self: OpaqueView)
	self._singleField = nil
	self._singleKind = 0
	self._singleNum = 0
	self._singleStr = ""
	self._singleBuf = nil
	self._singleChild = nil
	self._dirty = nil
end

marshalIntoInternal = function(
	self: OpaqueView,
	enc: encoder.Encoder,
	doValidate: boolean,
	depth: number,
	visiting: { [OpaqueView]: boolean }
)
	if depth > WireType.MaxNestingDepth or visiting[self] then
		error("OpaqueView cycle or nesting depth limit exceeded")
	end
	visiting[self] = true
	if self._dirty ~= nil then
		spliceIntoEncoder(
			self.rawBuffer,
			self._offset,
			self._endPos,
			self._dirty,
			enc,
			doValidate,
			depth,
			visiting
		)
		visiting[self] = nil
		return
	end
	local sf = self._singleField
	if sf ~= nil then
		spliceSingleIntoEncoder(
			self.rawBuffer,
			self._offset,
			self._endPos,
			sf,
			self._singleKind,
			self._singleNum,
			self._singleStr,
			self._singleBuf,
			self._singleChild,
			enc,
			doValidate,
			depth,
			visiting
		)
		visiting[self] = nil
		return
	end
	if doValidate then
		if self._offset == 0 and self._endPos == buffer.len(self.rawBuffer) then
			decoder.validatePacket(self.rawBuffer)
		else
			local slice = buffer.create(self._endPos - self._offset)
			buffer.copy(slice, 0, self.rawBuffer, self._offset, self._endPos - self._offset)
			decoder.validatePacket(slice)
		end
	else
		local pos = self._offset
		while pos < self._endPos do
			local _, wt, valStart = readTagInline(self.rawBuffer, pos, self._endPos)
			pos = skipValueInline(self.rawBuffer, valStart, self._endPos, wt)
		end
	end
	enc:writeRawBuffer(self.rawBuffer, self._offset, self._endPos - self._offset)
	visiting[self] = nil
end

function OpaqueImpl.marshalInto(self: OpaqueView, enc: encoder.Encoder, validate: boolean?)
	local doValidate = if validate == nil then false else validate
	marshalIntoInternal(self, enc, doValidate, 0, {})
end

function OpaqueImpl.marshal(self: OpaqueView, validate: boolean?): buffer
	local enc = encoder.new(estimatedSizeInternal(self, 0, {}) + 32)
	self:marshalInto(enc, validate)
	return enc:toBuffer()
end

local opaque = {}
opaque.new = OpaqueImpl.new
opaque.findLastField = findLastField
opaque.findAllFields = findAllFields
opaque.findLastFieldWithWireType = findLastFieldWithWireType
opaque.findLastBoolField = findLastBoolField
opaque.readSubMsgString = readSubMsgString
opaque.spliceFields = spliceFields

return opaque
