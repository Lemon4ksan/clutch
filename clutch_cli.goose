// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Internal CLI facade for clutch (attaches `clutch_cli.build` C11 shims and dispatches CLI / --cc modes).
namespace clutch_cli;

import std;
import os;
import goose_core from "github.com/Lemon4ksan/goose-core@v0.1.0";
import toml from "github.com/Lemon4ksan/goose-toml@v0.1.0";
import cli from "github.com/Lemon4ksan/goose-cli@v0.1.0";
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
import driver.goosew_driver;
import cmd.cache_cmd;
import cmd.dll_cmd;
import cmd.build_cmd;
import cmd.bloat_cmd;
import cmd.export_cmd;
import cmd.init_cmd;

const CLUTCH_VERSION: const u8[:] = "clutch 0.2.2"; // x-release-please-version

fn print_usage() {
    write_stdout(CLUTCH_VERSION);
    write_stdout(" - modular C-backend, shard cache, and build toolkit for Goose\n\nUsage:\n  clutch build [clutch-opts] <file.goose> [goose-build-opts...]\n  clutch run [clutch-opts] <file.goose> [goose-build-opts...] [-- <prog-args...>]\n  clutch init [--force]\n  clutch bloat [--last | --from-c main.c | <file.goose>] [--sort text|time|rodata|cbytes|rss|fns] [--table|--json|--md]\n  clutch export <file.goose> -o <out_dir> [--lib static|shared] [--max-shard-mb N]\n  clutch dll <build|status|clean> [name] [--force] [--dll-debug] [--cc <cc>]\n  clutch cache <status|prune [--max-gb N] [--max-days D]|clear>\n  clutch doctor\n  clutch version | help\n\nRun `clutch <subcommand> --help` for subcommand options.\nAlso works transparently as GOOSE_CC=clutch or via per-ABI shims under GOOSE_HOME/clutch/shims/.\nNote: `clutch --version` passes through to the real compiler for GOOSE_CC=clutch; use `clutch version` for clutch's own version.\n");
}

fn is_env_intercept() -> bool {
    var v: u8[>..] = [];
    return env("CLUTCH_INTERCEPT", v) && v[..] == "1";
}

fn is_known_subcommand(s: const u8[:]) -> bool {
    return s == "build" || s == "run" || s == "init" || s == "bloat" || s == "export" ||
        s == "dll" || s == "cache" || s == "doctor" || s == "version" ||
        s == "help" || s == "--help" || s == "-h";
}

fn is_compiler_shim_name(base_lower: const u8[:]) -> bool {
    return base_lower == "cl" || base_lower == "clang-cl" || base_lower == "clang" ||
        base_lower == "clang++" || base_lower == "gcc" || base_lower == "g++" || base_lower == "c++";
}

fn run_main_args(all_args: const u8[:][:]) -> i32 {
    let argv0: const u8[:]    = if all_args.len > 0 { all_args[0] } else { "clutch" };
    let rest:  const u8[:][:] = if all_args.len > 1 { all_args[1..] } else { all_args[all_args.len..] };

    var base0: u8[..128] = [];
    base_name_lower_no_exe(argv0, base0);
    if is_env_intercept() || is_compiler_shim_name(base0[..]) {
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

    let sub_args = if rest.len > 1 { rest[1..] } else { rest[rest.len..] };
    if sub == "build" {
        return cmd_build(sub_args);
    }
    if sub == "run" {
        return cmd_run(sub_args);
    }
    if sub == "init" {
        return cmd_init(sub_args);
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
