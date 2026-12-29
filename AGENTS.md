# Agent rules and repository architecture

Rulebook for agents working in `clutch`. Keep this file under 13.5 KB.

## Architecture and package boundary

`clutch` sits between unmodified `goose v2026.5+` and the C compiler (`gcc`,
`clang`, `mingw-clang`, `clang-cl`, `cl`) without patching or forking `goose`.
Visibility is organized through package facades and namespaces:

- Public library facade: [`clutch.goose`](clutch.goose) exports
  `namespace clutch;` (`core/*` and `split/*`). Keep pure Goose parser, hash,
  path, config, and splitter modules isolated from OS/CLI FFI bindings.
- Internal CLI facade and shims: [`clutch_cli.goose`](clutch_cli.goose),
  [`clutch_cli.build`](clutch_cli.build), and [`bin.goose`](bin.goose) carry
  `namespace clutch_sys;` (`sys/*`, `shim/*`) and `namespace clutch_cli;`
  (`driver/*`, `cmd/*`) without polluting `clutch.goose`.
- Zed LSP configuration: [`.zed/settings.json`](.zed/settings.json) lists
  `["clutch.goose", "clutch_cli.goose", "bin.goose"]` as `entryFiles`. Keep every
  `.goose` module transitively imported by those entrypoints and check for zero
  `goose check` diagnostics.

Module map:

- [`core/bytes.goose`](core/bytes.goose): zero-copy byte slice comparisons,
  substring/line scanning, ASCII trimming, integer parsing, decimal/hex/JSON
  formatting, wildcard glob matching, and slash normalization.
- [`core/path.goose`](core/path.goose): overflow-safe `PathRef` (inline up to
  256 B) and `PathOverflowArena` spill storage (up to 65,536 B) so file paths
  are never silently truncated.
- [`core/hash.goose`](core/hash.goose): 64-bit FNV-1a and streaming FIPS 180-4
  SHA-256 (`sha256`, `sha256_hex`, `sha256_hex16`).
- [`core/config.goose`](core/config.goose): `clutch.toml` streaming parser,
  upward config discovery (`load_config`), `CLUTCH_*` environment overrides, and
  profile specificity matching (`resolve_ns_rule`).
- [`split/scanner.goose`](split/scanner.goose): zero-copy `Span` C lexical
  scanner and Goose C section/declaration parser (separate and standalone
  runtime, `#if GS_SIMD`, `#line`, `dllexport`, `gs_dl*`).
- [`split/canon.goose`](split/canon.goose): content-addressed constant
  canonicalizer (`gs_kc_*`, `gs_kf_*`, `gs_kl_*`) and cross-TU packed struct
  naming.
- [`split/spec_canon.goose`](split/spec_canon.goose): 2-pass content-hashed
  generic specialization canonicalizer (`*_ks_<hex16>`) so shifted
  specialization counters produce identical cross-target shard hashes.
- [`split/type_closure.goose`](split/type_closure.goose): O(V+E) transitive
  `tdecls` dependency graph (including forward decls, recursive types, and
  anonymous `enum` enumerators).
- [`split/partition.goose`](split/partition.goose): injective Goose namespace
  extractor (`ns_fn_g<len>`), sticky power-of-2 byte-budget sub-sharding, and
  tiny-namespace coalescing.
- [`split/emit.goose`](split/emit.goose): single-buffer streaming shard emitter
  (`common_rt.h`, `gs_runtime.c`, `gs_consts_*.c`, `gs_data.c`, per-shard
  filtered `tdecls`/`ext_protos`/`protos`/`fns`, `gs_entry.c`).
- [`shim/common.h`](shim/common.h), [`shim/proc.c`](shim/proc.c),
  [`shim/fs.c`](shim/fs.c), [`sys/proc.goose`](sys/proc.goose),
  [`sys/fs.goose`](sys/fs.goose): cross-platform C11 process pool with RSS
  accounting, atomic file ops, sorted directory walks, and COFF/BigObj/ELF64/
  Mach-O 64 object section reader.
- [`driver/argv.goose`](driver/argv.goose),
  [`driver/toolchain.goose`](driver/toolchain.goose),
  [`driver/cache.goose`](driver/cache.goose),
  [`driver/linker.goose`](driver/linker.goose),
  [`driver/pool.goose`](driver/pool.goose): dual-style (`cc`/`msvc`) argv
  parser, compiler/linker/shim discovery, SHA-256 `.o` cache, `@objs.rsp`
  linker, and RAM-aware parallel compiler pool.
- [`cmd/build_cmd.goose`](cmd/build_cmd.goose),
  [`cmd/bloat_cmd.goose`](cmd/bloat_cmd.goose),
  [`cmd/export_cmd.goose`](cmd/export_cmd.goose),
  [`cmd/export_native.goose`](cmd/export_native.goose),
  [`cmd/dll_cmd.goose`](cmd/dll_cmd.goose),
  [`cmd/cache_cmd.goose`](cmd/cache_cmd.goose),
  [`cmd/init_cmd.goose`](cmd/init_cmd.goose): CLI subcommands (`build`, `run`,
  `init`, `bloat` including `--diff`, `export`, `dll`, `cache`, `doctor`),
  per-subcommand `--help`, and transparent `--cc` / `GOOSE_CC` interception.
- [`tools/licensing.py`](tools/licensing.py), [`.clangd`](.clangd),
  [`.clang-format`](.clang-format), [`.editorconfig`](.editorconfig),
  [`.gitattributes`](.gitattributes): SPDX Apache-2.0 and `LICENSE`/`NOTICE`
  verification plus C11 shim editor and formatting config.
- [`version.txt`](version.txt),
  [`release-please-config.json`](release-please-config.json),
  [`.release-please-manifest.json`](.release-please-manifest.json),
  [`.github/workflows/release-please.yml`](.github/workflows/release-please.yml),
  [`.github/workflows/release-artifacts.yml`](.github/workflows/release-artifacts.yml),
  [`.github/workflows/ci.yml`](.github/workflows/ci.yml),
  [`.github/workflows/pr-template.yml`](.github/workflows/pr-template.yml),
  [`.github/actions/setup-goose/action.yml`](.github/actions/setup-goose/action.yml):
  `release-please` automated releases (do not maintain a manual changelog
  file), cross-platform release packaging, and GitHub CI/PR governance.
- [`.githooks/pre-commit`](.githooks/pre-commit),
  [`.litconfig`](.litconfig), [`.lit/baseline`](.lit/baseline),
  [`.lit/sloc-baseline`](.lit/sloc-baseline),
  [`.goosemarklint`](.goosemarklint): linear-history pre-commit hook
  (`just install-hooks`), `goose-lit` G-CRAP and SLOC/smell ratchets, and
  Markdown lint configuration.

## Goose language rules and memory discipline

- Data-stack memory model: Goose has no heap allocator, GC, or destructors.
  Fixed types (`T[k]`, `T[..k]`, fixed structs, `T[:]`) copy on `=` and in
  `for x in xs`. Growable arrays (`T[>..]`) live on compile-time data stacks.
  Multi-growable containers must use `root struct` and pass by reference
  (`ClutchConfig&`).
- Array element structs: structs stored inside `T[>..]` (`ProfileRule`,
  `DllTarget`, `DeclItem`, `ShardPlan`, `EmittedShard`, `ShardMeta`) must
  contain fixed-size fields (`u8[..N]`, `i64`, `bool`, `Span`, or `PathRef`),
  never `u8[>..]` or `T[>..]`.
- File paths: always use `PathRef` + `PathOverflowArena` in Goose structs and
  stack-with-heap-fallback buffers in C shims; never silently truncate paths.
- References and loops: use `.=` to bind an element reference in place and
  `for &x in xs` when iterating structs to avoid copies.
- Slice provenance:
  - Never mutate a `(const u8[:])&` slice header parameter; return
    `(line, rest)` by value.
  - Never re-bind a slice rooted in caller storage to static string data;
    return `s[s.len..]` for an empty subslice with matching root.
- Types and built-ins:
  - No integer suffixes (`1u64`), `usize`, or `isize`. Slice `.len` and indices
    use `i64`. Narrowing uses `as` (checked) or `as!` (unchecked).
  - `std` provides `min(a, b)`, `max(a, b)`, and `rotr(x, n)`.
  - `assert(cond)` takes one argument. `print` concatenates without spaces.
- Reuse [`core/bytes.goose`](core/bytes.goose) and
  [`core/path.goose`](core/path.goose) helpers instead of duplicating scanners
  or path buffers.
- Keep `// SPDX-License-Identifier: Apache-2.0` at the top of every `.goose`
  and `.c` file, leave `LICENSE` verbatim Apache-2.0, and use Unix LF (`\n`).

## Verification gates

Format locally, and run Goose checks, C shim warning checks, builds, and tests
on the remote laptop via `laptop-run -- ...` (falling back locally only if
`laptop` is unreachable):

```powershell
just fmt-check
just license-check
just lint
just clang-fmt-check
just md-lint README.md CONTRIBUTING.md SECURITY.md
just md-fmt-check README.md CONTRIBUTING.md SECURITY.md
laptop-run -- just shim-check
laptop-run -- just check
laptop-run -- just build
laptop-run -- just test
laptop-run --no-sync -- just ratchet
laptop-run --no-sync -- just sloc-ratchet
```

Or run the full local gate with `just ci`.

## Commits and style

- Never patch or fork `goose`.
- Follow Conventional Commits (`feat:`, `fix:`, `refactor:`, `test:`, `chore:`,
  `docs:`) and keep history linear.
- Keep `/.superpowers/` ignored in `.gitignore` and leave
  `docs/superpowers/.gitignore` untouched.
