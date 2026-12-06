# clutch

[![Goose
Language](https://img.shields.io/badge/lang-goose-blue.svg?style=flat-square)](https://github.com/aardappel/goose)
[![License](https://img.shields.io/badge/license-Apache%202.0-lightgrey.svg?style=flat-square)](LICENSE)
[![CI](https://img.shields.io/github/actions/workflow/status/Lemon4ksan/clutch/ci.yml?branch=main&style=flat-square)](https://github.com/Lemon4ksan/clutch/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/Lemon4ksan/clutch?style=flat-square)](https://github.com/Lemon4ksan/clutch/releases)
[![Platform: Linux
x86_64](https://img.shields.io/badge/platform-Linux%20x86__64-blue.svg?style=flat-square)](https://github.com/Lemon4ksan/clutch/releases)
[![Platform: macOS
arm64](https://img.shields.io/badge/platform-macOS%20arm64-blue.svg?style=flat-square)](https://github.com/Lemon4ksan/clutch/releases)
[![Platform: Windows
x86_64](https://img.shields.io/badge/platform-Windows%20x86__64-blue.svg?style=flat-square)](https://github.com/Lemon4ksan/clutch/releases)

Modular C-backend driver, content-addressed `.o` shard cache, per-namespace
build profiler, portable C/CMake exporter, and Level 2 DLL module manager for
unmodified `goose v2026.5+`.

`clutch` sits between `goose` and the C compiler (`mingw-clang`, `clang`, `gcc`,
`clang-cl`, `msvc`) without patching or forking `goose`. It splits Goose's
monolithic generated C file into per-namespace and byte-budget sub-sharded
translation units, canonicalizes generated constant names and generic
specialization counters so edits and cross-target builds keep stable hashes,
compiles shards in parallel under RAM-aware concurrency limits, caches `.o`
artifacts by SHA-256 content key, and links via `@objs.rsp`.

## Capabilities

- Parallel shard compilation keeps each compiler worker under 450 MB RSS instead
  of 4+ GB when compiling monolithic Goose C (`anser` 302.6 MB splits into 119
  shards in 6.67 s).
- Zero-config default mode runs without `clutch.toml` via `clutch build`,
  `clutch run`, or `GOOSE_CC=clutch`; `clutch init` writes a starter
  `clutch.toml` when you want persistent settings.
- Content-addressed `.o` shard caching keys each object file by
  `(toolchain_id, compile_flags, common_rt.h_sha256, shard_c_sha256)` under
  `$GOOSE_HOME/clutch/cache`. Constant canonicalization (`gs_kc_*`, `gs_kf_*`,
  `gs_kl_*`) and generic specialization canonicalization keep shard hashes
  stable when lines shift or Goose renumbers generic specializations across
  separate executables and `goose-lit` tests.
- Direct optimization flags (`-O0`..`-O3`, `-Os`, `-Oz`, `-Og`, `/Od`, `/O1`,
  `/O2`) work on `clutch build` and `clutch run` without setting `CLUTCH_OPT`.
  Per-namespace `[profile.*]` rules and `--opt`, `--debug-ns`, and `--san` flags
  let you compile dependencies at `-O2` while debugging or sanitizing target
  namespaces at `-O0 -g`.
- Compile-time and binary bloat profiling (`clutch bloat`) reports per-namespace
  shard count, function count, C size, `.text` and `.rodata` section sizes
  (COFF/BigObj, ELF64, Mach-O 64), compile time, peak worker RSS, cache hit
  rate, and top generic specialization families, with
  `--diff <before.json> <after.json>` for comparing two builds.
- Portable multi-file C export (`clutch export`) emits standalone C11 sources
  (`include/common_rt.h`, `src/*.c`) alongside `CMakeLists.txt`, `Makefile`, and
  `compile_commands.json` for executables, static libraries (`--lib static`),
  and shared libraries (`--lib shared`).
- Level 2 DLL module caching (`clutch dll`) builds and caches precompiled
  `--shared` Goose modules keyed by source tree hash, restoring previously built
  revisions on git branch switches without recompiling.

## Install

### Download a prebuilt release

Download the archive for your platform and `SHA256SUMS.txt` from [GitHub
Releases](https://github.com/Lemon4ksan/clutch/releases):

<!-- x-release-please-start-version -->
- Linux `x86_64`: `clutch-v0.1.0-linux-x64.tar.gz`
- macOS `arm64`: `clutch-v0.1.0-macos-arm64.tar.gz`
- Windows `x86_64`: `clutch-v0.1.0-windows-x64.zip`

Each archive contains the `clutch` binary (`clutch.exe` on Windows), `LICENSE`,
and `NOTICE`.

Linux and macOS:

```bash
# Verify checksum (use `shasum -a 256 -c` on macOS)
sha256sum -c SHA256SUMS.txt --ignore-missing

mkdir -p ~/.local/bin
tar -xzf clutch-v0.1.0-linux-x64.tar.gz -C ~/.local/bin clutch
clutch doctor
```

Windows (PowerShell):

```powershell
# Compare against the hash in SHA256SUMS.txt
Get-FileHash .\clutch-v0.1.0-windows-x64.zip -Algorithm SHA256

Expand-Archive .\clutch-v0.1.0-windows-x64.zip -DestinationPath "$env:USERPROFILE\.local\bin" -Force
# Add "$env:USERPROFILE\.local\bin" to PATH if not already present
clutch doctor
```
<!-- x-release-please-end -->

### Build from source

Requirements: `goose v2026.5+`, a C11 compiler (`gcc`, `clang`, or `msvc`), and
optionally `just` and Python 3.10+.

```bash
# Build bin/clutch (Linux/macOS) or bin/clutch.exe (Windows)
just build

# Verify resolved GOOSE_HOME, goose version, C/C++ compiler, LLD, and host RAM
./bin/clutch doctor

# Run formatting, licensing, C shim checks, typechecks, and all tests
just ci
```

Without `just`, run `goose build -O2 -o bin/clutch bin.goose` on Linux/macOS or
`goose build --cc gcc -O2 -o bin/clutch.exe bin.goose` on Windows, then place
the binary in a directory on your `PATH` (for example `~/.local/bin/clutch` on
Linux/macOS or `%USERPROFILE%\.local\bin\clutch.exe` on Windows).

## Quick start

```bash
# Build directly (auto-selects mingw-clang on Windows if LLVM + MinGW are present, else clang/gcc)
clutch build -O2 -o bin/app main.goose

# Direct -O0 debug/fast builds work without setting CLUTCH_OPT
clutch build -O0 -o bin/app-dev main.goose

# Build into a cached executable and run it with program arguments after `--`
clutch run -O0 main.goose -- --port 8080

# Create a starter clutch.toml in the current directory
clutch init

# Force a specific compiler backend or per-namespace optimization/debug overrides
clutch build --cc mingw-clang --opt "kiln=O2" --debug-ns "anser_ui" -o bin/anser.exe cli/main.goose

# Profile the last build or diff two JSON bloat reports
clutch bloat --last
clutch bloat --diff before.json after.json
```

Transparent drop-in mode via `GOOSE_CC` accelerates `goose build` and
`goose-lit` directly:

```bash
# Linux / macOS
export GOOSE_CC=clutch
export CLUTCH_OPT=O0
goose-lit tests/lit
```

```powershell
# Windows PowerShell
$env:GOOSE_CC = "clutch"
$env:CLUTCH_REAL_CC = "mingw-clang"
$env:CLUTCH_OPT = "O0"
goose-lit tests/lit
```

## Commands

Every subcommand accepts `--help` or `-h` for full flag details.
`clutch --version` passes through to the underlying C compiler for
`GOOSE_CC=clutch` compatibility; run `clutch version` to print `clutch`'s own
version.

| Command | Purpose |
| :--- | :--- |
| `clutch build [clutch-opts] <file.goose> [goose-opts...]` | Split generated C, compile shards in parallel with caching, and link via `goose build`. Supports direct `-O0`..`-O3` flags, `--cc`, `--profile`, `--c-opt`, `--opt`, `--debug-ns`, `--san`, `-j`, `--lto`, `--no-cache`, `--no-dll`, and `--dll-debug`. |
| `clutch run [clutch-opts] <file.goose> [goose-opts...] [-- <prog-args...>]` | Build into a deterministic cached binary under `$GOOSE_HOME/clutch/run/`, run it with `<prog-args...>`, and propagate the child exit code. |
| `clutch init [--force]` | Write a commented starter `clutch.toml` in the current directory (refuses to overwrite unless `--force` is passed). |
| `clutch bloat [--last \| --from-c main.c \| --diff <before.json> <after.json> \| <file.goose>]` | Report per-namespace C size, `.text`/`.rodata`, compile time, peak RSS, and specialization families, or diff two reports (`--sort text\|time\|rodata\|cbytes\|rss\|fns`, `--top N`, `--table\|--json\|--md`). |
| `clutch export <file.goose> -o <out_dir> [--lib static\|shared]` | Export a standalone multi-file C11 project with `CMakeLists.txt`, `Makefile`, `compile_commands.json`, and bundled `<stem>.build` native C sidecar assets. |
| `clutch dll <build\|status\|clean> [name] [--force] [--dll-debug]` | Build, inspect, restore, or clean Level 2 precompiled `--shared` DLL targets from `clutch.toml`. |
| `clutch cache <status\|prune [--max-gb N] [--max-days D]\|clear>` | Inspect, prune, or clear the content-addressed `.o` shard cache. |
| `clutch doctor` | Print resolved `GOOSE_HOME`, `clutch.toml`, `goose`, compiler, linker, shims, host CPUs, and available RAM. |
| `clutch version \| help` | Print `clutch` version or top-level CLI summary. |

## Optional `clutch.toml`

`clutch` searches upward from the working directory for `clutch.toml` (all
sections are optional; run `clutch init` to generate a starter file):

```toml
[build]
max_shard_mb = 4
coalesce_kb = 64
jobs = 0            # 0 = auto (capped by CPUs and available RAM)
lto = "none"        # "none" or "thin" (requires clang/mingw-clang/clang-cl + lld; native ld64 on macOS)
cache_max_gb = 4    # opportunistic 24h cache cap (0 disables size limit)
cache_max_days = 14 # opportunistic cache entry TTL in days (0 disables age limit)

[toolchain]
cc = "auto"       # "auto", "mingw-clang", "clang", "gcc", "clang-cl", "msvc", or path
cc_flags = []
ld_flags = []

[profile.dev]
"*" = { opt = "O2" }
"anser*" = { opt = "O0", debug = true }

[profile.asan]
"*" = { opt = "O1" }
"anser*" = { opt = "O0", debug = true, sanitize = ["address", "undefined"] }

[[dll]]
name = "kiln"
entry = "vendor/kiln/kiln_capi.goose"
watch_dirs = ["vendor/kiln"]
out_dir = "build/dll"
out_header = "build/dll/kiln.h"
```

Environment overrides: `CLUTCH_REAL_CC`, `CLUTCH_PROFILE`, `CLUTCH_OPT`,
`CLUTCH_JOBS`, `CLUTCH_LTO`, `CLUTCH_CACHE_DIR`, `CLUTCH_CACHE_MAX_GB`,
`CLUTCH_CACHE_MAX_DAYS`.

Optimization precedence is `--c-opt` > `CLUTCH_OPT` > explicit `-O*` or `/O*` on
the CLI > `goose`'s `-O2` default, with matching `[profile.*]` and `--opt` rules
overriding per namespace.

## Observed real-world measurements

Measured on Windows 10 (12-thread Ryzen 5 5500U, 15.3 GB RAM) with
`--cc mingw-clang`:

| Target | Mode | Generated C | Shards | Timing | Peak worker RSS | `.text` / `.rodata` | Warm C compile |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `goose-wing` test suite (`10.4 MB` C) | `-O0` | 10.4 MB | 19–27 | 2.23–2.77 s C compile+link (4.3 s end-to-end) | 120–128 MB | n/a | 3/27 cross-test hits |
| `chimera` (`main.goose`) | `-O2` | 28.6 MB | 25 | 0.66 s split, 96 ms link (`ld.lld`) | 292 MB | 3.58 MB / 357 KB | 0 ms (25/25 hits) |
| `anser` (`cli/main.goose`) | `-O2` | 302.6 MB | 119 (`kiln`: 64) | 6.67 s split, 370 ms link (`ld.lld`) | 424 MB | 100.8 MB / 1.42 MB | 0 ms (119/119 hits) |

Monolithic compilation of `anser` (302.6 MB generated C) previously spiked to
4–5.7 GB RSS in a single `clang`/`cc1` process. At `-O0`, 10.4 MB `goose-wing`
test binaries (`http1_test`, `compat_vendor_hostile_test`) split, compile, and
link in 2.23–2.77 s (4.3 s end-to-end) at 120–128 MB peak worker RSS, with 3/27
cross-test shard cache hits across shifted specialization counters.

## Documentation and policies

- [CONTRIBUTING.md](CONTRIBUTING.md): architectural invariants, formatting,
  licensing, and local `just ci` workflow.
- [SECURITY.md](SECURITY.md): supported versions, security scope, and private
  vulnerability reporting.

## License

`clutch` uses the Apache License, Version 2.0. See [LICENSE](LICENSE) for
details.

Copyright (c) 2026 Lemon4ksan (Komolov Arsenii).
