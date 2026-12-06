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
    if [ -f cli.goose ]; then goose check cli.goose; fi
    if [ -f bin.goose ]; then goose check bin.goose; fi
    for f in tests/unit/*.goose tests/integration/*.goose; do [ -f "$f" ] || continue; goose check "$f" || exit $?; done

[windows]
check:
    goose check clutch.goose; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    if (Test-Path cli.goose) { goose check cli.goose; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } }
    if (Test-Path bin.goose) { goose check bin.goose; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } }
    'tests/unit','tests/integration' | Where-Object { Test-Path $_ } | ForEach-Object { Get-ChildItem -Path $_ -Filter *.goose } | ForEach-Object { goose check $_.FullName; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } }

# Run unit and integration test suites matching a pattern
[unix]
test pattern="*_test.goose":
    if [ ! -f bin/clutch ]; then just build; fi
    for f in tests/unit/{{pattern}} tests/integration/{{pattern}}; do [ -f "$f" ] || continue; goose "$f" || exit $?; done

[windows]
test pattern="*_test.goose":
    if (-not (Test-Path bin/clutch.exe)) { just build; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } }
    'tests/unit','tests/integration' | Where-Object { Test-Path $_ } | ForEach-Object { Get-ChildItem -Path $_ -Filter "{{pattern}}" } | ForEach-Object { goose $_.FullName; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } }

# Format all Goose source files
fmt:
    goose format .

# Verify Goose source formatting without modifying files
fmt-check:
    goose format --check .

# Syntax- and warning-check native C11 shims with -Wall -Wextra -Werror
[unix]
shim-check:
    gcc -std=c11 -Wall -Wextra -Werror -fsyntax-only shim/proc.c shim/fs.c
    if command -v clang >/dev/null 2>&1; then clang -std=c11 -Wall -Wextra -Werror -fsyntax-only shim/proc.c shim/fs.c; fi

[windows]
shim-check:
    gcc -std=c11 -Wall -Wextra -Werror -fsyntax-only shim/proc.c shim/fs.c; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }
    $cl = Get-Command clang -ErrorAction SilentlyContinue; $gc = Get-Command gcc -ErrorAction SilentlyContinue; if ($cl -and $gc) { $mr = Split-Path (Split-Path $gc.Source); if (Test-Path "$mr\x86_64-w64-mingw32") { clang --target=x86_64-w64-mingw32 --sysroot="$mr" -std=c11 -Wall -Wextra -Werror -fsyntax-only shim/proc.c shim/fs.c; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE } } }
