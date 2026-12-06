<!--
If you are using AI to make this PR, fill in the below fields.
If purely human authored, use model-id `human`, no effort/prompt needed.

NOTE: please use "frontier" LLMs at high effort only. If you don't you cause the
maintainers more work having to review/redo. Report an issue instead if you
don't have access to these.
-->

model-id: unspecified
effort: low
prompt: find a bug in this repo to fix

## Description

Provide a concise summary of the change and its architectural rationale. Link any related issues below.

Fixes # (issue)

## Type of change

<!-- Remove unchecked -->

- [ ] Bug fix (non-breaking change which fixes an issue)
- [ ] New feature (non-breaking change which adds functionality)
- [ ] Breaking change (fix or feature that breaks backwards compatibility)
- [ ] Performance improvement
- [ ] Refactoring (no functional changes)
- [ ] Documentation update

## Checklist

- [ ] Formatting, SPDX headers, C11 shims, typechecks, and full test suites pass (`just fmt-check`, `just license-check`, `just shim-check`, `just clang-fmt-check`, `just check`, `just test`)
- [ ] G-CRAP ratchet and SLOC/smell ratchet pass (`just sloc-ratchet`, `just ratchet`)
- [ ] Modified `.md` files pass prose, 80-column wrap, and format checks (`goosemarklint check .` and `goosemarklint fmt --check .`)
- [ ] Pure library facade (`clutch.goose`, `core/*`, `split/*`) stays isolated from OS/CLI FFI (`cli.goose`, `cli.build`, `sys/*`, `shim/*`, `driver/*`, `cmd/*`)
- [ ] Path handling uses overflow-safe `PathRef` + `PathOverflowArena` in Goose and heap-fallback buffers in C11 shims (no silent truncation)
- [ ] Commits follow Conventional Commits (`feat:`, `fix:`, `refactor:`, `perf:`, `chore:`) with a linear Git history (no merge commits)
- [ ] Breaking changes include `!` in the commit prefix (`feat!:`) or a `BREAKING CHANGE:` footer for `release-please`

## How has this been tested?

List the verification commands executed and their results:

```bash
just fmt-check
just license-check
just shim-check
just clang-fmt-check
just check
just test
just sloc-ratchet
just ratchet
```
