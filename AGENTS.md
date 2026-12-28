# AGENTS.md

Repository instructions for AI coding agents working in `omnibuf-luau`.

## Toolchain Setup

Tool versions are pinned in `mise.toml` (`luau = "0.751"`, `stylua = "2.7.0"`, `just = "1.60.0"`). Load mise shims before invoking commands:

```bash
export PATH="$HOME/.local/share/mise/shims:/opt/homebrew/bin:/usr/local/bin:$PATH"
eval "$(mise env)"
```

## Repository Layout

- `src/wire.luau`: WireType constants, exact 64-bit `Int64` (`lo`/`hi`) math, TZCNT prefix-varint helpers, 32-bit and 64-bit ZigZag, strict RFC 3629 UTF-8 validation, base64, and hex codecs.
- `src/encoder.luau`: Single-pass native `buffer` encoder with 2-byte/4-byte length backpatching, `Field #0` `SchemaMeta` writer, and deterministic map key sorting.
- `src/decoder.luau`: Bounds-checked native `buffer` decoder enforcing `MaxNestingDepth = 32`, `DecodeBudget`, canonical collection booleans (`0x00`/`0x01`), mandatory 1-byte `WireExtended` subtypes, trailing-byte rejection on empty containers, and `Field #0` validation.
- `src/blind.luau`: Tier 4 schema-less `decodeBlind` and `decodeBlindJson` with full `Field #0` resolution, container shape unification, lossless 64-bit decimal formatting, and UTF-8 byte-order JSON key sorting.
- `src/opaque.luau`: Lazy `O(fields)` header-hop `OpaqueView` and in-place `spliceFields` mutation.
- `src/struct.luau`: Declarative `defineSchema` Tier 3 struct codec plus Roblox DataStore and RemoteEvent helpers.
- `src/roblox_types.luau`: `Vector2`, `Vector3`, `CFrame`, `Color3`, and `UDim2` adapters with pure-Luau mocks for headless CLI runs.
- `src/init.luau`: Public module entrypoint using `@self/...` requires.
- `lua/`: Portable Lua 5.4 / 5.5 / Love2D / Defold compatibility layer (`compat_buffer.lua`, `omnibuf.lua`, `omnibuf_compat_test.lua`).
- `conformance/`: Cross-language conformance adapter (`adapter.luau` + `run_adapter.py` length-prefixed pipe bridge to the Luau VM).
- `benchmarks/bench.luau`: Reproducible `PeerUpdate` benchmark suite generating `testdata/benchmarks.json`.
- `tests/run_tests.luau`: Unit test suite executed directly by `luau`.

## Wire Format Invariants

Every change to `src/` or `lua/` must preserve these wire rules:

1. TZCNT Prefix-Varints reject reserved first-byte markers where `(b & 0x07) == 0 && b != 0`. Non-minimal encodings remain valid.
2. `WireString` enforces strict RFC 3629 UTF-8 validation, rejecting UTF-16 surrogates, overlong sequences, and code points above `U+10FFFF`.
3. `WireArray` and `WireMap` headers enforce `MaxNestingDepth = 32` and reject trailing bytes even when `Count == 0`.
4. `WireBool` inside arrays and maps requires canonical `0x00` or `0x01` element bytes.
5. `WireExtended` (`15`) requires a mandatory 1-byte subtype header (`ByteLen >= 1`).
6. `Field #0` (`SchemaMeta`) requires `WireSubMsg (12)`, forbids nested `Field #0`, and resolves across the entire message including trailing metadata blocks.

## Required Verification Gate

Run `just fmt` and `just ci` after every edit:

```bash
just fmt
just ci
```

`just ci` executes `stylua --check`, strict `luau-analyze`, Luau unit tests, Lua 5.4 compatibility tests, and the cross-language conformance runner (`-tier blind,struct`, `0 failed, 0 skipped`).

## Documentation & Copy Style

- Never use em-dashes anywhere in code comments, commit messages, or Markdown files.
- Keep inline comments concise and omit trailing periods on 2-3 word comments.
- Mix short 5-9 word sentences with technical descriptions.
