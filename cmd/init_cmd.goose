// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// `clutch init [--force]`: create a starter clutch.toml in the current directory.
namespace clutch_cli;

import std;
import os;

const STARTER_CLUTCH_TOML: const u8[:] = "# clutch.toml - clutch build configuration\n# Run `clutch --help` or `clutch <cmd> --help` for CLI overrides.\n\n[build]\nmax_shard_mb = 4\ncoalesce_kb = 64\njobs = \"auto\"\n# default_profile = \"dev\"\nlto = \"none\"\n# keep_shards = false\n\n[toolchain]\ncc = \"auto\"\n# cc_flags = []\n# ld_flags = []\n\n[profile.dev]\n\"*\" = { opt = \"O2\", debug = false }\n\"app*\" = { opt = \"O0\", debug = true }\n\n[profile.asan]\n\"*\" = { opt = \"O1\", debug = true, sanitize = [\"address\", \"undefined\"] }\n\n# Optional Level 2 shared-library cache target:\n# [[dll]]\n# name = \"mylib\"\n# entry = \"src/mylib_api.goose\"\n# out_dir = \"build/dll\"\n# out_header = \"build/dll/mylib.h\"\n# watch_dirs = [\"src/mylib\"]\n# goose_flags = []\n";

fn print_init_help() {
    write_stdout("Usage:\n  clutch init [--force]\n\nCreate a commented starter clutch.toml in the current directory.\n\nOptions:\n  --force      Overwrite an existing clutch.toml\n  -h, --help   Show this help message\n");
}

fn cmd_init(args: const u8[:][:]) -> i32 {
    var force = false;
    var i: i64 = 0;
    while i < args.len {
        let a = args[i];
        if a == "--" {
            break;
        }
        if a == "--help" || a == "-h" {
            print_init_help();
            return 0;
        }
        if a == "--force" || a == "-f" {
            force = true;
            i++;
            continue;
        }
        write_stderr("clutch init: unknown option: ");
        write_stderr(a);
        write_stderr("\nusage: clutch init [--force]\n");
        return 2;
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
