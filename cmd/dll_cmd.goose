// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Level 2 --shared DLL module cache orchestrator (`clutch dll build|status|clean`).
namespace clutch_cli;

import std;
import os;
import core.bytes;
import core.hash;
import core.config;
import core.path;
import sys.proc;
import sys.fs;
import driver.argv;
import driver.toolchain;
import driver.cache;
import driver.linker;

fn resolve_dll_output_path(
    cfg:     const clutch::ClutchConfig&,
    t:       const clutch::DllTarget&,
    host_os: i32,
    out:     u8[>..]&,
) {
    out.clear();
    let explicit = clutch::dll_out_dll(cfg, t);
    if explicit.len > 0 {
        clutch::normalize_slashes(explicit, out);
        return;
    }
    let dir = clutch::dll_out_dir(cfg, t);
    if dir.len > 0 {
        clutch::normalize_slashes(dir, out);
        while out.len > 1 && out[out.len - 1] == '/' { out.pop(); }
        out.push('/');
    }
    if host_os == 1 {
        out.append(t.name[..]);
        out.append(".dll");
    } else if host_os == 3 {
        out.append("lib");
        out.append(t.name[..]);
        out.append(".dylib");
    } else {
        out.append("lib");
        out.append(t.name[..]);
        out.append(".so");
    }
}

fn probe_goose_version(out: u8[>..]&) {
    out.clear();
    var argv_nul: u8[>..] = [];
    push_nul_arg(argv_nul, "goose");
    push_nul_arg(argv_nul, "version");
    var cap: u8[>..] = [];
    let _ = clutch_sys::exec_argv_capture(argv_nul[..], cap);
    let line, _ = clutch::take_next_line(cap[..]);
    let t = clutch::trim_ascii(line);
    if t.len > 0 {
        out.append(t);
    } else {
        out.append("goose-unknown");
    }
}

fn short_hash12(h: const u8[:]) -> const u8[:] {
    return if h.len >= 12 { h[..12] } else { h };
}

fn ensure_parent_dir(path: const u8[:]) -> bool {
    var parent: u8[>..] = [];
    dir_of_path(path, parent);
    if parent.len == 0 { return true; }
    return clutch_sys::mkdir_p(parent[..]);
}

fn atomic_copy_file(src: const u8[:], dst: const u8[:], make_parent: bool) -> bool {
    if make_parent {
        guard ensure_parent_dir(dst) else { return false; }
    }
    var tmp: u8[>..] = [];
    tmp.append(dst);
    tmp.append(".tmp.");
    clutch::append_i64(tmp, clutch_sys::pid());
    guard clutch_sys::copy_file(src, tmp[..]) else { return false; }
    guard clutch_sys::atomic_rename(tmp[..], dst) else {
        let _ = delete_file(tmp[..]);
        return false;
    }
    return true;
}

fn append_hashed_file(path: const u8[:], label: const u8[:], manifest: u8[>..]&) -> bool {
    var content: u8[>..] = [];
    guard read_file(path, content) else { return false; }
    var fh: u8[>..] = [];
    clutch::sha256_hex(content[..], fh);
    manifest.append(label);
    manifest.push('=');
    manifest.append(fh[..]);
    manifest.push('\n');
    return true;
}

fn append_hashed_rel_file(dir: const u8[:], rel: const u8[:], manifest: u8[>..]&) {
    var full_p: u8[>..] = [];
    full_p.append(dir);
    full_p.push('/');
    full_p.append(rel);
    let _ = append_hashed_file(full_p[..], rel, manifest);
}

fn compute_dll_tree_hash(
    cfg:       const clutch::ClutchConfig&,
    t:         const clutch::DllTarget&,
    goose_ver: const u8[:],
    tc_id:     const u8[:],
    abi_key:   const u8[:],
    dll_debug: bool,
    out_hash:  u8[>..]&,
) -> bool {
    out_hash.clear();
    var manifest: u8[>..] = [];
    manifest.append("clutch-dll-v1\n");
    manifest.append(goose_ver);
    manifest.push('\n');
    manifest.append(tc_id);
    manifest.push('\n');
    manifest.append(abi_key);
    manifest.push('\n');
    manifest.append(t.goose_flags[..]);
    manifest.push('\n');
    manifest.append(if dll_debug { "debug=1\n" } else { "debug=0\n" });

    let entry = clutch::dll_entry(cfg, t);
    guard entry.len > 0 && file_exists(entry) else { return false; }
    manifest.append("entry:");
    guard append_hashed_file(entry, entry, manifest) else { return false; }

    let watch_blob = clutch::dll_watch_dirs(cfg, t);
    var rem:       const u8[:] = watch_blob;
    var files_buf: u8[>..]     = [];
    while rem.len > 0 {
        let dir_raw, rest = clutch::take_next_line(rem);
        rem = rest;
        let d = clutch::trim_ascii(dir_raw);
        if d.len == 0 { continue; }
        manifest.append("dir:");
        manifest.append(d);
        manifest.push('\n');
        if file_exists(d) && !is_dir(d) {
            let _ = append_hashed_file(d, d, manifest);
            continue;
        }
        if !is_dir(d) { continue; }
        files_buf.clear();
        if !clutch_sys::walk_files(d, files_buf) { continue; }
        var f_rem: const u8[:] = files_buf[..];
        while f_rem.len > 0 {
            let rel_raw, f_rest = clutch::take_next_line(f_rem);
            f_rem = f_rest;
            let rel = if rel_raw.len > 0 && rel_raw[rel_raw.len - 1] == '\r' {
                rel_raw[..rel_raw.len - 1]
            } else {
                rel_raw
            };
            if rel.len > 0 {
                append_hashed_rel_file(d, rel, manifest);
            }
        }
    }

    clutch::sha256_hex(manifest[..], out_hash);
    return true;
}

fn replace_ext_lib(dll_path: const u8[:], out: u8[>..]&) {
    out.clear();
    if ascii_ends_with_ci(dll_path, ".dll") && dll_path.len > 4 {
        out.append(dll_path[..dll_path.len - 4]);
        out.append(".lib");
    }
}

fn read_local_stamp(dll_path: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    var sp: u8[>..] = [];
    sp.append(dll_path);
    sp.append(".clutch-stamp");
    guard file_exists(sp[..]) else { return false; }
    var raw: u8[>..] = [];
    guard read_file(sp[..], raw) else { return false; }
    out.append(clutch::trim_ascii(raw[..]));
    return out.len > 0;
}

fn write_local_stamp(dll_path: const u8[:], hash: const u8[:]) -> bool {
    var sp: u8[>..] = [];
    sp.append(dll_path);
    sp.append(".clutch-stamp");
    var body: u8[>..] = [];
    body.append(hash);
    body.push('\n');
    return write_file_atomic(sp[..], body[..]);
}

fn restore_cached_dll(
    cache_dir:  const u8[:],
    out_dll:    const u8[:],
    out_header: const u8[:],
    tree_hash:  const u8[:],
) -> bool {
    var c_path: u8[>..] = [];
    c_path.append(cache_dir);
    c_path.append("/artifact.bin");
    guard file_exists(c_path[..]) else { return false; }
    guard atomic_copy_file(c_path[..], out_dll, true) else { return false; }
    let _ = clutch_sys::touch_mtime(c_path[..]);

    c_path.clear();
    c_path.append(cache_dir);
    c_path.append("/artifact.lib");
    if file_exists(c_path[..]) {
        var out_lib: u8[>..] = [];
        replace_ext_lib(out_dll, out_lib);
        if out_lib.len > 0 {
            let _ = atomic_copy_file(c_path[..], out_lib[..], false);
        }
    }

    if out_header.len > 0 {
        c_path.clear();
        c_path.append(cache_dir);
        c_path.append("/artifact.h");
        guard file_exists(c_path[..]) else { return false; }
        guard atomic_copy_file(c_path[..], out_header, true) else { return false; }
    }

    return write_local_stamp(out_dll, tree_hash);
}

fn exec_dll_build_isolated(argv_nul: const u8[:]) -> i32 {
    var saved_prof: u8[>..] = [];
    var saved_opt:  u8[>..] = [];
    var saved_lto:  u8[>..] = [];
    let had_prof = env("CLUTCH_PROFILE", saved_prof);
    let had_opt = env("CLUTCH_OPT", saved_opt);
    let had_lto = env("CLUTCH_LTO", saved_lto);
    if had_prof { let _ = clutch_sys::setenv("CLUTCH_PROFILE", ""); }
    if had_opt { let _ = clutch_sys::setenv("CLUTCH_OPT", ""); }
    if had_lto { let _ = clutch_sys::setenv("CLUTCH_LTO", ""); }
    let rc = clutch_sys::exec_argv_passthrough(argv_nul);
    if had_prof { let _ = clutch_sys::setenv("CLUTCH_PROFILE", saved_prof[..]); }
    if had_opt { let _ = clutch_sys::setenv("CLUTCH_OPT", saved_opt[..]); }
    if had_lto { let _ = clutch_sys::setenv("CLUTCH_LTO", saved_lto[..]); }
    return rc;
}

fn publish_cached_dll(c_dir: const u8[:], out_dll: const u8[:], out_hdr: const u8[:]) {
    if !clutch_sys::mkdir_p(c_dir) { return; }
    var c_dst: u8[>..] = [];
    c_dst.append(c_dir);
    c_dst.append("/artifact.bin");
    let _ = atomic_copy_file(out_dll, c_dst[..], false);

    var out_lib: u8[>..] = [];
    replace_ext_lib(out_dll, out_lib);
    if out_lib.len > 0 && file_exists(out_lib[..]) {
        c_dst.clear();
        c_dst.append(c_dir);
        c_dst.append("/artifact.lib");
        let _ = atomic_copy_file(out_lib[..], c_dst[..], false);
    }
    if out_hdr.len > 0 && file_exists(out_hdr) {
        c_dst.clear();
        c_dst.append(c_dir);
        c_dst.append("/artifact.h");
        let _ = atomic_copy_file(out_hdr, c_dst[..], false);
    }
}

fn ensure_dll_targets(
    cfg:           const clutch::ClutchConfig&,
    tc:            const ResolvedToolchain&,
    goose_home:    const u8[:],
    self_exe_path: const u8[:],
    filter_name:   const u8[:],
    force:         bool,
    dll_debug:     bool,
) -> i32 {
    if cfg.dlls.len == 0 { return 0; }

    var cache_root: u8[>..] = [];
    default_cache_root(goose_home, clutch::cfg_cache_dir(cfg), cache_root);
    var goose_ver: u8[>..] = [];
    probe_goose_version(goose_ver);
    let hos = clutch_sys::host_os();

    var out_dll:   u8[>..] = [];
    var tree_hash: u8[>..] = [];
    var c_dir:     u8[>..] = [];
    var scratch:   u8[>..] = [];

    for &t in cfg.dlls {
        if filter_name.len > 0 && t.name[..] != filter_name { continue; }
        resolve_dll_output_path(cfg, t, hos, out_dll);
        let out_hdr = clutch::dll_out_header(cfg, t);

        if !compute_dll_tree_hash(cfg, t, goose_ver[..], tc.cc_id[..], tc.abi_key[..], dll_debug, tree_hash) {
            write_stderr("clutch dll: cannot hash target ");
            write_stderr(t.name[..]);
            write_stderr(" (missing entry ");
            write_stderr(clutch::dll_entry(cfg, t));
            write_stderr(")\n");
            return 1;
        }

        c_dir.clear();
        c_dir.append(cache_root[..]);
        c_dir.append("/dll/");
        c_dir.append(t.name[..]);
        c_dir.push('/');
        c_dir.append(tree_hash[..]);

        let h12 = short_hash12(tree_hash[..]);
        if !force {
            let hdr_ok = out_hdr.len == 0 || file_exists(out_hdr);
            if file_exists(out_dll[..]) && hdr_ok &&
                read_local_stamp(out_dll[..], scratch) && scratch[..] == tree_hash[..] {
                write_stderr("clutch dll: ");
                write_stderr(t.name[..]);
                write_stderr(" up-to-date (");
                write_stderr(h12);
                write_stderr(")\n");
                continue;
            }
            scratch.clear();
            scratch.append(c_dir[..]);
            scratch.append("/artifact.bin");
            if file_exists(scratch[..]) && restore_cached_dll(c_dir[..], out_dll[..], out_hdr, tree_hash[..]) {
                write_stderr("clutch dll: ");
                write_stderr(t.name[..]);
                write_stderr(" restored from cache (");
                write_stderr(h12);
                write_stderr(")\n");
                continue;
            }
        }

        let _ = ensure_parent_dir(out_dll[..]);
        if out_hdr.len > 0 { let _ = ensure_parent_dir(out_hdr); }

        scratch.clear();
        push_nul_arg(scratch, self_exe_path);
        push_nul_arg(scratch, "build");
        push_nul_arg(scratch, "--no-dll");
        push_nul_arg(scratch, "--shared");
        push_nul_arg(scratch, "--profile");
        push_nul_arg(scratch, "__dll_none__");
        push_nul_arg(scratch, "--lto");
        push_nul_arg(scratch, "none");
        push_nul_arg(scratch, "--c-opt");
        push_nul_arg(scratch, if dll_debug { "O0" } else { "O2" });
        push_nul_arg(scratch, "--cc");
        if clutch::starts_with(tc.abi_key[..], "custom-") {
            push_nul_arg(scratch, clutch::path_ref_view(tc.cc_path, tc.path_arena));
        } else {
            push_nul_arg(scratch, tc.abi_key[..]);
        }
        if dll_debug { push_nul_arg(scratch, "-g"); }
        if out_hdr.len > 0 {
            push_nul_arg(scratch, "--header");
            push_nul_arg(scratch, out_hdr);
        }
        push_nul_arg(scratch, "-o");
        push_nul_arg(scratch, out_dll[..]);
        var gf_rem: const u8[:] = t.goose_flags[..];
        while gf_rem.len > 0 {
            let fl, rest = clutch::take_next_line(gf_rem);
            gf_rem = rest;
            let tf = clutch::trim_ascii(fl);
            if tf.len > 0 { push_nul_arg(scratch, tf); }
        }
        push_nul_arg(scratch, clutch::dll_entry(cfg, t));

        write_stderr("clutch dll: building ");
        write_stderr(t.name[..]);
        write_stderr(" (");
        write_stderr(h12);
        write_stderr(")...\n");

        let rc = exec_dll_build_isolated(scratch[..]);
        if rc != 0 { return rc; }

        publish_cached_dll(c_dir[..], out_dll[..], out_hdr);
        let _ = write_local_stamp(out_dll[..], tree_hash[..]);
    }
    return 0;
}

fn print_dll_help() {
    write_stdout("Usage:\n  clutch dll <build|status|clean> [name] [options]\n\nBuild, inspect, or clean Level 2 [[dll]] shared-library targets from clutch.toml.\n\nSubcommands:\n  build [name]     Build or restore cached DLL target(s)\n  status [name]    Show fresh/cached/stale status (default)\n  clean [name]     Remove local and cached DLL artifacts\n\nOptions:\n  --force          Rebuild even when cache/stamp is fresh\n  --dll-debug      Build DLL targets with -O0 -g\n  --cc <cc>        Override C compiler/ABI\n  --config <path>  Path to clutch.toml\n  -h, --help       Show this help message\n");
}

fn load_dll_config(cfg_path: const u8[:], cfg: clutch::ClutchConfig&) -> bool {
    if cfg_path.len > 0 {
        var toml_txt: u8[>..] = [];
        return read_file(cfg_path, toml_txt) && clutch::parse_config_toml(toml_txt[..], cfg);
    }
    let _ = clutch::load_config(".", cfg);
    return true;
}

fn cmd_dll_status(
    cfg:         const clutch::ClutchConfig&,
    tc:          const ResolvedToolchain&,
    goose_home:  const u8[:],
    filter_name: const u8[:],
    dll_debug:   bool,
) -> i32 {
    if cfg.dlls.len == 0 {
        write_stdout("no [[dll]] targets configured in clutch.toml\n");
        return 0;
    }
    var cache_root: u8[>..] = [];
    default_cache_root(goose_home, clutch::cfg_cache_dir(cfg), cache_root);
    var goose_ver: u8[>..] = [];
    probe_goose_version(goose_ver);
    let hos = clutch_sys::host_os();
    var out_dll: u8[>..] = [];
    var th:      u8[>..] = [];
    var scratch: u8[>..] = [];
    for &t in cfg.dlls {
        if filter_name.len > 0 && t.name[..] != filter_name { continue; }
        resolve_dll_output_path(cfg, t, hos, out_dll);
        let ok_h = compute_dll_tree_hash(cfg, t, goose_ver[..], tc.cc_id[..], tc.abi_key[..], dll_debug, th);
        var status: const u8[:] = "missing";
        if ok_h {
            if file_exists(out_dll[..]) && read_local_stamp(out_dll[..], scratch) && scratch[..] == th[..] {
                status = "fresh";
            } else {
                scratch.clear();
                scratch.append(cache_root[..]);
                scratch.append("/dll/");
                scratch.append(t.name[..]);
                scratch.push('/');
                scratch.append(th[..]);
                scratch.append("/artifact.bin");
                status = if file_exists(scratch[..]) { "cached" } else { "stale" };
            }
        }
        write_stdout(t.name[..]);
        write_stdout("  ");
        write_stdout(status);
        write_stdout("  ");
        write_stdout(out_dll[..]);
        if ok_h {
            write_stdout("  ");
            write_stdout(short_hash12(th[..]));
        }
        write_stdout("\n");
    }
    return 0;
}

fn cmd_dll_clean(cfg: const clutch::ClutchConfig&, goose_home: const u8[:], filter_name: const u8[:]) -> i32 {
    var cache_root: u8[>..] = [];
    default_cache_root(goose_home, clutch::cfg_cache_dir(cfg), cache_root);
    let hos = clutch_sys::host_os();
    var out_dll: u8[>..] = [];
    var scratch: u8[>..] = [];
    for &t in cfg.dlls {
        if filter_name.len > 0 && t.name[..] != filter_name { continue; }
        resolve_dll_output_path(cfg, t, hos, out_dll);
        let _ = delete_file(out_dll[..]);
        scratch.clear();
        scratch.append(out_dll[..]);
        scratch.append(".clutch-stamp");
        let _ = delete_file(scratch[..]);
        scratch.clear();
        scratch.append(cache_root[..]);
        scratch.append("/dll/");
        scratch.append(t.name[..]);
        if is_dir(scratch[..]) {
            let _ = clutch_sys::remove_tree(scratch[..]);
        }
    }
    write_stdout("dll artifacts cleaned\n");
    return 0;
}

fn cmd_dll(args: const u8[:][:]) -> i32 {
    for hi in args.len {
        if args[hi] == "--" { break; }
        if args[hi] == "--help" || args[hi] == "-h" {
            print_dll_help();
            return 0;
        }
    }
    let sub = if args.len > 0 { args[0] } else { "status" };
    var cfg_idx:    i64 = -1;
    var filter_idx: i64 = -1;
    var cc_idx:     i64 = -1;
    var force = false;
    var dll_debug = false;

    let argc = args.len;
    var i: i64 = 1;
    while i < argc {
        let a = args[i];
        if a == "--force" {
            force = true;
            i++;
        } else if a == "--dll-debug" {
            dll_debug = true;
            i++;
        } else if a == "--cc" && i + 1 < args.len {
            cc_idx = i + 1;
            i += 2;
        } else if a == "--config" && i + 1 < args.len {
            cfg_idx = i + 1;
            i += 2;
        } else if !clutch::starts_with(a, "-") && filter_idx < 0 {
            filter_idx = i;
            i++;
        } else {
            i++;
        }
    }
    let cfg_path:    const u8[:] = if cfg_idx >= 0 && cfg_idx < args.len { args[cfg_idx] } else { "" };
    let filter_name: const u8[:] = if filter_idx >= 0 && filter_idx < args.len { args[filter_idx] } else { "" };
    let cli_cc:      const u8[:] = if cc_idx >= 0 && cc_idx < args.len { args[cc_idx] } else { "" };

    var cfg = clutch::ClutchConfig { .. };
    if !load_dll_config(cfg_path, cfg) {
        write_stderr("clutch dll: failed to read config: ");
        write_stderr(cfg_path);
        write_stderr("\n");
        return 1;
    }
    clutch::apply_env_overrides(cfg);

    var goose_home: u8[>..] = [];
    default_goose_home(goose_home);
    var self_p: u8[>..] = [];
    let _ = clutch_sys::self_exe(self_p);

    let req_cc = if cli_cc.len > 0 { cli_cc } else { clutch::cfg_cc(cfg) };
    var tc = ResolvedToolchain { .. };
    var tc_err: u8[>..] = [];
    if !resolve_toolchain(req_cc, goose_home[..], self_p[..], tc, tc_err) {
        write_stderr("clutch dll: ");
        write_stderr(tc_err[..]);
        write_stderr("\n");
        return 1;
    }

    if sub == "build" {
        return ensure_dll_targets(cfg, tc, goose_home[..], self_p[..], filter_name, force, dll_debug);
    }
    if sub == "status" {
        return cmd_dll_status(cfg, tc, goose_home[..], filter_name, dll_debug);
    }
    if sub == "clean" {
        return cmd_dll_clean(cfg, goose_home[..], filter_name);
    }

    write_stderr("usage: clutch dll <build|status|clean> [name] [--force] [--dll-debug] [--cc <cc>]\n");
    return 2;
}
