# Security policy

## Supported versions

`clutch` is in `0.x`. Security fixes apply to the `main` branch and the latest
tagged release tracked in `version.txt`.

## Reporting a vulnerability

Do not open public GitHub issues or pull requests for suspected vulnerabilities.
Report security bugs through [GitHub Private Vulnerability
Reporting](https://github.com/Lemon4ksan/clutch/security/advisories/new).

Include the following details in your report:

- Affected subsystem and source file path (for example, `shim/proc.c`,
  `shim/fs.c`, `driver/cache.goose`, or `split/scanner.goose`).
- A minimal reproduction case (a `.goose` file, generated `.c` file,
  `clutch.toml`, or object file) and the exact `clutch` command that triggers
  the issue.
- The impact class: memory safety bug in C11 shims, command or argument
  injection, cache poisoning or path traversal, or parser crash on malformed
  inputs.

Reports receive an initial triage response within 7 days. Once a fix is verified
on `main`, an advisory is published upon release.

## Scope

The security boundary covers:

- Memory safety, UTF-8/UTF-16 path conversion, buffer bounds, and command-line
  quoting in C11 shims ([`shim/common.h`](shim/common.h),
  [`shim/proc.c`](shim/proc.c), [`shim/fs.c`](shim/fs.c)).
- Object file section size parsing (COFF/BigObj, ELF64, and Mach-O 64) in
  [`shim/fs.c`](shim/fs.c).
- SHA-256 cache key isolation, atomic file replacement, and cache directory
  bounds in [`driver/cache.goose`](driver/cache.goose) and
  [`cmd/dll_cmd.goose`](cmd/dll_cmd.goose).
- Toolchain discovery, compiler shim dispatch, and flag passthrough in
  [`driver/toolchain.goose`](driver/toolchain.goose),
  [`driver/argv.goose`](driver/argv.goose), and
  [`cmd/build_cmd.goose`](cmd/build_cmd.goose).
- C source scanning, shard emission, and export output path handling in `split/`
  and [`cmd/export_cmd.goose`](cmd/export_cmd.goose).

## Out of scope

- Code execution resulting from compiling or running untrusted `.goose` source
  files, `.build` sidecars, or `clutch.toml` configurations, since building and
  running user code invokes the configured compiler, linker, and built binaries
  by design.
- Denial of service requiring local administrator or root privileges on the host
  machine.
- Vulnerabilities in `goose` itself or external C toolchains (`gcc`, `clang`,
  `msvc`), which should be reported to their respective upstream projects.
