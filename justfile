# List available recipes
default:
    @just --list

# Run the Luau unit test suite
test:
    luau tests/run_tests.luau

# Run the Lua 5.4 / Love2D / Defold compatibility test suite
test-lua54:
    #!/usr/bin/env bash
    set -euo pipefail
    if command -v lua5.4 >/dev/null 2>&1; then
        lua5.4 lua/omnibuf_compat_test.lua
    elif command -v lua >/dev/null 2>&1; then
        lua lua/omnibuf_compat_test.lua
    else
        echo "lua5.4 or lua interpreter not found in PATH" >&2
        exit 1
    fi

# Run the cross-language OmniBuf conformance suite (blind + struct tiers)
conformance:
    #!/usr/bin/env bash
    set -euo pipefail
    if [[ -n "${CONFORMANCE_RUNNER:-}" ]]; then
        RUNNER="$CONFORMANCE_RUNNER"
    elif [[ -x "../omnibuf-go/bin/conformance-runner" ]]; then
        RUNNER="../omnibuf-go/bin/conformance-runner"
    elif command -v conformance-runner >/dev/null 2>&1; then
        RUNNER="conformance-runner"
    else
        echo "conformance-runner binary not found; set CONFORMANCE_RUNNER or install conformance-runner" >&2
        exit 1
    fi
    "$RUNNER" -tier blind,struct python3 conformance/run_adapter.py

# Run the reproducible PeerUpdate benchmark suite and write testdata/benchmarks.json
bench:
    #!/usr/bin/env bash
    set -euo pipefail
    mkdir -p testdata
    OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
    ARCH="$(uname -m)"
    if [[ "$ARCH" == "aarch64" ]]; then
        ARCH="arm64"
    elif [[ "$ARCH" == "x86_64" ]]; then
        ARCH="amd64"
    fi
    if [[ "$OS" == "darwin" ]]; then
        CPU="$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo 'Apple Silicon')"
    else
        CPU="$(awk -F: '/model name/ {gsub(/^[ \t]+/, "", $2); print $2; exit}' /proc/cpuinfo 2>/dev/null || uname -m)"
    fi
    LUAU_VER="$(awk -F'\"' '/^luau[ \t]*=/ {print $2; exit}' mise.toml 2>/dev/null || echo '0.751')"
    RUNTIME="Luau ${LUAU_VER} (native codegen)"
    luau --codegen benchmarks/bench.luau -a "$RUNTIME" "$OS" "$ARCH" "$CPU" > testdata/benchmarks.json
    python3 -c '
    import json
    d = json.load(open("testdata/benchmarks.json"))
    print("Benchmark complete: %s on %s (%s/%s)" % (d["runtime"], d["cpu"], d["platform"], d["arch"]))
    for cat in d["categories"]:
        print("\n%s (%s)" % (cat["id"], cat["title"]))
        for r in cat["results"]:
            wb = (" (%d B)" % r["wireBytes"]) if "wireBytes" in r else ""
            print("  %-28s %7d ns/op  %10d ops/s%s" % (r["name"], r["nsPerOp"], r["opsPerSec"], wb))
    '

# Format all Luau and Lua source files in place
fmt:
    stylua src tests conformance benchmarks lua

# Check Luau and Lua formatting without modifying files
fmt-check:
    stylua --check src tests conformance benchmarks lua

# Run strict Luau static type checking across all modules
lint:
    luau-analyze --mode=strict src/wire.luau src/encoder.luau src/decoder.luau src/blind.luau src/opaque.luau src/struct.luau src/roblox_types.luau src/init.luau tests/run_tests.luau conformance/adapter.luau benchmarks/bench.luau

# Stage a Rojo/Defold/standalone release archive and SHA-256 checksums in dist/
pack-release version="":
    #!/usr/bin/env bash
    set -euo pipefail
    VER="{{ version }}"
    if [[ -z "$VER" ]]; then
        VER="$(awk -F'\"' '/^version[ \t]*=/ {print $2; exit}' wally.toml)"
    fi
    VER="${VER#v}"
    ARCHIVE="omnibuf-luau-${VER}.zip"
    STAGE="dist/stage/omnibuf-luau-${VER}"
    rm -rf dist/stage "dist/${ARCHIVE}"
    mkdir -p "$STAGE"
    cp -R src lua rockspecs "$STAGE/"
    cp default.project.json wally.toml pesde.toml game.project LICENSE README.md "$STAGE/"
    (
        cd dist/stage
        python3 -c '
    import os, sys, zipfile
    root_dir = sys.argv[1]
    out_zip = sys.argv[2]
    with zipfile.ZipFile(out_zip, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        for base, dirs, files in os.walk(root_dir):
            dirs.sort()
            for fn in sorted(files):
                full = os.path.join(base, fn)
                zf.write(full, full)
    ' "omnibuf-luau-${VER}" "../${ARCHIVE}"
    )
    rm -rf dist/stage
    (
        cd dist
        if command -v sha256sum >/dev/null 2>&1; then
            sha256sum "${ARCHIVE}" > checksums.txt
        else
            shasum -a 256 "${ARCHIVE}" > checksums.txt
        fi
    )
    echo "Packed dist/${ARCHIVE}"
    cat dist/checksums.txt

# Run the complete CI verification pipeline
ci: fmt-check lint test test-lua54 conformance
