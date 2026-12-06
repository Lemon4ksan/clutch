# clutch

Modular C-backend driver, content-addressed `.o` shard cache, per-namespace build profiler, portable C/CMake exporter, and Level 2 DLL module manager for unmodified `goose v2026.5+`.

`clutch` sits between `goose` and the C compiler (`mingw-clang`, `clang`, `gcc`, `clang-cl`, `msvc`) without patching or forking `goose`. It splits Goose's monolithic generated C file into per-namespace (and byte-budget sub-sharded) C translation units, canonicalizes generated constant names so single-line edits do not shift downstream hashes, compiles shards in parallel with RAM-aware concurrency limits, caches compiled `.o` files by SHA-256 content key, and links via `@objs.rsp`.

## Features

- **Parallel shard compilation and low peak RSS**: splits monolithic C (`anser` 302.6 MB -> 119 shards in 6.7 s) so each compiler worker uses `< 450 MB` instead of 4+ GB.
- **Zero-config default mode**: works without `clutch.toml` via `clutch build` or `GOOSE_CC=clutch`.
- **Content-addressed shard cache**: SHA-256 keyed by `(toolchain_id, compile_flags, common_rt.h_sha256, shard_c_sha256)` under `$GOOSE_HOME/clutch/cache`. Pure shards that do not touch `GS_GL` are reused across separate executables and `goose-lit` tests.
- **Per-namespace optimization, debug, and sanitizer profiles**: compile heavy dependencies at `-O2` while debugging or sanitizing your target namespace at `-O0 -g` (`[profile.*]` in `clutch.toml`, or `--opt`, `--debug-ns`, `--san`).
- **Compile-time and binary bloat profiler (`clutch bloat`)**: reports per-namespace shard count, function count, C size, `.text`/`.rodata` section sizes (COFF/BigObj, ELF64, Mach-O 64), compile time, peak worker RSS, cache hit rate, and top generic specialization families.
- **Portable multi-file C export (`clutch export`)**: emits standalone multi-file C99/C11 (`include/common_rt.h`, `src/*.c`) with `CMakeLists.txt`, `Makefile`, and `compile_commands.json` for executables, static libraries (`--lib static`), and shared libraries (`--lib shared`).
- **Level 2 DLL module cache (`clutch dll`)**: builds and caches precompiled `--shared` Goose modules keyed by source tree hash, restoring previously built revisions on git branch switches without recompiling.

## Build and install

Requirements: `goose v2026.5+`, a C11 compiler (`gcc`, `clang`, or `msvc`), and optionally `just`.

```powershell
# Build bin/clutch.exe (Windows) or bin/clutch (Linux/macOS)
just build

# Verify environment, Goose version, and discovered C/C++/LLD toolchain
./bin/clutch doctor

# Run all unit and integration tests
just check
just test
```

Place `bin/clutch.exe` (or `bin/clutch`) on your `PATH` (for example `C:\dev\tools\bin\clutch.exe` on Windows or `~/.local/bin/clutch` on Linux/macOS).

## Quick start (no config file required)

```powershell
# Direct build (auto-selects mingw-clang on Windows if LLVM + MinGW are present, else clang/gcc)
clutch build -O2 -o bin/app.exe main.goose

# Force a specific compiler backend
clutch build --cc mingw-clang -O2 -o bin/anser.exe cli/main.goose
clutch build --cc gcc -O0 -o bin/dev.exe main.goose

# Per-namespace overrides directly from CLI
clutch build --opt "kiln=O2" --debug-ns "anser_ui" -o bin/anser.exe cli/main.goose

# Transparent drop-in via GOOSE_CC (accelerates `goose build` and `goose-lit`)
$env:GOOSE_CC = "clutch"
$env:CLUTCH_REAL_CC = "mingw-clang"
$env:CLUTCH_OPT = "O0"
goose-lit tests/lit
```

## Commands

| Command | Purpose |
| :--- | :--- |
| `clutch build [clutch-opts] <file.goose> [goose-opts...]` | Split, compile in parallel with caching, and link via `goose build`. |
| `clutch bloat [--last \| --from-c main.c \| <file.goose>]` | Per-namespace C size, `.text`/`.rodata`, compile time, RSS, and specialization report (`--sort time\|text\|rodata\|cbytes\|rss\|fns`, `--top N`, `--table\|--json\|--md`). |
| `clutch export <file.goose> -o <dir> [--lib static\|shared]` | Export standalone multi-file C project + `CMakeLists.txt` + `Makefile` + `compile_commands.json`. |
| `clutch dll <build\|status\|clean> [name] [--force] [--dll-debug]` | Build, inspect, restore, or clean Level 2 precompiled DLL targets from `clutch.toml`. |
| `clutch cache <status\|prune [--max-gb N] [--max-days D]\|clear>` | Inspect or prune the content-addressed `.o` shard cache. |
| `clutch doctor` | Print resolved `GOOSE_HOME`, `clutch.toml`, `goose`, compiler, linker, shims, CPU, and RAM. |

## Optional `clutch.toml`

`clutch` searches upward from the working directory for `clutch.toml` (all sections are optional):

```toml
[build]
max_shard_mb = 4
coalesce_kb = 64
jobs = 0          # 0 = auto (capped by CPUs and available RAM)
lto = "none"      # "none" or "thin" (requires clang/mingw-clang/clang-cl + lld)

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

Environment overrides: `CLUTCH_REAL_CC`, `CLUTCH_PROFILE`, `CLUTCH_OPT`, `CLUTCH_JOBS`, `CLUTCH_LTO`, `CLUTCH_CACHE_DIR`.

## Observed real-world measurements

Measured on Windows 10 (12-thread Ryzen 5 5500U, 15.3 GB RAM) with `--cc mingw-clang -O2`:

| Target | Generated C | Shards | Split time | Peak worker RSS | `.text` / `.rodata` | Link time (`ld.lld`) | Warm C compile |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `chimera` (`main.goose`) | 28.6 MB | 25 | 0.66 s | 292 MB | 3.58 MB / 357 KB | 96 ms | 0 ms (25/25 hits) |
| `anser` (`cli/main.goose`) | 302.6 MB | 119 (`kiln`: 64) | 6.67 s | 424 MB | 100.8 MB / 1.42 MB | 370 ms | 0 ms (119/119 hits) |

Monolithic compilation of `anser` previously spiked to 4–5.7 GB RSS in a single `clang`/`cc1` process.

## License

Apache License 2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
