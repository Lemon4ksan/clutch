# Contributing to clutch

This document covers architectural invariants, repository layout, and
development workflows for `clutch`.

## Architectural invariants

`clutch` is written in [Goose](https://github.com/aardappel/goose) with small
C11 OS shims. Contributions must follow five rules:

1. Never patch or fork `goose`. `clutch` sits strictly between unmodified
   `goose v2026.5+` and the C compiler (`mingw-clang`, `clang`, `gcc`,
   `clang-cl`, `msvc`).
2. Keep the pure Goose library facade ([`clutch.goose`](clutch.goose), `core/*`,
   `split/*`) isolated from OS and CLI FFI bindings ([`clutch_cli.goose`](clutch_cli.goose),
   [`clutch_cli.build`](clutch_cli.build), `sys/*`, `shim/*`, `driver/*`, `cmd/*`).
3. Never silently truncate file paths. Use `PathRef` and `PathOverflowArena` in
   Goose structs and stack-with-heap-fallback buffers (`clutch_cstr`,
   `clutch_wstr`) in C11 shims.
4. Store only fixed-size fields (`u8[..N]`, `i64`, `bool`, `Span`, or `PathRef`)
   inside structs placed in growable arrays (`T[>..]`). Use `root struct` for
   containers holding multiple growable arrays and pass them by reference.
5. Keep C11 shims (`shim/*.c`, `shim/*.h`) warning-free under
   `-std=c11 -Wall -Wextra -Werror` on both GCC and Clang and formatted
   according to [`.clang-format`](.clang-format).

## Prerequisites

- Goose compiler `v2026.5+` on `PATH`.
- A C11 compiler (`gcc`, `clang`, or `msvc`).
- Python 3.10+ for [`tools/licensing.py`](tools/licensing.py).
- `just` for running recipes in [`Justfile`](Justfile).
- `clang-format` (optional) for C11 shim formatting checks.

## Repository layout

```text
clutch/
├── .githooks/          # Linear-history, lint, format, and goose-lit pre-commit hook
├── .github/            # CI, PR template check, issue forms, release-please, and release artifacts
├── cmd/                # CLI subcommands (build, run, init, bloat, export, dll, cache, doctor)
├── core/               # Byte helpers, PathRef/PathOverflowArena, FNV-1a/SHA-256, clutch.toml config
├── driver/             # Argv parsing, toolchain discovery, SHA-256 shard cache, worker pool, linker
├── shim/               # Portable C11 shims for process pool, RSS, filesystem, and COFF/ELF/Mach-O
├── split/              # Goose C scanner, constant/spec canonicalization, type closure, partitioner, emitter
├── sys/                # Goose FFI bindings over shim/
├── tests/              # Unit tests (tests/unit/) and end-to-end integration tests (tests/integration/)
└── tools/              # License and SPDX header verification (tools/licensing.py)
```

## Development and testing workflow

Install the repository git pre-commit hook once per clone:

```bash
just install-hooks
```

### 1. Full local CI gate

Run formatting, license verification, C11 shim warning checks, typechecking,
binary build, and all tests:

```bash
just ci
```

### 2. Formatting, lint, and license headers

Format Goose sources, verify Apache-2.0 license files and SPDX headers, and run
Ruff, Markdown, and `goose-lit` ratchets before committing:

```bash
just fmt
just fmt-check
just license-check
just lint
just md-lint README.md CONTRIBUTING.md SECURITY.md
just md-fmt-check README.md CONTRIBUTING.md SECURITY.md
just sloc-ratchet
just ratchet
```

If new source files are missing SPDX headers, run `just license-fix` (or
`python tools/licensing.py --fix`).

### 3. C11 shim checks

Syntax-check and format-check the native shims in `shim/`:

```bash
just shim-check
just clang-fmt-check
```

Run `just clang-fmt` to format `shim/*.c` and `shim/*.h` in place when
`clang-format` is installed.

### 4. Typechecking, building, and running tests

Typecheck all entrypoints and tests without compiling native binaries:

```bash
just check
```

Build the native CLI binary into `bin/clutch` (or `bin/clutch.exe` on Windows):

```bash
just build
```

Run all tests or filter by filename pattern:

```bash
just test
just test "scanner_test.goose"
just test "*bloat*"
```

## Coding standards

### Goose memory and slice rules

- Use `.=` to bind an element reference in place and `for &x in xs` when
  iterating structs to avoid copies.
- Never mutate a `(const u8[:])&` slice header parameter; return `(part, rest)`
  by value.
- Never re-bind a slice rooted in caller storage to static string data; return
  `s[s.len..]` for an empty subslice with matching provenance.
- Reuse helpers in [`core/bytes.goose`](core/bytes.goose) and
  [`core/path.goose`](core/path.goose) instead of duplicating parsers or path
  buffers.

### C11 shims and extern declarations

C11 shims live in `shim/` and are registered in [`clutch_cli.build`](clutch_cli.build) across
Windows, Linux, and macOS. Any edit to `shim/common.h`, `shim/proc.c`, or
`shim/fs.c` must pass `just shim-check` and `just clang-fmt-check` with zero
warnings or diffs.

### License headers

Every `.goose`, `.c`, `.h`, `.build`, and `.py` source file must start with the
Apache-2.0 SPDX header (`// SPDX-License-Identifier: Apache-2.0` and
`// Copyright (c) 2026 Lemon4ksan`, or `#` for Python). Use Unix LF (`\n`) line
endings as configured in [`.editorconfig`](.editorconfig) and
[`.gitattributes`](.gitattributes).

## Pull request checklist

- [ ] `just ci` passes cleanly.
- [ ] `just fmt-check` and `just license-check` report zero issues.
- [ ] `just shim-check` and `just clang-fmt-check` pass when `shim/` files
  change.
- [ ] `just sloc-ratchet`, `just ratchet`, `just lint`, `just md-lint`, and
  `just md-fmt-check` pass cleanly.
- [ ] New behavior is covered by unit tests in `tests/unit/` or integration
  tests in `tests/integration/`.
- [ ] Commit messages follow Conventional Commits (`feat:`, `fix:`, `refactor:`,
  `perf:`, `test:`, `docs:`, `chore:`).
