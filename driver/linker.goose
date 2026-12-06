// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Response-file (@objs.rsp) quoting and final executable/shared-library link driver.
namespace clutch_cli;

import std;
import os;
import core.bytes;
import core.config;
import core.path;
import sys.proc;
import sys.fs;
import .argv;
import .toolchain;

// Formats a file path for inclusion in a `@objs.rsp` response file.
// STYLE_CC uses GNU/Clang response-file quoting (backslash-escaped quotes and backslashes).
// STYLE_MSVC uses Windows CommandLineToArgvW quoting (doubling backslashes before quotes and trailing backslash).
fn format_rsp_path(path: const u8[:], style: i32, out: u8[>..]&) {
    if style == STYLE_MSVC {
        var needs_q = path.len == 0;
        for c in path {
            if c == ' ' || c == '\t' || c == '"' {
                needs_q = true;
                break;
            }
        }
        if !needs_q {
            out.append(path);
            return;
        }
        out.push('"');
        var bs: i64 = 0;
        for c in path {
            if c == '\\' {
                bs++;
            } else if c == '"' {
                for _ in bs * 2 + 1 { out.push('\\'); }
                out.push('"');
                bs = 0;
            } else {
                for _ in bs { out.push('\\'); }
                out.push(c);
                bs = 0;
            }
        }
        for _ in bs * 2 { out.push('\\'); }
        out.push('"');
        return;
    }

    // GNU / Clang `@rsp` syntax: always normalize slashes or escape backslashes & quotes.
    var needs_q = path.len == 0;
    for c in path {
        if c == ' ' || c == '\t' || c == '"' || c == '\\' || c == '\'' {
            needs_q = true;
            break;
        }
    }
    if !needs_q {
        out.append(path);
        return;
    }
    out.push('"');
    for c in path {
        if c == '\\' || c == '"' {
            out.push('\\');
        }
        out.push(c);
    }
    out.push('"');
}

fn push_nul_arg(argv_nul: u8[>..]&, arg: const u8[:]) {
    argv_nul.append(arg);
    argv_nul.push(0);
}

fn push_prefixed_nul_arg(argv_nul: u8[>..]&, prefix: const u8[:], val: const u8[:]) {
    argv_nul.append(prefix);
    argv_nul.append(val);
    argv_nul.push(0);
}

fn append_sanitizer_link_flags(
    tc:                const ResolvedToolchain&,
    active_sanitizers: const u8[:],
    argv_nul:          u8[>..]&,
) {
    guard active_sanitizers.len > 0 else { return; }
    if tc.style == STYLE_MSVC {
        var rem: const u8[:] = active_sanitizers;
        while rem.len > 0 {
            let tok, rest = clutch::take_next_delim(rem, ',');
            rem = rest;
            let t = clutch::trim_ascii(tok);
            if t == "address" {
                push_nul_arg(argv_nul, "/fsanitize=address");
            } else if t == "undefined" && tc.abi_key[..] == "clang-cl" {
                push_nul_arg(argv_nul, "-fsanitize=undefined");
            }
        }
        return;
    }
    push_prefixed_nul_arg(argv_nul, "-fsanitize=", active_sanitizers);
}

fn append_rsp_inputs(
    refs:  const clutch::PathRef[:],
    arena: const clutch::PathOverflowArena&,
    style: i32,
    out:   u8[>..]&,
) {
    for i in refs.len {
        let p = clutch::path_ref_view(refs[i], arena);
        if p.len == 0 { continue; }
        format_rsp_path(p, style, out);
        out.push('\n');
    }
}

fn validate_thin_lto_prereqs(tc: const ResolvedToolchain&, is_macos: bool, err_out: u8[>..]&) -> bool {
    if tc.abi_key[..] != "clang" && tc.abi_key[..] != "mingw-clang" && tc.abi_key[..] != "clang-cl" {
        err_out.append("lto = \"thin\" requires clang, mingw-clang, or clang-cl (got ");
        err_out.append(tc.abi_key[..]);
        err_out.append(")");
        return false;
    }
    let lld_p = clutch::path_ref_view(tc.lld_path, tc.path_arena);
    if !is_macos && lld_p.len == 0 {
        err_out.append("lto = \"thin\" requires lld / lld-link on PATH or beside clang");
        return false;
    }
    return true;
}

fn push_thin_lto_link_flags(is_macos: bool, argv_nul: u8[>..]&) {
    push_nul_arg(argv_nul, "-flto=thin");
    if !is_macos {
        push_nul_arg(argv_nul, "-fuse-ld=lld");
    }
}

fn link_objects(
    tc:                const ResolvedToolchain&,
    cfg:               const clutch::ClutchConfig&,
    parsed_args:       const ParsedCCArgs&,
    obj_paths:         const clutch::PathRef[:],
    obj_arena:         const clutch::PathOverflowArena&,
    active_sanitizers: const u8[:],
    work_dir:          const u8[:],
    link_ms_out:       i64&,
    err_out:           u8[>..]&,
) -> bool {
    link_ms_out = 0;
    err_out.clear();

    let is_macos = clutch_sys::host_os() == 3;
    let use_thin_lto = cfg.lto[..] == "thin";
    if use_thin_lto {
        guard validate_thin_lto_prereqs(tc, is_macos, err_out) else { return false; }
    }

    guard clutch_sys::mkdir_p(work_dir) else {
        err_out.append("cannot create link work dir: ");
        err_out.append(work_dir);
        return false;
    }

    // Write `@objs.rsp` to stay well under Windows's 32,767-char CreateProcess limit.
    var rsp_path: u8[>..] = [];
    rsp_path.append(work_dir);
    rsp_path.append("/objs.rsp");

    var rsp_body: u8[>..] = [];
    append_rsp_inputs(obj_paths, obj_arena, tc.style, rsp_body);
    append_rsp_inputs(parsed_args.obj_inputs[..], parsed_args.path_arena, tc.style, rsp_body);
    guard write_file(rsp_path[..], rsp_body[..]) else {
        err_out.append("cannot write response file: ");
        err_out.append(rsp_path[..]);
        return false;
    }

    var argv_nul: u8[>..] = [];
    let cc_p = clutch::path_ref_view(tc.cc_path, tc.path_arena);
    push_nul_arg(argv_nul, cc_p);

    for i in tc.abi_flags.len {
        push_nul_arg(argv_nul, clutch::path_ref_view(tc.abi_flags[i], tc.path_arena));
    }

    let out_p = clutch::path_ref_view(parsed_args.out_path, parsed_args.path_arena);

    if tc.style == STYLE_MSVC {
        push_nul_arg(argv_nul, "/nologo");
        if parsed_args.is_shared { push_nul_arg(argv_nul, "/LD"); }
        if parsed_args.debug_flag { push_nul_arg(argv_nul, "/Zi"); }
    } else if parsed_args.is_shared {
        push_nul_arg(argv_nul, "-shared");
    }
    if use_thin_lto {
        push_thin_lto_link_flags(is_macos, argv_nul);
    }
    append_sanitizer_link_flags(tc, active_sanitizers, argv_nul);

    if tc.style == STYLE_MSVC {
        if out_p.len > 0 { push_prefixed_nul_arg(argv_nul, "/Fe:", out_p); }
        let fo_p = clutch::path_ref_view(parsed_args.fo_dir, parsed_args.path_arena);
        if fo_p.len > 0 { push_prefixed_nul_arg(argv_nul, "/Fo:", fo_p); }
        let pdb_p = clutch::path_ref_view(parsed_args.pdb_path, parsed_args.path_arena);
        if pdb_p.len > 0 { push_prefixed_nul_arg(argv_nul, "/Fd:", pdb_p); }
        push_prefixed_nul_arg(argv_nul, "@", rsp_path[..]);
    } else {
        push_prefixed_nul_arg(argv_nul, "@", rsp_path[..]);
        if out_p.len > 0 {
            push_nul_arg(argv_nul, "-o");
            push_nul_arg(argv_nul, out_p);
        }
    }
    for i in parsed_args.rsp_inputs.len {
        push_prefixed_nul_arg(argv_nul, "@", clutch::path_ref_view(parsed_args.rsp_inputs[i], parsed_args.path_arena));
    }
    for i in parsed_args.link_flags.len {
        let lf = clutch::path_ref_view(parsed_args.link_flags[i], parsed_args.path_arena);
        if tc.style != STYLE_MSVC && tc.abi_key[..] == "mingw-clang" && lf.len > 11 &&
            clutch::starts_with(lf, "-Wl,") && ascii_starts_with_ci(lf[4..], "/stack:") {
            push_prefixed_nul_arg(argv_nul, "-Wl,--stack,", lf[11..]);
        } else {
            push_nul_arg(argv_nul, lf);
        }
    }
    var ld_rem: const u8[:] = cfg.ld_flags[..];
    while ld_rem.len > 0 {
        let f, rest = clutch::take_next_line(ld_rem);
        ld_rem = rest;
        if f.len > 0 { push_nul_arg(argv_nul, f); }
    }

    let t0 = clock_ns();
    rsp_body.clear();
    var rc = clutch_sys::exec_argv_capture(argv_nul[..], rsp_body);
    // Retry once on transient parallel package-build link races (when another `goose build`
    // is mid-swap on a shared `@link-*.rsp` package object).
    if rc != 0 && parsed_args.rsp_inputs.len > 0 &&
        (clutch::index_of(rsp_body[..], "undefined symbol") >= 0 ||
            clutch::index_of(rsp_body[..], "unknown file type") >= 0 ||
            clutch::index_of(rsp_body[..], "cannot open") >= 0 ||
            clutch::index_of(rsp_body[..], "Permission denied") >= 0) {
            sleep_ms(300);
            rsp_body.clear();
            rc = clutch_sys::exec_argv_capture(argv_nul[..], rsp_body);
        }
    link_ms_out = (clock_ns() - t0) / 1000000;
    if rc != 0 {
        err_out.append("link failed (exit ");
        clutch::append_i64(err_out, rc);
        err_out.append("):\n");
        err_out.append(rsp_body[..]);
        return false;
    }
    return true;
}
