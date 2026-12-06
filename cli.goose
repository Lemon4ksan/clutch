// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Internal CLI facade for clutch (attaches `cli.build` C11 shims and dispatches CLI / --cc modes).
namespace clutch_cli;

import std;
import os;
import core.bytes;
import core.path;
import core.hash;
import core.config;
import split.scanner;
import split.canon;
import split.type_closure;
import split.partition;
import split.emit;
import sys.proc;
import sys.fs;
import driver.argv;
import driver.toolchain;
import driver.cache;
import driver.pool;
import driver.linker;
import cmd.cache_cmd;
import cmd.dll_cmd;
import cmd.build_cmd;
import cmd.bloat_cmd;
import cmd.export_cmd;

const CLUTCH_VERSION: const u8[:] = "clutch 0.1.0";

fn print_usage() {
    write_stdout("clutch 0.1.0 - modular C-backend, shard cache, and build toolkit for Goose\n\n");
    write_stdout("Usage:\n");
    write_stdout("  clutch build [clutch-opts] <file.goose> [goose-build-opts...]\n");
    write_stdout("  clutch bloat [--last | --from-c main.c | <file.goose>] [--sort text|time|rodata|cbytes|rss|fns] [--table|--json|--md]\n");
    write_stdout("  clutch export <file.goose> -o <out_dir> [--lib static|shared] [--max-shard-mb N]\n");
    write_stdout("  clutch dll <build|status|clean> [name] [--force] [--dll-debug] [--cc <cc>]\n");
    write_stdout("  clutch cache <status|prune [--max-gb N] [--max-days D]|clear>\n");
    write_stdout("  clutch doctor\n");
    write_stdout("  clutch version | help\n\n");
    write_stdout("Also works transparently as GOOSE_CC=clutch or via per-ABI shims under GOOSE_HOME/clutch/shims/.\n");
}

fn is_known_subcommand(s: const u8[:]) -> bool {
    return s == "build" || s == "bloat" || s == "export" || s == "dll" ||
        s == "cache" || s == "doctor" || s == "version" || s == "--version" ||
        s == "help" || s == "--help" || s == "-h";
}

fn is_compiler_shim_name(base_lower: const u8[:]) -> bool {
    return base_lower == "cl" || base_lower == "clang-cl" || base_lower == "clang" ||
        base_lower == "clang++" || base_lower == "gcc" || base_lower == "g++" || base_lower == "c++";
}

fn run_main_args(all_args: const u8[:][:]) -> i32 {
    let argv0: const u8[:]    = if all_args.len > 0 { all_args[0] } else { "clutch" };
    let rest:  const u8[:][:] = if all_args.len > 1 { all_args[1..] } else { all_args[all_args.len..] };

    var intercept_env: u8[>..] = [];
    let env_intercept = env("CLUTCH_INTERCEPT", intercept_env) && intercept_env[..] == "1";

    var base0: u8[..128] = [];
    base_name_lower_no_exe(argv0, base0);
    if env_intercept || is_compiler_shim_name(base0[..]) {
        return run_intercept(argv0, rest);
    }

    if rest.len == 0 {
        print_usage();
        return 0;
    }

    let sub = rest[0];
    // Handle `GOOSE_CC=clutch`: `goose` invokes `clutch --version` or `clutch -O2 ... main.c`.
    if !is_known_subcommand(sub) {
        return run_intercept(argv0, rest);
    }
    if sub == "--version" {
        // When `GOOSE_CC=clutch`, `goose` probes `clutch --version` to identify the real compiler.
        var gc_env: u8[>..] = [];
        if env("CLUTCH_REAL_CC", gc_env) && gc_env.len > 0 {
            return run_intercept(argv0, rest);
        }
        write_stdout(CLUTCH_VERSION);
        write_stdout("\n");
        return 0;
    }

    let sub_args = if rest.len > 1 { rest[1..] } else { rest[rest.len..] };
    if sub == "build" {
        return cmd_build(sub_args);
    }
    if sub == "bloat" {
        return cmd_bloat(sub_args);
    }
    if sub == "export" {
        return cmd_export(sub_args);
    }
    if sub == "dll" {
        return cmd_dll(sub_args);
    }
    if sub == "cache" {
        return cmd_cache(sub_args);
    }
    if sub == "doctor" {
        return cmd_doctor(sub_args);
    }
    if sub == "version" {
        write_stdout(CLUTCH_VERSION);
        write_stdout("\n");
        return 0;
    }
    print_usage();
    return 0;
}
