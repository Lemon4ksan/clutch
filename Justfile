# Task runner recipes for clutch

set windows-shell := ["powershell.exe", "-NoLogo", "-ExecutionPolicy", "Bypass", "-Command"]

# List available recipes
default:
    @just --list

# Build the native clutch CLI binary
[unix]
build:
    mkdir -p bin
    goose build -O2 -o bin/clutch bin.goose

[windows]
build:
    New-Item -ItemType Directory -Force -Path bin | Out-Null
    goose build --cc gcc -O2 -o bin/clutch.exe bin.goose

# Typecheck library facade, CLI entrypoints (when present), and test files
[unix]
check:
    goose check clutch.goose
    if [ -f clutch_cli.goose ]; then goose check clutch_cli.goose; fi
    if [ -f bin.goose ]; then goose check bin.goose; fi
    for f in tests/unit/*.goose tests/integration/*.goose; do [ -f "$f" ] || continue; goose check "$f" || exit $?; done

[windows]
check:
    goose check clutch.goose; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    if (Test-Path clutch_cli.goose) { goose check clutch_cli.goose; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } }
    if (Test-Path bin.goose) { goose check bin.goose; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } }
    'tests/unit','tests/integration' | Where-Object { Test-Path $_ } | ForEach-Object { Get-ChildItem -Path $_ -Filter *.goose } | ForEach-Object { goose check $_.FullName; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } }

# Run unit and integration test suites via goose-lit
[unix]
test *pattern="":
    if [ ! -f bin/clutch ]; then just build; fi
    if [ -z "{{pattern}}" ]; then goose-lit tests; elif [ -e "{{pattern}}" ]; then goose-lit "{{pattern}}"; else goose-lit tests --filter "{{pattern}}"; fi

[windows]
test *pattern="":
    if (-not (Test-Path bin/clutch.exe)) { just build; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } }
    if ("{{pattern}}" -eq "") { goose-lit tests } elseif (Test-Path "{{pattern}}") { goose-lit "{{pattern}}" } else { goose-lit tests --filter "{{pattern}}" }; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# Format all Goose source files
fmt:
    goose format .

# Verify Goose source formatting without modifying files
fmt-check:
    goose format --check .

# Check LICENSE, NOTICE, and SPDX Apache-2.0 source headers
[unix]
license-check:
    if command -v goose-dev >/dev/null 2>&1; then goose-dev licensing --check --check-license-files; else uvx --from git+https://github.com/Lemon4ksan/goose-dev.git@v0.1.0 goose-dev licensing --check --check-license-files; fi

[windows]
license-check:
    if (Get-Command goose-dev -ErrorAction SilentlyContinue) { goose-dev licensing --check --check-license-files } else { uvx --from git+https://github.com/Lemon4ksan/goose-dev.git@v0.1.0 goose-dev licensing --check --check-license-files }; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# Apply missing SPDX Apache-2.0 source headers
[unix]
license-fix:
    if command -v goose-dev >/dev/null 2>&1; then goose-dev licensing --fix; else uvx --from git+https://github.com/Lemon4ksan/goose-dev.git@v0.1.0 goose-dev licensing --fix; fi

[windows]
license-fix:
    if (Get-Command goose-dev -ErrorAction SilentlyContinue) { goose-dev licensing --fix } else { uvx --from git+https://github.com/Lemon4ksan/goose-dev.git@v0.1.0 goose-dev licensing --fix }; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }

# Format C11 shims with clang-format when installed
[unix]
clang-fmt:
    if command -v clang-format >/dev/null 2>&1; then clang-format -i shim/*.c shim/*.h; else echo "clang-format not found; skipping"; fi

[windows]
clang-fmt:
    if (Get-Command clang-format -ErrorAction SilentlyContinue) { Get-ChildItem shim\*.c, shim\*.h | ForEach-Object { clang-format -i $_.FullName; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } } } else { Write-Host "clang-format not found; skipping" }

# Verify C11 shim formatting with clang-format when installed
[unix]
clang-fmt-check:
    if command -v clang-format >/dev/null 2>&1; then clang-format --dry-run --Werror shim/*.c shim/*.h; else echo "clang-format not found; skipping"; fi

[windows]
clang-fmt-check:
    if (Get-Command clang-format -ErrorAction SilentlyContinue) { Get-ChildItem shim\*.c, shim\*.h | ForEach-Object { clang-format --dry-run --Werror $_.FullName; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } } } else { Write-Host "clang-format not found; skipping" }

# Syntax- and warning-check native C11 shims with -Wall -Wextra -Werror
[unix]
shim-check:
    if command -v gcc >/dev/null 2>&1; then gcc -std=c11 -Wall -Wextra -Werror -fsyntax-only shim/proc.c shim/fs.c; fi
    if command -v clang >/dev/null 2>&1; then clang -std=c11 -Wall -Wextra -Werror -fsyntax-only shim/proc.c shim/fs.c; fi
    if ! command -v gcc >/dev/null 2>&1 && ! command -v clang >/dev/null 2>&1; then echo "No C compiler (gcc or clang) found" >&2; exit 1; fi

[windows]
shim-check:
    gcc -std=c11 -Wall -Wextra -Werror -fsyntax-only shim/proc.c shim/fs.c; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    $cl = Get-Command clang -ErrorAction SilentlyContinue; $gc = Get-Command gcc -ErrorAction SilentlyContinue; if ($cl -and $gc) { $mr = Split-Path (Split-Path $gc.Source); if (Test-Path "$mr\x86_64-w64-mingw32") { clang --target=x86_64-w64-mingw32 --sysroot="$mr" -std=c11 -Wall -Wextra -Werror -fsyntax-only shim/proc.c shim/fs.c; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } } }

# Run full local CI gate (formatting, licensing, C shims, typecheck, build, tests)
ci: fmt-check license-check shim-check check build test

# Lint and format-check Python tooling with Ruff (when tools/ exists)
[unix]
lint:
    if [ -d tools ]; then ruff check tools/ && ruff format --check tools/; else echo "no tools/ directory; skipping ruff"; fi

[windows]
lint:
    if (Test-Path tools) { ruff check tools/; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }; ruff format --check tools/; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } } else { Write-Host "no tools/ directory; skipping ruff" }

# Lint Markdown documentation with goosemarklint
md-lint *paths=".":
    goosemarklint check {{ paths }}

# Format Markdown documentation with goosemarklint
md-fmt *paths=".":
    goosemarklint fmt {{ paths }}

# Verify Markdown formatting without modifying files
md-fmt-check *paths=".":
    goosemarklint fmt --check {{ paths }}

# Configure git to use repository pre-commit hooks
install-hooks:
    git config core.hooksPath .githooks

# Run static cycles-vs-SLOC scan with Goose compiler smells breakdown
sloc target=".":
    goose-lit sloc "{{ target }}" --smells

# Enforce SLOC, anti-packing, and compiler-smell ratchet against .lit/sloc-baseline
sloc-ratchet:
    goose-lit sloc . --baseline .lit/sloc-baseline --check-packing --check-smells --sloc-delta 0

# Save static SLOC baseline (preserves existing RDTSC scope cycles)
sloc-save:
    goose-lit sloc . --bce --bce-entry bin.goose --check-packing --save-baseline .lit/sloc-baseline

# Enforce G-CRAP regression ratchet against .lit/baseline
ratchet:
    goose-lit crap . --baseline .lit/baseline --delta 5.0

# Run static G-CRAP complexity radar
crap target="." threshold="25.0":
    goose-lit crap "{{ target }}" --threshold {{ threshold }}

# Enforce unified G-CRAP gate on a file
gate target max_gcrap="25":
    goose-lit gate "{{ target }}" {{ max_gcrap }}
