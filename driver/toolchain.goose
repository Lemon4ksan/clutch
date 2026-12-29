// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Real C/C++/LLD toolchain discovery, per-ABI shim management, and Windows vcvars64 loader.
namespace clutch_cli;

import std;
import os;
import core.bytes;
import core.hash;
import core.path;
import sys.proc;
import sys.fs;
import .argv;

root struct ResolvedToolchain {
    path_arena:    clutch::PathOverflowArena = clutch::PathOverflowArena { .. },
    abi_key:       u8[..48]                  = [],
    style:         i32                       = STYLE_CC,
    cc_path:       clutch::PathRef           = clutch::PathRef { .. },
    cxx_path:      clutch::PathRef           = clutch::PathRef { .. },
    lld_path:      clutch::PathRef           = clutch::PathRef { .. },
    cc_id:         u8[..128]                 = [],
    abi_flags:     clutch::PathRef[>..]      = [],
    shim_cc_path:  clutch::PathRef           = clutch::PathRef { .. },
    shim_cxx_path: clutch::PathRef           = clutch::PathRef { .. },
}

fn reset_toolchain(out: ResolvedToolchain&) {
    clutch::path_overflow_reset(out.path_arena);
    out.abi_key.clear();
    out.style = STYLE_CC;
    clutch::path_ref_clear(out.cc_path);
    clutch::path_ref_clear(out.cxx_path);
    clutch::path_ref_clear(out.lld_path);
    out.cc_id.clear();
    out.abi_flags.clear();
    clutch::path_ref_clear(out.shim_cc_path);
    clutch::path_ref_clear(out.shim_cxx_path);
}

fn default_goose_home(out: u8[>..]&) {
    out.clear();
    if env("GOOSE_HOME", out) && out.len > 0 {
        var norm: u8[>..] = [];
        clutch::normalize_slashes(out[..], norm);
        while norm.len > 1 && norm[norm.len - 1] == '/' {
            norm.pop();
        }
        out.clear();
        out.append(norm[..]);
        return;
    }
    var home: u8[>..] = [];
    if clutch_sys::host_os() == 1 {
        if !env("USERPROFILE", home) || home.len == 0 {
            home.append(".");
        }
    } else {
        if !env("HOME", home) || home.len == 0 {
            home.append(".");
        }
    }
    clutch::normalize_slashes(home[..], out);
    while out.len > 1 && out[out.len - 1] == '/' {
        out.pop();
    }
    out.append("/.goose");
}

fn base_name_lower_no_exe(path: const u8[:], out: u8[..128]&) {
    out.clear();
    var last_sep: i64 = -1;
    for i in path.len {
        if path[i] == '/' || path[i] == '\\' {
            last_sep = i;
        }
    }
    var base = if last_sep >= 0 && last_sep + 1 < path.len { path[last_sep + 1..] } else { path };
    if ascii_ends_with_ci(base, ".exe") && base.len > 4 {
        base = base[..base.len - 4];
    }
    let lim = min(base.len, out.cap);
    for i in lim {
        out.push(clutch::ascii_lower(base[i]));
    }
}

fn dir_of_path(path: const u8[:], out: u8[>..]&) {
    out.clear();
    var last_sep: i64 = -1;
    for i in path.len {
        if path[i] == '/' || path[i] == '\\' {
            last_sep = i;
        }
    }
    if last_sep > 0 {
        out.append(path[..last_sep]);
    } else if last_sep == 0 {
        out.push('/');
    }
}

fn same_path_normalized(a: const u8[:], b: const u8[:]) -> bool {
    guard a.len > 0 && b.len > 0 else { return false; }
    var na: u8[>..] = [];
    var nb: u8[>..] = [];
    clutch::normalize_slashes(a, na);
    clutch::normalize_slashes(b, nb);
    if na.len != nb.len { return false; }
    if clutch_sys::host_os() == 1 {
        for i in na.len {
            if clutch::ascii_lower(na[i]) != clutch::ascii_lower(nb[i]) {
                return false;
            }
        }
        return true;
    }
    return na[..] == nb[..];
}

fn is_under_dir(path: const u8[:], dir: const u8[:]) -> bool {
    guard path.len > 0 && dir.len > 0 else { return false; }
    var np: u8[>..] = [];
    var nd: u8[>..] = [];
    clutch::normalize_slashes(path, np);
    clutch::normalize_slashes(dir, nd);
    while nd.len > 1 && nd[nd.len - 1] == '/' { nd.pop(); }
    guard np.len >= nd.len else { return false; }
    if clutch_sys::host_os() == 1 {
        for i in nd.len {
            if clutch::ascii_lower(np[i]) != clutch::ascii_lower(nd[i]) { return false; }
        }
    } else {
        if np[..nd.len] != nd[..] { return false; }
    }
    return np.len == nd.len || np[nd.len] == '/';
}

fn find_tool_safe(
    name:          const u8[:],
    shims_dir:     const u8[:],
    self_exe_path: const u8[:],
    out:           u8[>..]&,
) -> bool {
    out.clear();
    var cand: u8[>..] = [];
    if clutch_sys::find_on_path(name, shims_dir, cand) && cand.len > 0 {
        if !same_path_normalized(cand[..], self_exe_path) && !is_under_dir(cand[..], shims_dir) {
            out.append(cand[..]);
            return true;
        }
    }
    return false;
}

fn probe_cc_version_line(cc_path: const u8[:], style: i32, out: u8[>..]&) {
    out.clear();
    var argv_nul: u8[>..] = [];
    argv_nul.append(cc_path);
    argv_nul.push(0);
    if style != STYLE_MSVC {
        argv_nul.append("--version");
        argv_nul.push(0);
    } else {
        var bn: u8[..128] = [];
        base_name_lower_no_exe(cc_path, bn);
        if bn[..] == "clang-cl" {
            argv_nul.append("--version");
            argv_nul.push(0);
        }
    }
    var captured: u8[>..] = [];
    let _ = clutch_sys::exec_argv_capture(argv_nul[..], captured);
    var rem: const u8[:] = captured[..];
    while rem.len > 0 {
        let line, rest = clutch::take_next_line(rem);
        rem = rest;
        let t = clutch::trim_ascii(line);
        if t.len > 0 {
            out.append(t);
            return;
        }
    }
    out.append("unknown");
}

fn probe_mingw_root_beside(
    tool_path:  const u8[:],
    root_out:   u8[>..]&,
    triple_out: u8[..48]&,
) -> bool {
    root_out.clear();
    triple_out.clear();
    var tool_bin: u8[>..] = [];
    dir_of_path(tool_path, tool_bin);
    var root: u8[>..] = [];
    dir_of_path(tool_bin[..], root);
    guard root.len > 0 else { return false; }

    let triples: (const u8[:])[2] = ["x86_64-w64-mingw32", "aarch64-w64-mingw32"];
    var probe: u8[>..] = [];
    for t in triples {
        probe.clear();
        probe.append(root[..]);
        probe.push('/');
        probe.append(t);
        if is_dir(probe[..]) {
            root_out.append(root[..]);
            clutch::set_bounded(triple_out, t);
            return true;
        }
    }
    return false;
}

fn find_llvm_clang_on_windows(shims_dir: const u8[:], self_exe_path: const u8[:], out: u8[>..]&) -> bool {
    if find_tool_safe("clang", shims_dir, self_exe_path, out) {
        return true;
    }
    var pf: u8[>..] = [];
    if env("ProgramFiles", pf) && pf.len > 0 {
        var cand: u8[>..] = [];
        clutch::normalize_slashes(pf[..], cand);
        cand.append("/LLVM/bin/clang.exe");
        if file_exists(cand[..]) {
            out.clear();
            out.append(cand[..]);
            return true;
        }
    }
    return false;
}

fn find_mingw_root_and_triple(
    clang_path:    const u8[:],
    shims_dir:     const u8[:],
    self_exe_path: const u8[:],
    root_out:      u8[>..]&,
    triple_out:    u8[..48]&,
) -> bool {
    if clang_path.len > 0 && probe_mingw_root_beside(clang_path, root_out, triple_out) {
        return true;
    }
    var gcc_p: u8[>..] = [];
    guard find_tool_safe("gcc", shims_dir, self_exe_path, gcc_p) else { return false; }
    return probe_mingw_root_beside(gcc_p[..], root_out, triple_out);
}

fn find_sibling_tool(cc_path: const u8[:], tool_name: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    var dir: u8[>..] = [];
    dir_of_path(cc_path, dir);
    guard dir.len > 0 else { return false; }
    var cand: u8[>..] = [];
    cand.append(dir[..]);
    cand.push('/');
    cand.append(tool_name);
    if clutch_sys::host_os() == 1 && !ascii_ends_with_ci(cand[..], ".exe") {
        cand.append(".exe");
    }
    if file_exists(cand[..]) {
        out.append(cand[..]);
        return true;
    }
    return false;
}

fn populate_cxx_and_lld(
    tc:            ResolvedToolchain&,
    shims_dir:     const u8[:],
    self_exe_path: const u8[:],
) {
    let cc_p = clutch::path_ref_view(tc.cc_path, tc.path_arena);
    var cxx_p: u8[>..] = [];
    if tc.style == STYLE_MSVC {
        clutch::path_ref_set(tc.cxx_path, tc.path_arena, cc_p);
    } else {
        let want_cxx = if tc.abi_key[..] == "gcc" { "g++" } else if tc.abi_key[..] == "clang" || tc.abi_key[..] == "mingw-clang" { "clang++" } else { "c++" };
        if find_sibling_tool(cc_p, want_cxx, cxx_p) || find_tool_safe(want_cxx, shims_dir, self_exe_path, cxx_p) {
            clutch::path_ref_set(tc.cxx_path, tc.path_arena, cxx_p[..]);
        }
    }
    var lld_p: u8[>..] = [];
    let lld_name = if tc.style == STYLE_MSVC { "lld-link" } else { "ld.lld" };
    if find_sibling_tool(cc_p, lld_name, lld_p) || find_tool_safe(lld_name, shims_dir, self_exe_path, lld_p) {
        clutch::path_ref_set(tc.lld_path, tc.path_arena, lld_p[..]);
    } else if tc.style != STYLE_MSVC {
        if find_sibling_tool(cc_p, "lld", lld_p) || find_tool_safe("lld", shims_dir, self_exe_path, lld_p) {
            clutch::path_ref_set(tc.lld_path, tc.path_arena, lld_p[..]);
        }
    }
}

fn finalize_toolchain_id(tc: ResolvedToolchain&, goose_home: const u8[:]) {
    let cc_p = clutch::path_ref_view(tc.cc_path, tc.path_arena);
    var ver: u8[>..] = [];
    probe_cc_version_line(cc_p, tc.style, ver);
    var h = clutch::Sha256 { .. };
    clutch::sha256_update(h, cc_p);
    clutch::sha256_update(h, "|");
    clutch::sha256_update(h, tc.abi_key[..]);
    for i in tc.abi_flags.len {
        clutch::sha256_update(h, "|");
        clutch::sha256_update(h, clutch::path_ref_view(tc.abi_flags[i], tc.path_arena));
    }
    clutch::sha256_update(h, "|");
    clutch::sha256_update(h, ver[..]);

    tc.cc_id.clear();
    tc.cc_id.append(tc.abi_key[..]);
    tc.cc_id.push('-');
    clutch::sha256_final_hex16(h, tc.cc_id);

    // Compute per-ABI shim paths.
    let ext = if clutch_sys::host_os() == 1 { ".exe" } else { "" };
    var cc_name:  const u8[:] = "clutch";
    var cxx_name: const u8[:] = "";
    if tc.abi_key[..] == "clang-cl" {
        cc_name = "clang-cl";
        cxx_name = "clang-cl";
    } else if tc.abi_key[..] == "msvc" {
        cc_name = "cl";
        cxx_name = "cl";
    } else if tc.abi_key[..] == "gcc" {
        cc_name = "gcc";
        cxx_name = "g++";
    } else if tc.abi_key[..] == "clang" || tc.abi_key[..] == "mingw-clang" {
        cc_name = "clang";
        cxx_name = "clang++";
    }

    var shim_buf: u8[>..] = [];
    shim_buf.append(goose_home);
    shim_buf.append("/clutch/shims/");
    shim_buf.append(tc.abi_key[..]);
    shim_buf.push('/');
    let dir_len = shim_buf.len;

    shim_buf.append(cc_name);
    shim_buf.append(ext);
    clutch::path_ref_set(tc.shim_cc_path, tc.path_arena, shim_buf[..]);

    if cxx_name.len > 0 {
        while shim_buf.len > dir_len { shim_buf.pop(); }
        shim_buf.append(cxx_name);
        shim_buf.append(ext);
        clutch::path_ref_set(tc.shim_cxx_path, tc.path_arena, shim_buf[..]);
    }
}

fn finish_toolchain(
    out:           ResolvedToolchain&,
    abi:           const u8[:],
    style:         i32,
    cc_path:       const u8[:],
    shims_dir:     const u8[:],
    self_exe_path: const u8[:],
    goose_home:    const u8[:],
    err_out:       u8[>..]&,
) -> bool {
    clutch::set_bounded(out.abi_key, abi);
    out.style = style;
    guard clutch::path_ref_set(out.cc_path, out.path_arena, cc_path) else {
        err_out.append("path overflow storing compiler path");
        return false;
    }
    populate_cxx_and_lld(out, shims_dir, self_exe_path);
    finalize_toolchain_id(out, goose_home);
    return true;
}

fn resolve_toolchain_explicit(
    req:           const u8[:],
    goose_home:    const u8[:],
    self_exe_path: const u8[:],
    out:           ResolvedToolchain&,
    err_out:       u8[>..]&,
) -> bool {
    reset_toolchain(out);
    err_out.clear();

    var shims_dir: u8[>..] = [];
    shims_dir.append(goose_home);
    shims_dir.append("/clutch/shims");
    let is_win = clutch_sys::host_os() == 1;

    // Explicit path to compiler or wrapper script.
    let by_path = clutch::index_of_byte(req, '/') >= 0 || clutch::index_of_byte(req, '\\') >= 0 ||
        ascii_ends_with_ci(req, ".exe") || ascii_ends_with_ci(req, ".bat") || ascii_ends_with_ci(req, ".cmd");
    if req.len > 0 && by_path {
        var abs_req: u8[>..] = [];
        if !clutch_sys::abs_path(req, abs_req) {
            abs_req.append(req);
        }
        guard file_exists(abs_req[..]) else {
            err_out.append("compiler path not found: ");
            err_out.append(req);
            return false;
        }
        guard !same_path_normalized(abs_req[..], self_exe_path) && !is_under_dir(abs_req[..], shims_dir[..]) else {
            err_out.append("refusing recursive compiler path pointing to clutch shim: ");
            err_out.append(abs_req[..]);
            return false;
        }
        var bn: u8[..128] = [];
        base_name_lower_no_exe(abs_req[..], bn);
        if bn[..] == "cl" {
            return finish_toolchain(out, "msvc", STYLE_MSVC, abs_req[..], shims_dir[..], self_exe_path, goose_home, err_out);
        }
        if bn[..] == "clang-cl" {
            return finish_toolchain(out, "clang-cl", STYLE_MSVC, abs_req[..], shims_dir[..], self_exe_path, goose_home, err_out);
        }
        var h8: u8[..16] = [];
        clutch::sha256_hex16(abs_req[..], h8);
        let hlen = if h8.len >= 8 { 8 } else { h8.len };
        var key: u8[..48] = [];
        key.append("custom-");
        key.append(h8[..hlen]);
        return finish_toolchain(out, key[..], STYLE_CC, abs_req[..], shims_dir[..], self_exe_path, goose_home, err_out);
    }

    var cc_found: u8[>..] = [];
    if req == "mingw-clang" {
        var mingw_root:   u8[>..]  = [];
        var mingw_triple: u8[..48] = [];
        guard find_llvm_clang_on_windows(shims_dir[..], self_exe_path, cc_found) else {
            err_out.append("mingw-clang requested but clang was not found");
            return false;
        }
        guard find_mingw_root_and_triple(cc_found[..], shims_dir[..], self_exe_path, mingw_root, mingw_triple) else {
            err_out.append("mingw-clang requested but MinGW sysroot (x86_64/aarch64-w64-mingw32) was not found beside clang or gcc");
            return false;
        }
        var target_flag: u8[>..] = [];
        target_flag.append("--target=");
        target_flag.append(mingw_triple[..]);
        push_arg_ref(out.abi_flags, out.path_arena, target_flag[..]);
        var sysroot_flag: u8[>..] = [];
        sysroot_flag.append("--sysroot=");
        sysroot_flag.append(mingw_root[..]);
        push_arg_ref(out.abi_flags, out.path_arena, sysroot_flag[..]);
        push_arg_ref(out.abi_flags, out.path_arena, "-Wno-attributes");
        push_arg_ref(out.abi_flags, out.path_arena, "-Wno-unused-command-line-argument");
        return finish_toolchain(out, "mingw-clang", STYLE_CC, cc_found[..], shims_dir[..], self_exe_path, goose_home, err_out);
    }

    if req == "gcc" {
        guard find_tool_safe("gcc", shims_dir[..], self_exe_path, cc_found) else {
            err_out.append("gcc not found on PATH");
            return false;
        }
        return finish_toolchain(out, "gcc", STYLE_CC, cc_found[..], shims_dir[..], self_exe_path, goose_home, err_out);
    }

    if req == "clang" {
        let ok = if is_win {
            find_llvm_clang_on_windows(shims_dir[..], self_exe_path, cc_found)
        } else {
            find_tool_safe("clang", shims_dir[..], self_exe_path, cc_found)
        };
        guard ok else {
            err_out.append("clang not found on PATH");
            return false;
        }
        return finish_toolchain(out, "clang", STYLE_CC, cc_found[..], shims_dir[..], self_exe_path, goose_home, err_out);
    }

    if req == "clang-cl" {
        if is_win { let _ = ensure_msvc_env_raw(goose_home); }
        guard find_tool_safe("clang-cl", shims_dir[..], self_exe_path, cc_found) else {
            err_out.append("clang-cl not found on PATH");
            return false;
        }
        return finish_toolchain(out, "clang-cl", STYLE_MSVC, cc_found[..], shims_dir[..], self_exe_path, goose_home, err_out);
    }

    if req == "msvc" || req == "cl" {
        if is_win { let _ = ensure_msvc_env_raw(goose_home); }
        guard find_tool_safe("cl", shims_dir[..], self_exe_path, cc_found) else {
            err_out.append("msvc (cl) not found on PATH");
            return false;
        }
        return finish_toolchain(out, "msvc", STYLE_MSVC, cc_found[..], shims_dir[..], self_exe_path, goose_home, err_out);
    }

    if req == "cc" && !is_win {
        guard find_tool_safe("cc", shims_dir[..], self_exe_path, cc_found) else {
            err_out.append("cc not found on PATH");
            return false;
        }
        return finish_toolchain(out, "cc", STYLE_CC, cc_found[..], shims_dir[..], self_exe_path, goose_home, err_out);
    }

    err_out.append("unknown toolchain name: ");
    err_out.append(req);
    return false;
}

fn resolve_toolchain(
    req_cc:        const u8[:],
    goose_home:    const u8[:],
    self_exe_path: const u8[:],
    out:           ResolvedToolchain&,
    err_out:       u8[>..]&,
) -> bool {
    let req = clutch::trim_ascii(req_cc);
    if req.len > 0 && req != "auto" {
        return resolve_toolchain_explicit(req, goose_home, self_exe_path, out, err_out);
    }
    var shims_dir: u8[>..] = [];
    shims_dir.append(goose_home);
    shims_dir.append("/clutch/shims");
    let is_win = clutch_sys::host_os() == 1;
    var cc_found: u8[>..] = [];
    if is_win {
        var mingw_root:   u8[>..]  = [];
        var mingw_triple: u8[..48] = [];
        if find_llvm_clang_on_windows(shims_dir[..], self_exe_path, cc_found) &&
            find_mingw_root_and_triple(cc_found[..], shims_dir[..], self_exe_path, mingw_root, mingw_triple) {
            return resolve_toolchain_explicit("mingw-clang", goose_home, self_exe_path, out, err_out);
        }
        if find_tool_safe("gcc", shims_dir[..], self_exe_path, cc_found) {
            return resolve_toolchain_explicit("gcc", goose_home, self_exe_path, out, err_out);
        }
        if find_tool_safe("clang-cl", shims_dir[..], self_exe_path, cc_found) {
            return resolve_toolchain_explicit("clang-cl", goose_home, self_exe_path, out, err_out);
        }
        if find_llvm_clang_on_windows(shims_dir[..], self_exe_path, cc_found) {
            return resolve_toolchain_explicit("clang", goose_home, self_exe_path, out, err_out);
        }
        let _ = ensure_msvc_env_raw(goose_home);
        if find_tool_safe("clang-cl", shims_dir[..], self_exe_path, cc_found) {
            return resolve_toolchain_explicit("clang-cl", goose_home, self_exe_path, out, err_out);
        }
        if find_tool_safe("cl", shims_dir[..], self_exe_path, cc_found) {
            return resolve_toolchain_explicit("msvc", goose_home, self_exe_path, out, err_out);
        }
    } else {
        let unix_order: (const u8[:])[3] = ["clang", "gcc", "cc"];
        for name in unix_order {
            if find_tool_safe(name, shims_dir[..], self_exe_path, cc_found) {
                return resolve_toolchain_explicit(name, goose_home, self_exe_path, out, err_out);
            }
        }
    }
    reset_toolchain(out);
    err_out.clear();
    err_out.append("no C compiler found on PATH");
    return false;
}

fn sync_one_shim(self_exe_path: const u8[:], shim_path: const u8[:]) -> bool {
    guard self_exe_path.len > 0 && shim_path.len > 0 else { return false; }
    var dir: u8[>..] = [];
    dir_of_path(shim_path, dir);
    guard dir.len == 0 || clutch_sys::mkdir_p(dir[..]) else { return false; }
    let src_sz = clutch_sys::file_size(self_exe_path);
    let src_mt = clutch_sys::file_mtime(self_exe_path);
    let dst_sz = clutch_sys::file_size(shim_path);
    let dst_mt = clutch_sys::file_mtime(shim_path);
    if dst_sz == src_sz && dst_sz > 0 && dst_mt == src_mt {
        return true;
    }
    // Stage to a PID-unique temporary sibling and atomically swap so parallel builds never see a missing shim.
    var staged: u8[>..] = [];
    staged.append(shim_path);
    staged.append(".tmp.");
    clutch::append_i64(staged, clutch_sys::pid());
    guard clutch_sys::hardlink_or_copy(self_exe_path, staged[..]) else {
        let _ = delete_file(staged[..]);
        return clutch_sys::file_size(shim_path) == src_sz && src_sz > 0;
    }
    if clutch_sys::atomic_rename(staged[..], shim_path) {
        return true;
    }
    let _ = delete_file(staged[..]);
    let cur_sz = clutch_sys::file_size(shim_path);
    return cur_sz == src_sz && cur_sz > 0;
}

fn ensure_abi_shims(
    tc:            ResolvedToolchain&,
    goose_home:    const u8[:],
    self_exe_path: const u8[:],
) -> bool {
    let _ = goose_home;
    let cc_shim = clutch::path_ref_view(tc.shim_cc_path, tc.path_arena);
    guard sync_one_shim(self_exe_path, cc_shim) else { return false; }
    let cxx_shim = clutch::path_ref_view(tc.shim_cxx_path, tc.path_arena);
    if cxx_shim.len > 0 && !same_path_normalized(cxx_shim, cc_shim) {
        guard sync_one_shim(self_exe_path, cxx_shim) else { return false; }
    }
    return true;
}

fn apply_vcvars_env_text(text: const u8[:]) -> bool {
    var applied: i64         = 0;
    var rem:     const u8[:] = text;
    while rem.len > 0 {
        let line, rest = clutch::take_next_line(rem);
        rem = rest;
        if line.len == 0 || line[0] == '#' { continue; }
        let eq = clutch::index_of_byte(line, '=');
        if eq <= 0 || eq >= line.len { continue; }
        if clutch_sys::setenv(line[..eq], line[eq + 1..]) {
            applied++;
        }
    }
    return applied > 0;
}

fn try_load_vcvars_file(path: const u8[:]) -> bool {
    var txt: u8[>..] = [];
    return file_exists(path) && read_file(path, txt) && apply_vcvars_env_text(txt[..]);
}

// Loads cached Visual Studio INCLUDE/LIB/PATH environment on Windows outside Dev Prompt.
fn ensure_msvc_env_raw(goose_home: const u8[:]) -> bool {
    if clutch_sys::host_os() != 1 { return true; }
    var buf:  u8[>..] = [];
    var buf2: u8[>..] = [];
    if env("INCLUDE", buf) && buf.len > 0 && env("LIB", buf2) && buf2.len > 0 {
        return true;
    }

    // 1. Check clutch's own cached vcvars64.env.
    var cache_env: u8[>..] = [];
    cache_env.append(goose_home);
    cache_env.append("/clutch/vcvars64.env");
    if try_load_vcvars_file(cache_env[..]) { return true; }

    // 2. Reuse goose's cached GOOSE_HOME/toolchain/vcvars64-*.env if present.
    var tc_dir: u8[>..] = [];
    tc_dir.append(goose_home);
    tc_dir.append("/toolchain");
    if is_dir(tc_dir[..]) {
        buf2.clear();
        if list_dir(tc_dir[..], buf2) {
            var rem: const u8[:] = buf2[..];
            var fp:  u8[>..]     = [];
            while rem.len > 0 {
                let name, rest = clutch::take_next_line(rem);
                rem = rest;
                if clutch::starts_with(name, "vcvars64-") && clutch::ends_with(name, ".env") {
                    fp.clear();
                    fp.append(tc_dir[..]);
                    fp.push('/');
                    fp.append(name);
                    if try_load_vcvars_file(fp[..]) { return true; }
                }
            }
        }
    }

    // 3. Probe via vswhere.exe + vcvars64.bat once and cache.
    buf.clear();
    if !env("ProgramFiles(x86)", buf) || buf.len == 0 {
        buf.append("C:/Program Files (x86)");
    }
    var path_buf: u8[>..] = [];
    clutch::normalize_slashes(buf[..], path_buf);
    path_buf.append("/Microsoft Visual Studio/Installer/vswhere.exe");
    guard file_exists(path_buf[..]) else { return false; }

    var argv_nul: u8[>..] = [];
    let vs_args: (const u8[:])[7] = [
        path_buf[..], "-latest", "-prerelease", "-products", "*", "-property", "installationPath",
    ];
    for a in vs_args {
        argv_nul.append(a);
        argv_nul.push(0);
    }
    buf.clear();
    guard clutch_sys::exec_argv_capture(argv_nul[..], buf) == 0 else { return false; }
    let vs_line, _ = clutch::take_next_line(buf[..]);
    let vs_dir = clutch::trim_ascii(vs_line);
    guard vs_dir.len > 0 else { return false; }

    path_buf.clear();
    path_buf.append(vs_dir);
    path_buf.append("\\VC\\Auxiliary\\Build\\vcvars64.bat");
    guard file_exists(path_buf[..]) else { return false; }

    tc_dir.clear();
    tc_dir.append(goose_home);
    tc_dir.append("/clutch");
    let _ = clutch_sys::mkdir_p(tc_dir[..]);
    var bat_path: u8[>..] = [];
    bat_path.append(tc_dir[..]);
    bat_path.append("/vcvars64-probe-");
    clutch::append_i64(bat_path, clutch_sys::pid());
    bat_path.append(".bat");
    buf2.clear();
    buf2.append("@echo off\r\ncall \"");
    buf2.append(path_buf[..]);
    buf2.append("\" >nul 2>&1\r\nset\r\n");
    guard write_file(bat_path[..], buf2[..]) else { return false; }

    argv_nul.clear();
    let cmd_args: (const u8[:])[3] = ["cmd.exe", "/c", bat_path[..]];
    for a in cmd_args {
        argv_nul.append(a);
        argv_nul.push(0);
    }
    buf.clear();
    let rc = clutch_sys::exec_argv_capture(argv_nul[..], buf);
    let _ = delete_file(bat_path[..]);
    guard rc == 0 else { return false; }
    let _ = write_file_atomic(cache_env[..], buf[..]);
    return apply_vcvars_env_text(buf[..]);
}

fn ensure_msvc_env_if_needed(tc: const ResolvedToolchain&, goose_home: const u8[:]) -> bool {
    if clutch_sys::host_os() != 1 || tc.style != STYLE_MSVC {
        return true;
    }
    return ensure_msvc_env_raw(goose_home);
}

fn is_explicit_frontend_path(req: const u8[:]) -> bool {
    return clutch::index_of_byte(req, '/') >= 0 || clutch::index_of_byte(req, '\\') >= 0 ||
        ascii_ends_with_ci(req, ".exe") || ascii_ends_with_ci(req, ".cmd") || ascii_ends_with_ci(req, ".bat");
}

fn resolve_goosew_binary(
    req_frontend:  const u8[:],
    goose_home:    const u8[:],
    shims_dir:     const u8[:],
    self_exe_path: const u8[:],
    out_path:      u8[>..]&,
) -> bool {
    out_path.clear();
    let req = clutch::trim_ascii(req_frontend);
    if req.len > 0 && is_explicit_frontend_path(req) {
        var abs_req: u8[>..] = [];
        if !clutch_sys::abs_path(req, abs_req) { abs_req.append(req); }
        guard file_exists(abs_req[..]) else { return false; }
        out_path.append(abs_req[..]);
        return true;
    }
    var env_p: u8[>..] = [];
    if env("GOOSEW", env_p) && env_p.len > 0 && file_exists(env_p[..]) {
        out_path.append(env_p[..]);
        return true;
    }
    if find_tool_safe("goosew", shims_dir, self_exe_path, out_path) {
        return true;
    }
    var cand: u8[>..] = [];
    cand.append(goose_home);
    cand.append(if clutch_sys::host_os() == 1 { "/bin/goosew.exe" } else { "/bin/goosew" });
    if file_exists(cand[..]) {
        out_path.append(cand[..]);
        return true;
    }
    return false;
}

fn probe_goosew_version_line(goosew_path: const u8[:], out: u8[>..]&) {
    out.clear();
    var argv_nul: u8[>..] = [];
    argv_nul.append(goosew_path);
    argv_nul.push(0);
    argv_nul.append("--version");
    argv_nul.push(0);
    var captured: u8[>..] = [];
    let _ = clutch_sys::exec_argv_capture(argv_nul[..], captured);
    var rem: const u8[:] = captured[..];
    while rem.len > 0 {
        let line, rest = clutch::take_next_line(rem);
        rem = rest;
        let t = clutch::trim_ascii(line);
        if t.len > 0 {
            out.append(t);
            return;
        }
    }
    out.append("unknown");
}
