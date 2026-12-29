// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// `clutch init [--force]`: create a starter clutch.toml in the current directory.
namespace clutch_cli;

import std;
import os;
import cli from "github.com/Lemon4ksan/goose-cli@v0.1.0";

const STARTER_CLUTCH_TOML: const u8[:] = "# clutch.toml - clutch build configuration\n# Run `clutch --help` or `clutch <cmd> --help` for CLI overrides.\n\n[build]\nmax_shard_mb = 4\ncoalesce_kb = 64\njobs = \"auto\"\n# default_profile = \"dev\"\nlto = \"none\"\n# keep_shards = false\n# cache_max_gb = 4\n# cache_max_days = 14\n\n[toolchain]\ncc = \"auto\"\n# frontend = \"goose\"\n# cc_flags = []\n# ld_flags = []\n\n[profile.dev]\n\"*\" = { opt = \"O2\", debug = false }\n\"app*\" = { opt = \"O0\", debug = true }\n\n[profile.asan]\n\"*\" = { opt = \"O1\", debug = true, sanitize = [\"address\", \"undefined\"] }\n\n# Optional Level 2 shared-library cache target:\n# [[dll]]\n# name = \"mylib\"\n# entry = \"src/mylib_api.goose\"\n# out_dir = \"build/dll\"\n# out_header = \"build/dll/mylib.h\"\n# watch_dirs = [\"src/mylib\"]\n# goose_flags = []\n";

fn print_init_help() {
    let opts: cli::OptionSpec[2] = [
        cli::OptionSpec { short: 'f', long: "force", summary: "Overwrite an existing clutch.toml", .. },
        cli::OptionSpec { short: 'h', long: "help", summary: "Show this help message", .. },
    ];
    let empty_cmds: cli::CommandSpec[0] = [];
    var out: u8[>..] = [];
    let _ = cli::format_usage(
        "clutch init",
        "[--force]",
        "Create a commented starter clutch.toml in the current directory.",
        empty_cmds[..],
        opts[..],
        out,
    );
    write_stdout(out[..]);
}

fn parse_init_args(args: const u8[:][:], force: bool&, show_help: bool&) -> bool {
    var sc = cli::new_scanner(0);
    loop {
        let tok = cli::next(sc, args);
        if tok.kind == cli::TokenKind.End { return true; }
        if tok.kind == cli::TokenKind.Positional && sc.after_double_dash { return true; }
        if cli::match_flag(tok, "help", 'h') {
            show_help = true;
            return true;
        }
        if cli::match_flag(tok, "force", 'f') && cli::expect_no_value(tok) == cli::Error.Ok {
            force = true;
            continue;
        }
        write_stderr("clutch init: unknown option: ");
        write_stderr(tok.raw);
        write_stderr("\nusage: clutch init [--force]\n");
        return false;
    }
}

fn cmd_init(args: const u8[:][:]) -> i32 {
    var force = false;
    var show_help = false;
    if !parse_init_args(args, force, show_help) {
        return 2;
    }
    if show_help {
        print_init_help();
        return 0;
    }

    if file_exists("clutch.toml") && !force {
        write_stderr("clutch init: clutch.toml already exists (pass --force to overwrite)\n");
        return 1;
    }

    if !write_file("clutch.toml", STARTER_CLUTCH_TOML) {
        write_stderr("clutch init: failed to write clutch.toml\n");
        return 1;
    }

    write_stdout("created clutch.toml\n");
    return 0;
}
