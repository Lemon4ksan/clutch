// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// CLI handlers for `clutch cache status|prune|clear` and `clutch doctor`.
namespace clutch_cli;

import std;
import os;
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

fn cmd_cache(args: const u8[:][:]) -> i32 {
    var goose_home: u8[>..] = [];
    default_goose_home(goose_home);
    var cfg = clutch::ClutchConfig { .. };
    let _ = clutch::load_config(".", cfg);
    clutch::apply_env_overrides(cfg);

    var cache_root: u8[>..] = [];
    default_cache_root(goose_home[..], clutch::cfg_cache_dir(cfg), cache_root);

    let sub = if args.len > 0 { args[0] } else { "status" };
    if sub == "status" {
        var obj_n: i64 = 0;
        var obj_b: i64 = 0;
        var dll_n: i64 = 0;
        var dll_b: i64 = 0;
        cache_stats(cache_root[..], obj_n, obj_b, dll_n, dll_b);
        var msg: u8[>..] = [];
        msg.append("cache root: ");
        msg.append(cache_root[..]);
        msg.append("\nobject shards: ");
        clutch::append_i64(msg, obj_n);
        msg.append(" (");
        format_size_mb(obj_b, msg);
        msg.append(")\nshared dll artifacts: ");
        clutch::append_i64(msg, dll_n);
        msg.append(" (");
        format_size_mb(dll_b, msg);
        msg.append(")\n");
        write_stdout(msg[..]);
        return 0;
    }

    if sub == "prune" {
        var max_gb:   i64 = 4;
        var max_days: i64 = 14;
        var i:        i64 = 1;
        while i < args.len {
            if args[i] == "--max-gb" && i + 1 < args.len {
                let v, ok = clutch::parse_i64(args[i + 1]);
                if ok && v >= 0 { max_gb = v; }
                i += 2;
                continue;
            }
            if args[i] == "--max-days" && i + 1 < args.len {
                let v, ok = clutch::parse_i64(args[i + 1]);
                if ok && v >= 0 { max_days = v; }
                i += 2;
                continue;
            }
            i++;
        }
        var removed: i64 = 0;
        var freed:   i64 = 0;
        cache_prune(cache_root[..], max_gb * 1024 * 1024 * 1024, max_days * 86400, removed, freed);
        var msg: u8[>..] = [];
        msg.append("pruned ");
        clutch::append_i64(msg, removed);
        msg.append(" file(s), freed ");
        format_size_mb(freed, msg);
        msg.push('\n');
        write_stdout(msg[..]);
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

fn cmd_doctor(args: const u8[:][:]) -> i32 {
    let _ = args;
    var goose_home: u8[>..] = [];
    default_goose_home(goose_home);
    var self_p: u8[>..] = [];
    let _ = clutch_sys::self_exe(self_p);

    var cfg = clutch::ClutchConfig { .. };
    let found_cfg = clutch::load_config(".", cfg);
    clutch::apply_env_overrides(cfg);

    var msg: u8[>..] = [];
    msg.append("clutch doctor\n");
    msg.append("  self:        ");
    msg.append(self_p[..]);
    msg.append("\n  GOOSE_HOME:  ");
    msg.append(goose_home[..]);
    msg.append("\n  clutch.toml: ");
    msg.append(if found_cfg { "loaded" } else { "none (defaults)" });
    msg.push('\n');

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
