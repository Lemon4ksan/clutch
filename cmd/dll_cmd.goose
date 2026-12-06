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

    // Always hash the entry file explicitly.
    var entry_bytes: u8[>..] = [];
    guard read_file(entry, entry_bytes) else { return false; }
    var entry_h: u8[>..] = [];
    clutch::sha256_hex(entry_bytes[..], entry_h);
    manifest.append("entry:");
    manifest.append(entry);
    manifest.push('=');
    manifest.append(entry_h[..]);
    manifest.push('\n');

    let watch_blob = clutch::dll_watch_dirs(cfg, t);
    var rem:       const u8[:] = watch_blob;
    var files_buf: u8[>..]     = [];
    var full_p:    u8[>..]     = [];
    var content:   u8[>..]     = [];
    var fh:        u8[>..]     = [];
    while rem.len > 0 {
        let dir_raw, rest = clutch::take_next_line(rem);
        rem = rest;
        let d = clutch::trim_ascii(dir_raw);
        if d.len == 0 { continue; }
        manifest.append("dir:");
        manifest.append(d);
        manifest.push('\n');
        if file_exists(d) && !is_dir(d) {
            content.clear();
            if read_file(d, content) {
                fh.clear();
                clutch::sha256_hex(content[..], fh);
                manifest.append(d);
                manifest.push('=');
                manifest.append(fh[..]);
                manifest.push('\n');
            }
            continue;
        }
        if !is_dir(d) { continue; }
        files_buf.clear();
        if !clutch_sys::walk_files(d, files_buf) { continue; }
        var f_pos: i64 = 0;
        while f_pos < files_buf.len {
            let nl = clutch::index_of_byte(files_buf[f_pos..], '\n');
            let f_end = if nl >= 0 { f_pos + nl } else { files_buf.len };
            var rel_end = f_end;
            if rel_end > f_pos && files_buf[rel_end - 1] == '\r' { rel_end--; }
            let cur_pos = f_pos;
            f_pos = if nl >= 0 { f_end + 1 } else { files_buf.len };
            if rel_end <= cur_pos { continue; }
            full_p.clear();
            full_p.append(d);
            full_p.push('/');
            full_p.append(files_buf[cur_pos..rel_end]);
            content.clear();
            if !read_file(full_p[..], content) { continue; }
            fh.clear();
            clutch::sha256_hex(content[..], fh);
            manifest.append(files_buf[cur_pos..rel_end]);
            manifest.push('=');
            manifest.append(fh[..]);
            manifest.push('\n');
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
    guard read_file(sp[..], out) else { return false; }
    let t = clutch::trim_ascii(out[..]);
    var tmp: u8[>..] = [];
    tmp.append(t);
    out.clear();
    out.append(tmp[..]);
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
    var c_dll: u8[>..] = [];
    c_dll.append(cache_dir);
    c_dll.append("/artifact.bin");
    guard file_exists(c_dll[..]) else { return false; }

    var dll_parent: u8[>..] = [];
    dir_of_path(out_dll, dll_parent);
    if dll_parent.len > 0 {
        guard clutch_sys::mkdir_p(dll_parent[..]) else { return false; }
    }
    var tmp_dll: u8[>..] = [];
    tmp_dll.append(out_dll);
    tmp_dll.append(".tmp.");
    clutch::append_i64(tmp_dll, clutch_sys::pid());
    guard clutch_sys::copy_file(c_dll[..], tmp_dll[..]) else { return false; }
    guard clutch_sys::atomic_rename(tmp_dll[..], out_dll) else {
        let _ = delete_file(tmp_dll[..]);
        return false;
    }

    var c_lib: u8[>..] = [];
    c_lib.append(cache_dir);
    c_lib.append("/artifact.lib");
    if file_exists(c_lib[..]) {
        var out_lib: u8[>..] = [];
        replace_ext_lib(out_dll, out_lib);
        if out_lib.len > 0 {
            var tmp_lib: u8[>..] = [];
            tmp_lib.append(out_lib[..]);
            tmp_lib.append(".tmp.");
            clutch::append_i64(tmp_lib, clutch_sys::pid());
            if clutch_sys::copy_file(c_lib[..], tmp_lib[..]) {
                let _ = clutch_sys::atomic_rename(tmp_lib[..], out_lib[..]);
            }
        }
    }

    if out_header.len > 0 {
        var c_hdr: u8[>..] = [];
        c_hdr.append(cache_dir);
        c_hdr.append("/artifact.h");
        guard file_exists(c_hdr[..]) else { return false; }
        var hdr_parent: u8[>..] = [];
        dir_of_path(out_header, hdr_parent);
        if hdr_parent.len > 0 {
            guard clutch_sys::mkdir_p(hdr_parent[..]) else { return false; }
        }
        var tmp_h: u8[>..] = [];
        tmp_h.append(out_header);
        tmp_h.append(".tmp.");
        clutch::append_i64(tmp_h, clutch_sys::pid());
        guard clutch_sys::copy_file(c_hdr[..], tmp_h[..]) else { return false; }
        guard clutch_sys::atomic_rename(tmp_h[..], out_header) else {
            let _ = delete_file(tmp_h[..]);
            return false;
        }
    }

    let _ = clutch_sys::touch_mtime(c_dll[..]);
    return write_local_stamp(out_dll, tree_hash);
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
    if cfg.dlls.len == 0 {
        return 0;
    }

    var cache_root: u8[>..] = [];
    default_cache_root(goose_home, clutch::cfg_cache_dir(cfg), cache_root);
    var goose_ver: u8[>..] = [];
    probe_goose_version(goose_ver);
    let hos = clutch_sys::host_os();

    for i in cfg.dlls.len {
        let t .= cfg.dlls[i];
        if filter_name.len > 0 && t.name[..] != filter_name {
            continue;
        }
        var out_dll: u8[>..] = [];
        resolve_dll_output_path(cfg, t, hos, out_dll);
        let out_hdr = clutch::dll_out_header(cfg, t);

        var tree_hash: u8[>..] = [];
        if !compute_dll_tree_hash(cfg, t, goose_ver[..], tc.cc_id[..], tc.abi_key[..], dll_debug, tree_hash) {
            var err: u8[>..] = [];
            err.append("clutch dll: cannot hash target ");
            err.append(t.name[..]);
            err.append(" (missing entry ");
            err.append(clutch::dll_entry(cfg, t));
            err.append(")\n");
            write_stderr(err[..]);
            return 1;
        }

        var c_dir: u8[>..] = [];
        c_dir.append(cache_root[..]);
        c_dir.append("/dll/");
        c_dir.append(t.name[..]);
        c_dir.push('/');
        c_dir.append(tree_hash[..]);

        var c_bin: u8[>..] = [];
        c_bin.append(c_dir[..]);
        c_bin.append("/artifact.bin");

        if !force {
            var cur_stamp: u8[>..] = [];
            let hdr_ok = out_hdr.len == 0 || file_exists(out_hdr);
            if file_exists(out_dll[..]) && hdr_ok &&
                read_local_stamp(out_dll[..], cur_stamp) && cur_stamp[..] == tree_hash[..] {
                var msg: u8[>..] = [];
                msg.append("clutch dll: ");
                msg.append(t.name[..]);
                msg.append(" up-to-date (");
                msg.append(tree_hash[..12]);
                msg.append(")\n");
                write_stderr(msg[..]);
                continue;
            }
            if file_exists(c_bin[..]) {
                if restore_cached_dll(c_dir[..], out_dll[..], out_hdr, tree_hash[..]) {
                    var msg: u8[>..] = [];
                    msg.append("clutch dll: ");
                    msg.append(t.name[..]);
                    msg.append(" restored from cache (");
                    msg.append(tree_hash[..12]);
                    msg.append(")\n");
                    write_stderr(msg[..]);
                    continue;
                }
            }
        }

        // Cache miss (or --force): build via `clutch build --no-dll --shared` inheriting active ABI toolchain only.
        var dll_parent: u8[>..] = [];
        dir_of_path(out_dll[..], dll_parent);
        if dll_parent.len > 0 {
            let _ = clutch_sys::mkdir_p(dll_parent[..]);
        }
        if out_hdr.len > 0 {
            var hdr_parent: u8[>..] = [];
            dir_of_path(out_hdr, hdr_parent);
            if hdr_parent.len > 0 {
                let _ = clutch_sys::mkdir_p(hdr_parent[..]);
            }
        }

        var argv_nul: u8[>..] = [];
        push_nul_arg(argv_nul, self_exe_path);
        push_nul_arg(argv_nul, "build");
        push_nul_arg(argv_nul, "--no-dll");
        push_nul_arg(argv_nul, "--shared");
        // Isolate cached DLL artifacts from host default_profile / CLUTCH_PROFILE / CLUTCH_OPT / CLUTCH_LTO.
        push_nul_arg(argv_nul, "--profile");
        push_nul_arg(argv_nul, "__dll_none__");
        push_nul_arg(argv_nul, "--lto");
        push_nul_arg(argv_nul, "none");
        push_nul_arg(argv_nul, "--c-opt");
        push_nul_arg(argv_nul, if dll_debug { "O0" } else { "O2" });
        push_nul_arg(argv_nul, "--cc");
        if clutch::starts_with(tc.abi_key[..], "custom-") {
            push_nul_arg(argv_nul, clutch::path_ref_view(tc.cc_path, tc.path_arena));
        } else {
            push_nul_arg(argv_nul, tc.abi_key[..]);
        }
        if dll_debug {
            push_nul_arg(argv_nul, "-g");
        }
        if out_hdr.len > 0 {
            push_nul_arg(argv_nul, "--header");
            push_nul_arg(argv_nul, out_hdr);
        }
        push_nul_arg(argv_nul, "-o");
        push_nul_arg(argv_nul, out_dll[..]);
        var gf_rem: const u8[:] = t.goose_flags[..];
        while gf_rem.len > 0 {
            let fl, rest = clutch::take_next_line(gf_rem);
            gf_rem = rest;
            let tf = clutch::trim_ascii(fl);
            if tf.len > 0 {
                push_nul_arg(argv_nul, tf);
            }
        }
        push_nul_arg(argv_nul, clutch::dll_entry(cfg, t));

        var build_msg: u8[>..] = [];
        build_msg.append("clutch dll: building ");
        build_msg.append(t.name[..]);
        build_msg.append(" (");
        build_msg.append(tree_hash[..12]);
        build_msg.append(")...\n");
        write_stderr(build_msg[..]);

        // Temporarily clear host profile/opt/lto env vars while building the shared DLL.
        var saved_prof: u8[>..] = [];
        var saved_opt:  u8[>..] = [];
        var saved_lto:  u8[>..] = [];
        let had_prof = env("CLUTCH_PROFILE", saved_prof);
        let had_opt = env("CLUTCH_OPT", saved_opt);
        let had_lto = env("CLUTCH_LTO", saved_lto);
        if had_prof { let _ = clutch_sys::setenv("CLUTCH_PROFILE", ""); }
        if had_opt { let _ = clutch_sys::setenv("CLUTCH_OPT", ""); }
        if had_lto { let _ = clutch_sys::setenv("CLUTCH_LTO", ""); }
        let rc = clutch_sys::exec_argv_passthrough(argv_nul[..]);
        if had_prof { let _ = clutch_sys::setenv("CLUTCH_PROFILE", saved_prof[..]); }
        if had_opt { let _ = clutch_sys::setenv("CLUTCH_OPT", saved_opt[..]); }
        if had_lto { let _ = clutch_sys::setenv("CLUTCH_LTO", saved_lto[..]); }
        if rc != 0 {
            return rc;
        }

        // Publish built DLL + optional header + optional MSVC .lib into cache.
        if clutch_sys::mkdir_p(c_dir[..]) {
            var tmp_c: u8[>..] = [];
            tmp_c.append(c_bin[..]);
            tmp_c.append(".tmp.");
            clutch::append_i64(tmp_c, clutch_sys::pid());
            if clutch_sys::copy_file(out_dll[..], tmp_c[..]) {
                let _ = clutch_sys::atomic_rename(tmp_c[..], c_bin[..]);
            }
            var out_lib: u8[>..] = [];
            replace_ext_lib(out_dll[..], out_lib);
            if out_lib.len > 0 && file_exists(out_lib[..]) {
                var c_lib: u8[>..] = [];
                c_lib.append(c_dir[..]);
                c_lib.append("/artifact.lib");
                var tmp_l: u8[>..] = [];
                tmp_l.append(c_lib[..]);
                tmp_l.append(".tmp.");
                clutch::append_i64(tmp_l, clutch_sys::pid());
                if clutch_sys::copy_file(out_lib[..], tmp_l[..]) {
                    let _ = clutch_sys::atomic_rename(tmp_l[..], c_lib[..]);
                }
            }
            if out_hdr.len > 0 && file_exists(out_hdr) {
                var c_hdr: u8[>..] = [];
                c_hdr.append(c_dir[..]);
                c_hdr.append("/artifact.h");
                var tmp_h: u8[>..] = [];
                tmp_h.append(c_hdr[..]);
                tmp_h.append(".tmp.");
                clutch::append_i64(tmp_h, clutch_sys::pid());
                if clutch_sys::copy_file(out_hdr, tmp_h[..]) {
                    let _ = clutch_sys::atomic_rename(tmp_h[..], c_hdr[..]);
                }
            }
        }
        let _ = write_local_stamp(out_dll[..], tree_hash[..]);
    }
    return 0;
}

fn cmd_dll(args: const u8[:][:]) -> i32 {
    var goose_home: u8[>..] = [];
    default_goose_home(goose_home);
    var self_p: u8[>..] = [];
    let _ = clutch_sys::self_exe(self_p);

    let sub = if args.len > 0 { args[0] } else { "status" };
    var cfg_path: u8[>..] = [];
    var ci:       i64     = 1;
    while ci < args.len {
        if args[ci] == "--config" && ci + 1 < args.len {
            cfg_path.clear();
            cfg_path.append(args[ci + 1]);
            ci += 2;
        } else {
            ci++;
        }
    }

    var cfg = clutch::ClutchConfig { .. };
    if cfg_path.len > 0 {
        var toml_txt: u8[>..] = [];
        if !read_file(cfg_path[..], toml_txt) || !clutch::parse_config_toml(toml_txt[..], cfg) {
            write_stderr("clutch dll: failed to read config: ");
            write_stderr(cfg_path[..]);
            write_stderr("\n");
            return 1;
        }
    } else {
        let _ = clutch::load_config(".", cfg);
    }
    clutch::apply_env_overrides(cfg);

    var filter_name: u8[..64] = [];
    var force = false;
    var dll_debug = false;
    var req_cc: u8[>..] = [];
    req_cc.append(clutch::cfg_cc(cfg));

    var i: i64 = 1;
    while i < args.len {
        let a = args[i];
        if a == "--force" {
            force = true;
            i++;
        } else if a == "--dll-debug" {
            dll_debug = true;
            i++;
        } else if a == "--cc" && i + 1 < args.len {
            req_cc.clear();
            req_cc.append(args[i + 1]);
            i += 2;
        } else if a == "--config" && i + 1 < args.len {
            i += 2;
        } else if !clutch::starts_with(a, "-") && filter_name.len == 0 {
            clutch::set_bounded(filter_name, a);
            i++;
        } else {
            i++;
        }
    }

    var tc = ResolvedToolchain { .. };
    var tc_err: u8[>..] = [];
    if !resolve_toolchain(req_cc[..], goose_home[..], self_p[..], tc, tc_err) {
        write_stderr("clutch dll: ");
        write_stderr(tc_err[..]);
        write_stderr("\n");
        return 1;
    }

    if sub == "build" {
        return ensure_dll_targets(cfg, tc, goose_home[..], self_p[..], filter_name[..], force, dll_debug);
    }

    if sub == "status" {
        if cfg.dlls.len == 0 {
            write_stdout("no [[dll]] targets configured in clutch.toml\n");
            return 0;
        }
        var cache_root: u8[>..] = [];
        default_cache_root(goose_home[..], clutch::cfg_cache_dir(cfg), cache_root);
        var goose_ver: u8[>..] = [];
        probe_goose_version(goose_ver);
        let hos = clutch_sys::host_os();
        for idx in cfg.dlls.len {
            let t .= cfg.dlls[idx];
            if filter_name.len > 0 && t.name[..] != filter_name[..] { continue; }
            var out_dll: u8[>..] = [];
            resolve_dll_output_path(cfg, t, hos, out_dll);
            var th: u8[>..] = [];
            let ok_h = compute_dll_tree_hash(cfg, t, goose_ver[..], tc.cc_id[..], tc.abi_key[..], dll_debug, th);
            var cur_stamp: u8[>..]     = [];
            var status:    const u8[:] = "missing";
            if ok_h {
                var c_bin: u8[>..] = [];
                c_bin.append(cache_root[..]);
                c_bin.append("/dll/");
                c_bin.append(t.name[..]);
                c_bin.push('/');
                c_bin.append(th[..]);
                c_bin.append("/artifact.bin");
                if file_exists(out_dll[..]) && read_local_stamp(out_dll[..], cur_stamp) && cur_stamp[..] == th[..] {
                    status = "fresh";
                } else if file_exists(c_bin[..]) {
                    status = "cached";
                } else {
                    status = "stale";
                }
            }
            var line: u8[>..] = [];
            line.append(t.name[..]);
            line.append("  ");
            line.append(status);
            line.append("  ");
            line.append(out_dll[..]);
            if ok_h {
                line.append("  ");
                line.append(th[..12]);
            }
            line.push('\n');
            write_stdout(line[..]);
        }
        return 0;
    }

    if sub == "clean" {
        var cache_root: u8[>..] = [];
        default_cache_root(goose_home[..], clutch::cfg_cache_dir(cfg), cache_root);
        let hos = clutch_sys::host_os();
        for idx in cfg.dlls.len {
            let t .= cfg.dlls[idx];
            if filter_name.len > 0 && t.name[..] != filter_name[..] { continue; }
            var out_dll: u8[>..] = [];
            resolve_dll_output_path(cfg, t, hos, out_dll);
            let _ = delete_file(out_dll[..]);
            var sp: u8[>..] = [];
            sp.append(out_dll[..]);
            sp.append(".clutch-stamp");
            let _ = delete_file(sp[..]);
            var c_target: u8[>..] = [];
            c_target.append(cache_root[..]);
            c_target.append("/dll/");
            c_target.append(t.name[..]);
            if is_dir(c_target[..]) {
                let _ = clutch_sys::remove_tree(c_target[..]);
            }
        }
        write_stdout("dll artifacts cleaned\n");
        return 0;
    }

    write_stderr("usage: clutch dll <build|status|clean> [name] [--force] [--dll-debug] [--cc <cc>]\n");
    return 2;
}
