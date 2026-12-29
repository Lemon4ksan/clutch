# clutch

<p>
  <a href="https://github.com/Lemon4ksan/clutch/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/Lemon4ksan/clutch/ci.yml?branch=main&style=flat-square" alt="CI"></a>
  <a href="https://github.com/Lemon4ksan/clutch/releases"><img src="https://img.shields.io/github/v/release/Lemon4ksan/clutch?style=flat-square" alt="Release"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache%202.0-lightgrey.svg?style=flat-square" alt="License"></a>
  <a href="https://github.com/aardappel/goose"><img src="https://img.shields.io/badge/goose-v2026.5+-1f2328.svg?style=flat-square" alt="Goose"></a>
</p>

Parallel C-backend shard compiler, content-addressed `.o` cache, bloat profiler, portable C/CMake exporter, and DLL module manager for unmodified `goose v2026.5+`.

<p>
  <img src=".github/assets/anser-rss-dark.svg#gh-dark-mode-only" alt="clutch vs monolithic compiler peak worker RSS on anser" width="700">
  <img src=".github/assets/anser-rss-light.svg#gh-light-mode-only" alt="clutch vs monolithic compiler peak worker RSS on anser" width="700">
</p>

`clutch` sits between `goose` and your C compiler (`mingw-clang`, `clang`, `gcc`, `clang-cl`, `msvc`) without patching `goose`. It splits monolithic generated C into canonicalized namespace shards, compiles them in parallel under RAM-aware limits, caches `.o` files by SHA-256 content key, and links via `@objs.rsp`.

## Install and quick start

Download prebuilt binaries (`linux-x86_64`, `macos-arm64`, `windows-x86_64`) from [Releases](https://github.com/Lemon4ksan/clutch/releases) or build from source:

```bash
just build
./bin/clutch doctor
```

Use directly with zero configuration (`clutch.toml` is optional):

```bash
clutch build -O2 cli/main.goose
clutch build --frontend goosew --c-units 8 -O0 cli/main.goose
clutch run -O0 cli/main.goose -- --help
GOOSE_CC=clutch goose-lit tests/lit
```

## Capabilities and commands

| Command | Purpose |
| :--- | :--- |
| `clutch build [opts] <file.goose>` | Split generated C, compile shards in parallel with `.o` caching, and link (`-O0`..`-O3`, `-Os`, `-Oz`, `--opt`, `--debug-ns`, `--san`, `--lto`). |
| `clutch run [opts] <file.goose> [-- args]` | Build to cached binary under `$GOOSE_HOME/clutch/run/` and execute it. |
| `clutch init [--force]` | Write a starter `clutch.toml`. |
| `clutch bloat [--last \| --diff a.json b.json]` | Per-namespace C size, `.text`/`.rodata`, compile time, peak RSS, and specialization report. |
| `clutch export <file.goose> -o <dir>` | Export standalone C11 project with `CMakeLists.txt`, `Makefile`, `compile_commands.json` (`--lib static\|shared`). |
| `clutch dll <build\|status\|clean>` | Manage Level 2 precompiled `--shared` Goose modules keyed by source tree hash. |
| `clutch cache <status\|prune\|clear>` | Inspect or prune the content-addressed `.o` shard cache. |
| `clutch doctor` | Print resolved `GOOSE_HOME`, `goose`, compiler, linker, CPUs, and RAM. |

## Measured builds

Windows 10 (12-thread Ryzen 5 5500U, 15.3 GB RAM), `--cc mingw-clang`:

| Target | Mode | Generated C | Shards | Timing | Peak worker RSS | Warm C compile |
| :--- | :--- | ---: | ---: | ---: | ---: | ---: |
| `goose-wing` test suite | `-O0` | 10.4 MB | 19-27 | 2.23-2.77 s compile+link | 120-128 MB | 3/27 hits |
| `chimera` (`main.goose`) | `-O2` | 28.6 MB | 25 | 0.66 s split, 96 ms link | 292 MB | 0 ms (25/25) |
| `anser` (`cli/main.goose`) | `-O2` | 302.6 MB | 119 | 6.67 s split, 370 ms link | 424 MB | 0 ms (119/119) |

<details>
<summary>Optional <code>clutch.toml</code> and environment overrides</summary>

```toml
[build]
max_shard_mb = 4
coalesce_kb = 64
c_units = 0         # 0 = auto (for --frontend goosew)
jobs = 0            # 0 = auto
lto = "none"        # "none" or "thin"
cache_max_gb = 4
cache_max_days = 14

[toolchain]
cc = "auto"         # auto, mingw-clang, clang, gcc, clang-cl, msvc
frontend = "goose"  # goose, goosew, auto, or path

[profile.dev]
"*" = { opt = "O2" }
"anser*" = { opt = "O0", debug = true }
```

Overrides: `CLUTCH_REAL_CC`, `CLUTCH_FRONTEND`, `CLUTCH_C_UNITS`, `CLUTCH_PROFILE`, `CLUTCH_OPT`, `CLUTCH_JOBS`, `CLUTCH_LTO`, `CLUTCH_CACHE_DIR`, `CLUTCH_CACHE_MAX_GB`, `CLUTCH_CACHE_MAX_DAYS`. Optimization precedence: `--c-opt` > `CLUTCH_OPT` > explicit `-O*`/`/O*` > `goose` `-O2` default.

Library consumers importing `clutch` from a root `.goose` file also declare `goose_core` (`github.com/Lemon4ksan/goose-core@v0.1.0`) and `toml` (`github.com/Lemon4ksan/goose-toml@v0.1.0`).

</details>

## Documentation

- [CONTRIBUTING.md](CONTRIBUTING.md)
- [SECURITY.md](SECURITY.md)

## License

Apache License 2.0. See [LICENSE](LICENSE).

Copyright (c) 2026 Lemon4ksan (Komolov Arsenii).
