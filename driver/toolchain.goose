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

fn find_mingw_root(shims_dir: const u8[:], self_exe_path: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    var gcc_p: u8[>..] = [];
    guard find_tool_safe("gcc", shims_dir, self_exe_path, gcc_p) else { return false; }
    var gcc_bin: u8[>..] = [];
    dir_of_path(gcc_p[..], gcc_bin);
    var root: u8[>..] = [];
    dir_of_path(gcc_bin[..], root);
    guard root.len > 0 else { return false; }
    var probe: u8[>..] = [];
    probe.append(root[..]);
    probe.append("/x86_64-w64-mingw32");
    if is_dir(probe[..]) {
        out.append(root[..]);
        return true;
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
    var hash_in: u8[>..] = [];
    hash_in.append(cc_p);
    hash_in.push('|');
    hash_in.append(tc.abi_key[..]);
    for i in tc.abi_flags.len {
        hash_in.push('|');
        hash_in.append(clutch::path_ref_view(tc.abi_flags[i], tc.path_arena));
    }
    hash_in.push('|');
    hash_in.append(ver[..]);
    var h16: u8[>..] = [];
    clutch::sha256_hex16(hash_in[..], h16);
    var id_buf: u8[>..] = [];
    id_buf.append(tc.abi_key[..]);
    id_buf.push('-');
    id_buf.append(h16[..]);
    clutch::set_bounded(tc.cc_id, id_buf[..]);

    // Compute per-ABI shim paths.
    let ext = if clutch_sys::host_os() == 1 { ".exe" } else { "" };
    var shim_dir: u8[>..] = [];
    shim_dir.append(goose_home);
    shim_dir.append("/clutch/shims/");
    shim_dir.append(tc.abi_key[..]);

    var cc_shim:  u8[>..] = [];
    var cxx_shim: u8[>..] = [];
    cc_shim.append(shim_dir[..]);
    cc_shim.push('/');
    if tc.abi_key[..] == "clang-cl" {
        cc_shim.append("clang-cl");
        cc_shim.append(ext);
        cxx_shim.append(cc_shim[..]);
    } else if tc.abi_key[..] == "msvc" {
        cc_shim.append("cl");
        cc_shim.append(ext);
        cxx_shim.append(cc_shim[..]);
    } else if tc.abi_key[..] == "gcc" {
        cc_shim.append("gcc");
        cc_shim.append(ext);
        cxx_shim.append(shim_dir[..]);
        cxx_shim.append("/g++");
        cxx_shim.append(ext);
    } else if tc.abi_key[..] == "clang" || tc.abi_key[..] == "mingw-clang" {
        cc_shim.append("clang");
        cc_shim.append(ext);
        cxx_shim.append(shim_dir[..]);
        cxx_shim.append("/clang++");
        cxx_shim.append(ext);
    } else {
        cc_shim.append("clutch");
        cc_shim.append(ext);
    }
    clutch::path_ref_set(tc.shim_cc_path, tc.path_arena, cc_shim[..]);
    if cxx_shim.len > 0 {
        clutch::path_ref_set(tc.shim_cxx_path, tc.path_arena, cxx_shim[..]);
    }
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
            clutch::set_bounded(out.abi_key, "msvc");
            out.style = STYLE_MSVC;
        } else if bn[..] == "clang-cl" {
            clutch::set_bounded(out.abi_key, "clang-cl");
            out.style = STYLE_MSVC;
        } else {
            var h8: u8[>..] = [];
            clutch::sha256_hex16(abs_req[..], h8);
            var key: u8[>..] = [];
            key.append("custom-");
            key.append(h8[..8]);
            clutch::set_bounded(out.abi_key, key[..]);
            out.style = STYLE_CC;
        }
        clutch::path_ref_set(out.cc_path, out.path_arena, abs_req[..]);
        populate_cxx_and_lld(out, shims_dir[..], self_exe_path);
        finalize_toolchain_id(out, goose_home);
        return true;
    }

    var cc_found: u8[>..] = [];
    if req == "mingw-clang" {
        var mingw_root: u8[>..] = [];
        guard find_llvm_clang_on_windows(shims_dir[..], self_exe_path, cc_found) else {
            err_out.append("mingw-clang requested but clang was not found");
            return false;
        }
        guard find_mingw_root(shims_dir[..], self_exe_path, mingw_root) else {
            err_out.append("mingw-clang requested but MinGW x86_64-w64-mingw32 sysroot was not found beside gcc");
            return false;
        }
        clutch::set_bounded(out.abi_key, "mingw-clang");
        out.style = STYLE_CC;
        clutch::path_ref_set(out.cc_path, out.path_arena, cc_found[..]);
        push_arg_ref(out.abi_flags, out.path_arena, "--target=x86_64-w64-mingw32");
        var sysroot_flag: u8[>..] = [];
        sysroot_flag.append("--sysroot=");
        sysroot_flag.append(mingw_root[..]);
        push_arg_ref(out.abi_flags, out.path_arena, sysroot_flag[..]);
        push_arg_ref(out.abi_flags, out.path_arena, "-Wno-attributes");
        push_arg_ref(out.abi_flags, out.path_arena, "-Wno-unused-command-line-argument");
        populate_cxx_and_lld(out, shims_dir[..], self_exe_path);
        finalize_toolchain_id(out, goose_home);
        return true;
    }

    if req == "gcc" {
        guard find_tool_safe("gcc", shims_dir[..], self_exe_path, cc_found) else {
            err_out.append("gcc not found on PATH");
            return false;
        }
        clutch::set_bounded(out.abi_key, "gcc");
        out.style = STYLE_CC;
        clutch::path_ref_set(out.cc_path, out.path_arena, cc_found[..]);
        populate_cxx_and_lld(out, shims_dir[..], self_exe_path);
        finalize_toolchain_id(out, goose_home);
        return true;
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
        clutch::set_bounded(out.abi_key, "clang");
        out.style = STYLE_CC;
        clutch::path_ref_set(out.cc_path, out.path_arena, cc_found[..]);
        populate_cxx_and_lld(out, shims_dir[..], self_exe_path);
        finalize_toolchain_id(out, goose_home);
        return true;
    }

    if req == "clang-cl" {
        if is_win {
            let _ = ensure_msvc_env_raw(goose_home);
        }
        guard find_tool_safe("clang-cl", shims_dir[..], self_exe_path, cc_found) else {
            err_out.append("clang-cl not found on PATH");
            return false;
        }
        clutch::set_bounded(out.abi_key, "clang-cl");
        out.style = STYLE_MSVC;
        guard clutch::path_ref_set(out.cc_path, out.path_arena, cc_found[..]) else {
            err_out.append("path overflow storing clang-cl path");
            return false;
        }
        populate_cxx_and_lld(out, shims_dir[..], self_exe_path);
        finalize_toolchain_id(out, goose_home);
        return true;
    }

    if req == "msvc" || req == "cl" {
        if is_win {
            let _ = ensure_msvc_env_raw(goose_home);
        }
        guard find_tool_safe("cl", shims_dir[..], self_exe_path, cc_found) else {
            err_out.append("msvc (cl) not found on PATH");
            return false;
        }
        clutch::set_bounded(out.abi_key, "msvc");
        out.style = STYLE_MSVC;
        guard clutch::path_ref_set(out.cc_path, out.path_arena, cc_found[..]) else {
            err_out.append("path overflow storing cl path");
            return false;
        }
        populate_cxx_and_lld(out, shims_dir[..], self_exe_path);
        finalize_toolchain_id(out, goose_home);
        return true;
    }

    if req == "cc" && !is_win {
        guard find_tool_safe("cc", shims_dir[..], self_exe_path, cc_found) else {
            err_out.append("cc not found on PATH");
            return false;
        }
        clutch::set_bounded(out.abi_key, "cc");
        out.style = STYLE_CC;
        guard clutch::path_ref_set(out.cc_path, out.path_arena, cc_found[..]) else {
            err_out.append("path overflow storing cc path");
            return false;
        }
        populate_cxx_and_lld(out, shims_dir[..], self_exe_path);
        finalize_toolchain_id(out, goose_home);
        return true;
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
        var mingw_root: u8[>..] = [];
        if find_llvm_clang_on_windows(shims_dir[..], self_exe_path, cc_found) &&
            find_mingw_root(shims_dir[..], self_exe_path, mingw_root) {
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
        if find_tool_safe("clang", shims_dir[..], self_exe_path, cc_found) {
            return resolve_toolchain_explicit("clang", goose_home, self_exe_path, out, err_out);
        }
        if find_tool_safe("gcc", shims_dir[..], self_exe_path, cc_found) {
            return resolve_toolchain_explicit("gcc", goose_home, self_exe_path, out, err_out);
        }
        if find_tool_safe("cc", shims_dir[..], self_exe_path, cc_found) {
            return resolve_toolchain_explicit("cc", goose_home, self_exe_path, out, err_out);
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
        if eq <= 0 { continue; }
        let k = line[..eq];
        let v = line[eq + 1..];
        if clutch_sys::setenv(k, v) {
            applied++;
        }
    }
    return applied > 0;
}

// Loads cached Visual Studio INCLUDE/LIB/PATH environment on Windows outside Dev Prompt.
fn ensure_msvc_env_raw(goose_home: const u8[:]) -> bool {
    if clutch_sys::host_os() != 1 {
        return true;
    }
    var inc_v: u8[>..] = [];
    var lib_v: u8[>..] = [];
    if env("INCLUDE", inc_v) && inc_v.len > 0 && env("LIB", lib_v) && lib_v.len > 0 {
        return true;
    }

    // 1. Check clutch's own cached vcvars64.env.
    var cache_env: u8[>..] = [];
    cache_env.append(goose_home);
    cache_env.append("/clutch/vcvars64.env");
    if file_exists(cache_env[..]) {
        var txt: u8[>..] = [];
        if read_file(cache_env[..], txt) && apply_vcvars_env_text(txt[..]) {
            return true;
        }
    }

    // 2. Reuse goose's cached GOOSE_HOME/toolchain/vcvars64-*.env if present.
    var tc_dir: u8[>..] = [];
    tc_dir.append(goose_home);
    tc_dir.append("/toolchain");
    if is_dir(tc_dir[..]) {
        var entries: u8[>..] = [];
        if list_dir(tc_dir[..], entries) {
            var rem: const u8[:] = entries[..];
            while rem.len > 0 {
                let name, rest = clutch::take_next_line(rem);
                rem = rest;
                if clutch::starts_with(name, "vcvars64-") && clutch::ends_with(name, ".env") {
                    var fp: u8[>..] = [];
                    fp.append(tc_dir[..]);
                    fp.push('/');
                    fp.append(name);
                    var txt: u8[>..] = [];
                    if read_file(fp[..], txt) && apply_vcvars_env_text(txt[..]) {
                        return true;
                    }
                }
            }
        }
    }

    // 3. Probe via vswhere.exe + vcvars64.bat once and cache.
    var pf86: u8[>..] = [];
    if !env("ProgramFiles(x86)", pf86) || pf86.len == 0 {
        pf86.append("C:/Program Files (x86)");
    }
    var vswhere: u8[>..] = [];
    clutch::normalize_slashes(pf86[..], vswhere);
    vswhere.append("/Microsoft Visual Studio/Installer/vswhere.exe");
    guard file_exists(vswhere[..]) else { return false; }

    var q_argv: u8[>..] = [];
    q_argv.append(vswhere[..]);
    q_argv.push(0);
    q_argv.append("-latest");
    q_argv.push(0);
    q_argv.append("-prerelease");
    q_argv.push(0);
    q_argv.append("-products");
    q_argv.push(0);
    q_argv.append("*");
    q_argv.push(0);
    q_argv.append("-property");
    q_argv.push(0);
    q_argv.append("installationPath");
    q_argv.push(0);
    var vs_out: u8[>..] = [];
    guard clutch_sys::exec_argv_capture(q_argv[..], vs_out) == 0 else { return false; }
    let vs_line, _ = clutch::take_next_line(vs_out[..]);
    let vs_dir = clutch::trim_ascii(vs_line);
    guard vs_dir.len > 0 else { return false; }

    var vcvars: u8[>..] = [];
    vcvars.append(vs_dir);
    vcvars.append("\\VC\\Auxiliary\\Build\\vcvars64.bat");
    guard file_exists(vcvars[..]) else { return false; }

    var clutch_dir: u8[>..] = [];
    clutch_dir.append(goose_home);
    clutch_dir.append("/clutch");
    let _ = clutch_sys::mkdir_p(clutch_dir[..]);
    var bat_path: u8[>..] = [];
    bat_path.append(clutch_dir[..]);
    bat_path.append("/vcvars64-probe-");
    clutch::append_i64(bat_path, clutch_sys::pid());
    bat_path.append(".bat");
    var bat_src: u8[>..] = [];
    bat_src.append("@echo off\r\ncall \"");
    bat_src.append(vcvars[..]);
    bat_src.append("\" >nul 2>&1\r\nset\r\n");
    guard write_file(bat_path[..], bat_src[..]) else { return false; }

    var cmd_argv: u8[>..] = [];
    cmd_argv.append("cmd.exe");
    cmd_argv.push(0);
    cmd_argv.append("/c");
    cmd_argv.push(0);
    cmd_argv.append(bat_path[..]);
    cmd_argv.push(0);
    var env_dump: u8[>..] = [];
    let rc = clutch_sys::exec_argv_capture(cmd_argv[..], env_dump);
    let _ = delete_file(bat_path[..]);
    guard rc == 0 else { return false; }
    let _ = write_file_atomic(cache_env[..], env_dump[..]);
    return apply_vcvars_env_text(env_dump[..]);
}

fn ensure_msvc_env_if_needed(tc: const ResolvedToolchain&, goose_home: const u8[:]) -> bool {
    if clutch_sys::host_os() != 1 || tc.style != STYLE_MSVC {
        return true;
    }
    return ensure_msvc_env_raw(goose_home);
}
