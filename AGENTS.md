# Agent rules and repository architecture

Rulebook for agents working in `clutch`. Keep this file under 13.5 KB.

## Architecture and package boundary

`clutch` sits between unmodified `goose v2026.5+` and the C compiler (`gcc`,
`clang`, `clang-cl`, `cl`) without patching or forking `goose`. Visibility is
organized through package facades and namespaces:

- Public library facade: [`clutch.goose`](clutch.goose) exports
  `namespace clutch;` (`core/*` now, plus `split/*` in later tasks). Keep
  pure Goose parser, hash, config, and splitter modules isolated from OS/CLI
  FFI bindings.
- Internal CLI facade and shims: `cli.goose`, `cli.build`, and `bin.goose`
  (added in later tasks) carry `namespace clutch_sys;` and
  `namespace clutch_cli;` without polluting `clutch.goose`.

Current modules:

- [`core/bytes.goose`](core/bytes.goose): zero-copy byte slice comparisons,
  substring and line scanning, ASCII trimming, integer parsing, decimal/hex/JSON
  formatting, wildcard glob matching, and slash normalization.
- [`core/hash.goose`](core/hash.goose): 64-bit FNV-1a and streaming FIPS 180-4
  SHA-256 (`sha256`, `sha256_hex`, `sha256_hex16`).
- [`core/config.goose`](core/config.goose): `clutch.toml` streaming parser,
  upward config discovery (`load_config`), `CLUTCH_*` environment overrides, and
  profile specificity matching (`resolve_ns_rule`).

## Goose language rules and memory discipline

- Data-stack memory model: Goose has no heap allocator, GC, or destructors.
  Fixed types (`T[k]`, `T[..k]`, fixed structs, `T[:]`) copy on `=` and in
  `for x in xs`. Growable arrays (`T[>..]`) live on compile-time data stacks.
  Multi-growable containers must use `root struct` and pass by reference
  (`ClutchConfig&`).
- Array element structs: structs stored inside `T[>..]` (`ProfileRule`,
  `DllTarget`) must contain fixed-size fields (`u8[..N]`, `i64`, `bool`, or
  arena offsets), never `u8[>..]` or `T[>..]`.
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
- Reuse [`core/bytes.goose`](core/bytes.goose) helpers instead of writing ad-hoc
  line loops, integer parsers, globs, or slash normalizers.
- Keep `// SPDX-License-Identifier: Apache-2.0` at the top of every `.goose`
  and `.c` file, and use Unix LF (`\n`) line endings.

## Verification gates

Format locally, and run Goose checks and tests on the remote laptop via
`laptop-run -- ...` (falling back locally only if `laptop` is unreachable):

```powershell
goose format --check .
laptop-run -- just check
laptop-run -- just test
```

## Commits and style

- Never patch or fork `goose`.
- Follow Conventional Commits (`feat:`, `fix:`, `refactor:`, `test:`, `chore:`)
  and keep history linear.
- Start replies with technical facts, use sentence-case headings and straight
  quotes, and keep `/.superpowers/` ignored in `.gitignore`.
