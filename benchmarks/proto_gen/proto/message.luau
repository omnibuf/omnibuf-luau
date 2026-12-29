--!nocheck
-- Runtime bundled by Kampfkarren/protoc-gen-luau v2.1.0 (commit ff2d49c99c8209b50ba509b57817b3097f5b2988)
export type Descriptor = {
	name: string,
	fullName: string,
}

export type Message<T, Fields> = {
	new: (fields: Fields?) -> T,

	encode: (T) -> buffer,
	decode: (buffer) -> T,

	jsonEncode: (T) -> any,
	jsonDecode: ({ [string]: any }) -> T,

	descriptor: Descriptor,
} & T

-- Note that all consumers of CustomJson intentionally `any` their jsonDecode.
-- This is because it's the best way we can get Luau to actually "override".
export type CustomJson<T, Json> = {
	jsonEncode: (T) -> Json,
	jsonDecode: (Json) -> T,
}

return nil
