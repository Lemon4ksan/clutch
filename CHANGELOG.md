# Changelog

All notable changes to `clutch` are documented in this file.

The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and `clutch` adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.1.0] - 2026-12-06

### Added

- **Modular C splitter (`split/`)**:
  - Zero-copy C lexical scanner and Goose C section/declaration parser (`split/scanner.goose`), isolating standalone and separate runtimes, `#if GS_SIMD` guards, `#line` directives, `dllexport`, and `gs_dl*` blocks.
  - Content-addressed constant canonicalization (`gs_kc_*`, `gs_kf_*`, `gs_kl_*`) and cross-TU packed struct naming (`split/canon.goose`).
  - Two-pass content-hashed generic specialization canonicalization (`*_ks_<hex16>`, `split/spec_canon.goose`) so renumbered specializations reuse shard cache entries across separate executables and `goose-lit` tests (verified `3/27` cross-test shard cache hits between 10.4 MB `http1_test.c` and `compat_vendor_hostile_test.c`).
  - `O(V+E)` transitive `tdecls` type closure (`split/type_closure.goose`), sticky power-of-2 byte-budget namespace partitioning and tiny-namespace coalescing (`split/partition.goose`), and single-buffer streaming shard emission (`split/emit.goose`).
- **Parallel compiler driver and object cache (`driver/`)**:
  - Dual-style (`cc` and `msvc`) argument parser (`driver/argv.goose`), compiler/linker/shim discovery for `mingw-clang`, `clang`, `gcc`, `clang-cl`, and `msvc` (`driver/toolchain.goose`), and RAM-aware parallel compilation pool (`driver/pool.goose`).
  - Content-addressed `.o` shard cache under `$GOOSE_HOME/clutch/cache` keyed by toolchain ID, compile flags, `common_rt.h` SHA-256, and shard SHA-256 (`driver/cache.goose`), plus `@objs.rsp` linking and thin LTO support via `lld` (`driver/linker.goose`).
- **CLI subcommands (`cli.goose`, `cmd/`)**:
  - `clutch build` with direct optimization flags (`-O0`..`-O3`, `-Os`, `-Oz`, `-Og`, `/Od`, `/O1`, `/O2`), `--opt`, `--debug-ns`, `--san`, `--profile`, `--lto`, `-j`/`--jobs`, `--report`, and transparent `GOOSE_CC=clutch` / compiler-shim interception.
  - `clutch run` for cached execution under `$GOOSE_HOME/clutch/run/` with `--` argument forwarding and exit code propagation.
  - `clutch init [--force]` for generating a starter `clutch.toml`.
  - `clutch bloat` with `--last`, `--from-c <file.c>`, `--diff <before.json> <after.json>`, `--table`/`--md`/`--json`, `--sort`, and `--top` reporting per-namespace C bytes, `.text`/`.rodata` sizes, compile time, peak RSS, and generic specialization families.
  - `clutch export` to generate standalone multi-file C11 projects with `CMakeLists.txt`, `Makefile`, `compile_commands.json`, and `--lib static|shared` targets.
  - `clutch dll <build|status|clean>` for Level 2 `[[dll]]` precompiled shared-library module caching.
  - `clutch cache <status|prune|clear>`, `clutch doctor`, `clutch version`, and per-subcommand `--help`/`-h`.
- **Configuration, path safety, and C11 shims (`core/`, `shim/`, `sys/`)**:
  - Upward `clutch.toml` discovery, `[profile.*]` specificity matching, and `CLUTCH_*` environment overrides (`core/config.goose`).
  - Overflow-safe `PathRef` + `PathOverflowArena` path storage (`core/path.goose`), FNV-1a and streaming SHA-256 (`core/hash.goose`), and zero-copy byte helpers (`core/bytes.goose`).
  - Cross-platform C11 shims (`shim/common.h`, `shim/proc.c`, `shim/fs.c`) for Windows, Linux, and macOS process pools, peak RSS measurement, atomic file operations, directory traversal, and COFF/BigObj, ELF64, and Mach-O 64 object section parsing.
- **Repository tooling, CI/CD, and tests**:
  - Unit tests (`tests/unit/`: `canon_type_test`, `core_test`, `driver_test`, `scanner_test`, `spec_canon_test`, `split_emit_test`, `sys_test`) and integration tests (`tests/integration/`: `bloat_test`, `cli_ux_test`, `dll_test`, `export_test`, `parity_test`), verified on Windows x86_64 and Linux x86_64.
  - GitHub Actions CI (`.github/workflows/ci.yml`) and release packaging (`.github/workflows/release.yml`) across Linux `x86_64`, macOS `arm64`, and Windows `x86_64` with `SHA256SUMS.txt`.
  - Apache-2.0 licensing (`LICENSE`, `NOTICE`, `tools/licensing.py`), `Justfile` recipes, `.clangd`, `.clang-format`, `.editorconfig`, `.gitattributes`, `.vscode/`, `pyproject.toml`, `README.md`, `CONTRIBUTING.md`, and `SECURITY.md`.

[0.1.0]: https://github.com/Lemon4ksan/clutch/releases/tag/v0.1.0
