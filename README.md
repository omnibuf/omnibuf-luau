# omnibuf-luau

[![CI](https://github.com/omnibuf/omnibuf-luau/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/omnibuf/omnibuf-luau/actions/workflows/ci.yml?query=branch%3Amain)
[![Pesde](https://img.shields.io/badge/pesde-omnibuf%2Fomnibuf-FF6B35)](https://pesde.dev/packages/omnibuf/omnibuf)
[![LuaRocks](https://img.shields.io/luarocks/v/sudorandom/omnibuf?label=LuaRocks&color=2C2D72)](https://luarocks.org/modules/sudorandom/omnibuf)
[![GitHub Release](https://img.shields.io/github/v/release/omnibuf/omnibuf-luau)](https://github.com/omnibuf/omnibuf-luau/releases/latest)
[![OmniBuf Spec: v1 DRAFT-1](https://img.shields.io/badge/OmniBuf%20Spec-v1%20DRAFT--1-FF4F18)](https://omnibuf.com/spec)
[![License: Apache-2.0](https://img.shields.io/badge/License-Apache--2.0-blue.svg)](./LICENSE)
[![Website](https://img.shields.io/badge/website-omnibuf.com-111111?style=flat&labelColor=111111&color=D4FF33)](https://omnibuf.com/luau)

Strict Luau and Lua implementation of the [OmniBuf v1 DRAFT-1 wire specification](https://omnibuf.com/spec) targeting Roblox, Lune, Love2D, and Defold. Documentation and benchmarks live at [omnibuf.com/luau](https://omnibuf.com/luau).

## Install

### Wally (Roblox)

Add `omnibuf` to `wally.toml`:

```toml
[dependencies]
OmniBuf = "omnibuf/omnibuf@0.1.0"
```

### Pesde (Roblox / Lune / Luau)

Add `omnibuf` to `pesde.toml`:

```toml
[dependencies]
omnibuf = { name = "omnibuf/omnibuf", version = "^0.1.0" }
```

### Rojo

Map `src/` into `ReplicatedStorage.OmniBuf` via `default.project.json`, or download the pre-packaged `omnibuf-luau-<tag>.zip` from GitHub Releases.

### LuaRocks (Lua 5.4 / Love2D)

```bash
luarocks install omnibuf
```

```lua
local omnibuf = require("omnibuf")
```

### Defold

Add the GitHub Release archive URL (`omnibuf-luau-<tag>.zip`) as a dependency in your Defold `game.project`. The bundled `game.project` exposes `lua/` directly via `[library] include_dirs = lua`:

```lua
local omnibuf = require("omnibuf")
```

### Love2D / Standalone Lua 5.4+

Require `lua/compat_buffer.lua` to install the `buffer` and `bit32` polyfills, then load `lua/omnibuf.lua`:

```lua
require("lua.compat_buffer").install()
local omnibuf = require("lua.omnibuf")
```

## Quick Usage

```luau
local OmniBuf = require("./src")

local PlayerSchema = OmniBuf.defineSchema("PlayerSnapshot", {
	{ id = 1, name = "user_id", kind = "uint64" },
	{ id = 2, name = "username", kind = "string" },
	{ id = 3, name = "health", kind = "sint32" },
	{ id = 4, name = "alive", kind = "bool" },
})

local packet = OmniBuf.encodeForRemote(PlayerSchema, {
	user_id = OmniBuf.u64FromDecimal("18446744073709551610"),
	username = "Builder99",
	health = 100,
	alive = true,
})

-- Lazy header-hop read and in-place field splicing
local view = OmniBuf.newOpaque(packet)
local name = view:getString(2)
view:setSint32(3, 85)
local patched = view:marshal(true)

-- DataStore base64 helper with 4 MB guard
local dsValue = OmniBuf.encodeForDataStore(PlayerSchema, {
	user_id = OmniBuf.u64FromNumber(123456),
	username = name,
	health = 85,
	alive = true,
}, { selfDescribing = true })
```

## Roblox Math & UI Adapters

`OmniBuf.roblox` encodes `Vector2`, `Vector3`, `CFrame`, `Color3`, and `UDim2` directly into native `buffer` packets. Headless CLI tests fall back to pure-Luau mock classes automatically.

```luau
local posBuf = OmniBuf.roblox.encodeVector3(Vector3.new(10, 20, 30))
local pos = OmniBuf.roblox.decodeVector3(posBuf)
```

## Implementation Details

- **Native Luau `buffer` runtime**: Every module in `src/` compiles under `--!strict` with zero external dependencies.
- **Exact 64-bit integer math**: `hi`/`lo` unsigned 32-bit pairs preserve full `uint64`, `int64`, `fixed64`, `sfixed64`, and 64-bit ZigZag precision beyond IEEE-754's 53-bit integer ceiling.
- **Single-pass backpatching**: Container lengths reserve 2-byte prefix-varint slots and widen cleanly past 16 KiB.
- **Lazy `Opaque` views**: Header-hopping reads and in-place `spliceFields` mutations skip untouched siblings in `O(fields)` time.
- **Schema-less blind decode**: `decodeBlind` and `decodeBlindJson` resolve `Field #0` metadata anywhere in a packet and sort JSON keys in unsigned UTF-8 byte order.
- **Lua 5.4 / Love2D / Defold layer**: `lua/compat_buffer.lua` polyfills `buffer` and `bit32` with `string.pack` support plus pure-Lua IEEE-754 fallbacks for LuaJIT runtimes.

## Development

```bash
just fmt-check && just lint && just test && just test-lua54 && just conformance
```

Run the reproducible `PeerUpdate` benchmark suite:

```bash
just bench
```

Stage a local Rojo, Defold, and standalone release archive in `dist/`:

```bash
just pack-release
```

## Releasing

Pushing a `v*` tag triggers `.github/workflows/release.yml`, which runs `just ci`, stages `omnibuf-luau-<tag>.zip` with `checksums.txt`, and publishes a GitHub Release.

Registry publishing activates automatically when the corresponding repository secrets are configured:

- `WALLY_API_KEY`: Publishes `omnibuf/omnibuf` to the Wally registry.
- `PESDE_TOKEN`: Publishes `omnibuf/omnibuf` to the Pesde registry.
- `LUAROCKS_API_KEY`: Uploads `rockspecs/omnibuf-<version>-1.rockspec` to LuaRocks.

## License

Apache-2.0. See [LICENSE](./LICENSE).
