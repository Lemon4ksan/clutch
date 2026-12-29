// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// CLI handlers for `clutch cache status|prune|clear` and `clutch doctor`.
namespace clutch_cli;

import std;
import os;
import cli from "github.com/Lemon4ksan/goose-cli@v0.1.0";
import core.bytes;
import core.config;
import core.path;
import sys.proc;
import sys.fs;
import driver.argv;
import driver.toolchain;
import driver.cache;

fn format_size_mb(bytes: i64, out: u8[>..]&) {
    let mb_x10 = (bytes * 10) / (1024 * 1024);
    clutch::append_i64(out, mb_x10 / 10);
    out.push('.');
    clutch::append_i64(out, mb_x10 % 10);
    out.append(" MB");
}

fn print_cache_help() {
    let cmds: cli::CommandSpec[3] = [
        cli::CommandSpec { name: "status", summary: "Show cache directory and disk usage (default)" },
        cli::CommandSpec { name: "prune", summary: "Evict old entries (--max-gb N, --max-days D)" },
        cli::CommandSpec { name: "clear", summary: "Remove all cached objects and DLL artifacts" },
    ];
    let opts: cli::OptionSpec[1] = [
        cli::OptionSpec { short: 'h', long: "help", summary: "Show this help message", .. },
    ];
    var out: u8[>..] = [];
    let _ = cli::format_usage(
        "clutch cache",
        "<status|prune [--max-gb N] [--max-days D]|clear>",
        "Inspect, prune, or clear clutch's shard object and DLL caches.",
        cmds[..],
        opts[..],
        out,
    );
    write_stdout(out[..]);
}

fn print_doctor_help() {
    let empty_cmds: cli::CommandSpec[0] = [];
    let opts: cli::OptionSpec[1] = [
        cli::OptionSpec { short: 'h', long: "help", summary: "Show this help message", .. },
    ];
    var out: u8[>..] = [];
    let _ = cli::format_usage(
        "clutch doctor",
        "",
        "Inspect GOOSE_HOME, clutch.toml, Goose CLI, goosew, C toolchain, shims, CPUs, and RAM.",
        empty_cmds[..],
        opts[..],
        out,
    );
    write_stdout(out[..]);
}

fn cache_has_help(args: const u8[:][:]) -> bool {
    var sc = cli::new_scanner(0);
    loop {
        let tok = cli::next(sc, args);
        if tok.kind == cli::TokenKind.End { return false; }
        if sc.after_double_dash { return false; }
        if cli::match_flag(tok, "help", 'h') { return true; }
    }
}

fn try_apply_prune_flag(
    sc:       cli::Scanner&,
    args:     const u8[:][:],
    tok:      const cli::Token&,
    max_gb:   i64&,
    max_days: i64&,
) {
    let is_gb = cli::match_flag(tok, "max-gb");
    let is_days = cli::match_flag(tok, "max-days");
    if !is_gb && !is_days { return; }
    let v, err = cli::take_i64_range(sc, args, 0, 1000000);
    guard err == cli::Error.Ok else { return; }
    if is_gb { max_gb = v; } else { max_days = v; }
}

fn parse_prune_opts(args: const u8[:][:], max_gb: i64&, max_days: i64&) {
    var sc = cli::new_scanner(1);
    loop {
        let tok = cli::next(sc, args);
        if tok.kind == cli::TokenKind.End { break; }
        try_apply_prune_flag(sc, args, tok, max_gb, max_days);
    }
}

fn cmd_cache(args: const u8[:][:]) -> i32 {
    if cache_has_help(args) {
        print_cache_help();
        return 0;
    }
    var buf: u8[>..] = [];
    default_goose_home(buf);
    var cfg = clutch::ClutchConfig { .. };
    let _ = clutch::load_config(".", cfg);
    clutch::apply_env_overrides(cfg);

    var cache_root: u8[>..] = [];
    default_cache_root(buf[..], clutch::cfg_cache_dir(cfg), cache_root);

    let sub = if args.len > 0 { args[0] } else { "status" };
    if sub == "status" {
        var obj_n: i64 = 0;
        var obj_b: i64 = 0;
        var dll_n: i64 = 0;
        var dll_b: i64 = 0;
        cache_stats(cache_root[..], obj_n, obj_b, dll_n, dll_b);
        buf.clear();
        buf.append("cache root: ");
        buf.append(cache_root[..]);
        buf.append("\nobject shards: ");
        clutch::append_i64(buf, obj_n);
        buf.append(" (");
        format_size_mb(obj_b, buf);
        buf.append(")\nshared dll artifacts: ");
        clutch::append_i64(buf, dll_n);
        buf.append(" (");
        format_size_mb(dll_b, buf);
        buf.append(")\n");
        write_stdout(buf[..]);
        return 0;
    }

    if sub == "prune" {
        var max_gb:   i64 = cfg.cache_max_gb;
        var max_days: i64 = cfg.cache_max_days;
        parse_prune_opts(args, max_gb, max_days);
        var removed: i64 = 0;
        var freed:   i64 = 0;
        cache_prune(cache_root[..], max_gb * 1024 * 1024 * 1024, max_days * 86400, removed, freed);
        buf.clear();
        buf.append("pruned ");
        clutch::append_i64(buf, removed);
        buf.append(" file(s), freed ");
        format_size_mb(freed, buf);
        buf.push('\n');
        write_stdout(buf[..]);
        return 0;
    }

    if sub == "clear" {
        if !cache_clear(cache_root[..]) {
            write_stderr("clutch cache clear: failed to remove some cache files\n");
            return 1;
        }
        write_stdout("cache cleared\n");
        return 0;
    }

    write_stderr("usage: clutch cache <status|prune [--max-gb N] [--max-days D]|clear>\n");
    return 2;
}

fn append_doctor_goose_version(msg: u8[>..]&) -> i32 {
    var goose_ver: u8[>..] = [];
    var gv_argv:   u8[>..] = [];
    push_nul_arg(gv_argv, "goose");
    push_nul_arg(gv_argv, "version");
    let g_rc = clutch_sys::exec_argv_capture(gv_argv[..], goose_ver);
    let g_line, _ = clutch::take_next_line(goose_ver[..]);
    msg.append("  goose:       ");
    if g_rc == 0 && g_line.len > 0 {
        msg.append(clutch::trim_ascii(g_line));
    } else {
        msg.append("NOT FOUND on PATH");
    }
    msg.push('\n');
    return g_rc;
}

fn append_doctor_goosew(
    cfg:           const clutch::ClutchConfig&,
    goose_home:    const u8[:],
    self_exe_path: const u8[:],
    msg:           u8[>..]&,
) {
    var shims_dir: u8[>..] = [];
    shims_dir.append(goose_home);
    shims_dir.append("/clutch/shims");
    msg.append("  frontend:    ");
    let fe = clutch::cfg_frontend(cfg);
    msg.append(if fe.len > 0 { fe } else { "goose" });
    msg.append("\n  goosew:      ");
    var gw_path: u8[>..] = [];
    if resolve_goosew_binary(fe, goose_home, shims_dir[..], self_exe_path, gw_path) {
        var gw_ver: u8[>..] = [];
        probe_goosew_version_line(gw_path[..], gw_ver);
        msg.append(gw_path[..]);
        msg.append(" (");
        msg.append(gw_ver[..]);
        msg.append(")\n");
    } else {
        msg.append("not found (optional)\n");
    }
}

fn cmd_doctor(args: const u8[:][:]) -> i32 {
    if cache_has_help(args) {
        print_doctor_help();
        return 0;
    }
    var goose_home: u8[>..] = [];
    default_goose_home(goose_home);
    var self_p: u8[>..] = [];
    let _ = clutch_sys::self_exe(self_p);

    var cfg = clutch::ClutchConfig { .. };
    let found_cfg = clutch::load_config(".", cfg);
    clutch::apply_env_overrides(cfg);

    var msg: u8[>..] = [];
    msg.append("clutch doctor\n  self:        ");
    msg.append(self_p[..]);
    msg.append("\n  GOOSE_HOME:  ");
    msg.append(goose_home[..]);
    msg.append("\n  clutch.toml: ");
    msg.append(if found_cfg { "loaded\n" } else { "none (defaults)\n" });

    let g_rc = append_doctor_goose_version(msg);
    append_doctor_goosew(cfg, goose_home[..], self_p[..], msg);

    var tc = ResolvedToolchain { .. };
    var err: u8[>..] = [];
    if resolve_toolchain(clutch::cfg_cc(cfg), goose_home[..], self_p[..], tc, err) {
        msg.append("  toolchain:   ");
        msg.append(tc.abi_key[..]);
        msg.append(" (style=");
        msg.append(if tc.style == STYLE_MSVC { "msvc" } else { "cc" });
        msg.append(")\n  cc:          ");
        msg.append(clutch::path_ref_view(tc.cc_path, tc.path_arena));
        msg.append("\n  cxx:         ");
        let cxx_v = clutch::path_ref_view(tc.cxx_path, tc.path_arena);
        msg.append(if cxx_v.len > 0 { cxx_v } else { "none" });
        msg.append("\n  lld:         ");
        let lld_v = clutch::path_ref_view(tc.lld_path, tc.path_arena);
        msg.append(if lld_v.len > 0 { lld_v } else { "none" });
        msg.append("\n  cc_id:       ");
        msg.append(tc.cc_id[..]);
        msg.append("\n  shim_cc:     ");
        msg.append(clutch::path_ref_view(tc.shim_cc_path, tc.path_arena));
        msg.push('\n');
    } else {
        msg.append("  toolchain:   ERROR: ");
        msg.append(err[..]);
        msg.push('\n');
    }

    msg.append("  host CPUs:   ");
    clutch::append_i64(msg, clutch_sys::cpu_count());
    msg.append("\n  avail RAM:   ");
    clutch::append_i64(msg, clutch_sys::avail_mem_mb());
    msg.append(" MB\n");
    write_stdout(msg[..]);
    return if g_rc == 0 && err.len == 0 { 0 } else { 1 };
}
