// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Executable entry point for `clutch`.
import std;
import os;
import goose_core from "github.com/Lemon4ksan/goose-core@v0.1.0";
import toml from "github.com/Lemon4ksan/goose-toml@v0.1.0";
import cli from "github.com/Lemon4ksan/goose-cli@v0.1.0";
import clutch_cli from ".";

fn main() {
    let all_args = args();
    var view: (const u8[:])[>..] = [];
    for i in all_args.len {
        view.push(all_args[i]);
    }
    let rc = clutch_cli::run_main_args(view[..]);
    if rc != 0 {
        exit(rc);
    }
}
