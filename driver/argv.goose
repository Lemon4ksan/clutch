// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Dual-style C compiler argv parser (cc + msvc), flag separator, and Goose C probe.
namespace clutch_cli;

import std;
import os;
import core.bytes;
import core.path;
import split.scanner;

const STYLE_CC:   i32 = 1;
const STYLE_MSVC: i32 = 2;

root struct ParsedCCArgs {
    path_arena:       clutch::PathOverflowArena = clutch::PathOverflowArena { .. },
    style:            i32                       = STYLE_CC,
    is_version_probe: bool                      = false,
    compile_only:     bool                      = false,
    is_shared:        bool                      = false,
    debug_flag:       bool                      = false,
    opt_level:        u8[..16]                  = [],
    c_inputs:         clutch::PathRef[>..]      = [],
    obj_inputs:       clutch::PathRef[>..]      = [],
    rsp_inputs:       clutch::PathRef[>..]      = [],
    compile_flags:    clutch::PathRef[>..]      = [],
    link_flags:       clutch::PathRef[>..]      = [],
    out_path:         clutch::PathRef           = clutch::PathRef { .. },
    fo_dir:           clutch::PathRef           = clutch::PathRef { .. },
    pdb_path:         clutch::PathRef           = clutch::PathRef { .. },
}

fn reset_parsed_cc_args(out: ParsedCCArgs&) {
    clutch::path_overflow_reset(out.path_arena);
    out.style = STYLE_CC;
    out.is_version_probe = false;
    out.compile_only = false;
    out.is_shared = false;
    out.debug_flag = false;
    out.opt_level.clear();
    out.c_inputs.clear();
    out.obj_inputs.clear();
    out.rsp_inputs.clear();
    out.compile_flags.clear();
    out.link_flags.clear();
    clutch::path_ref_clear(out.out_path);
    clutch::path_ref_clear(out.fo_dir);
    clutch::path_ref_clear(out.pdb_path);
}

fn push_arg_ref(dst: clutch::PathRef[>..]&, arena: clutch::PathOverflowArena&, s: const u8[:]) {
    var r = clutch::PathRef { .. };
    if clutch::path_ref_set(r, arena, s) {
        dst.push(r);
    }
}

fn ascii_ends_with_ci(s: const u8[:], suffix_lower: const u8[:]) -> bool {
    guard s.len >= suffix_lower.len else { return false; }
    let off = s.len - suffix_lower.len;
    for i in suffix_lower.len {
        if clutch::ascii_lower(s[off + i]) != suffix_lower[i] {
            return false;
        }
    }
    return true;
}

fn ascii_starts_with_ci(s: const u8[:], prefix_lower: const u8[:]) -> bool {
    guard s.len >= prefix_lower.len else { return false; }
    for i in prefix_lower.len {
        if clutch::ascii_lower(s[i]) != prefix_lower[i] {
            return false;
        }
    }
    return true;
}

fn is_c_source_path(s: const u8[:]) -> bool {
    return ascii_ends_with_ci(s, ".c");
}

fn is_obj_or_lib_input(s: const u8[:]) -> bool {
    return ascii_ends_with_ci(s, ".o") || ascii_ends_with_ci(s, ".obj") ||
        ascii_ends_with_ci(s, ".a") || ascii_ends_with_ci(s, ".lib");
}

fn is_cc_link_only_flag(arg: const u8[:]) -> bool {
    if clutch::starts_with(arg, "-Wl,") || clutch::starts_with(arg, "-l") ||
        clutch::starts_with(arg, "-L") || clutch::starts_with(arg, "-fuse-ld=") ||
        arg == "-pthread" || arg == "-rdynamic" || arg == "-static" ||
        arg == "-s" || arg == "-pie" || arg == "-no-pie" {
        return true;
    }
    return false;
}

fn is_msvc_link_only_flag(arg: const u8[:]) -> bool {
    if ascii_starts_with_ci(arg, "/stack:") || ascii_starts_with_ci(arg, "/libpath:") ||
        ascii_starts_with_ci(arg, "/subsystem:") || ascii_starts_with_ci(arg, "/defaultlib:") ||
        ascii_starts_with_ci(arg, "/nodefaultlib") || ascii_starts_with_ci(arg, "/link") ||
        ascii_ends_with_ci(arg, ".lib") || clutch::starts_with(arg, "-fuse-ld=") {
        return true;
    }
    return false;
}

fn parse_cc_style_argv(args: const u8[:][:], out: ParsedCCArgs&) {
    var i: i64 = 0;
    while i < args.len {
        let arg = args[i];
        if arg == "--version" || arg == "-V" || arg == "-dumpversion" || arg == "-dumpmachine" {
            out.is_version_probe = true;
            i++;
            continue;
        }
        if arg == "-v" && args.len == 1 {
            out.is_version_probe = true;
            i++;
            continue;
        }
        if arg == "-c" {
            out.compile_only = true;
            i++;
            continue;
        }
        if arg == "-shared" {
            out.is_shared = true;
            i++;
            continue;
        }
        if arg == "-g" || clutch::starts_with(arg, "-g") && arg.len <= 6 && !clutch::starts_with(arg, "-gdwarf-") {
            if arg == "-g" || arg == "-g0" || arg == "-g1" || arg == "-g2" || arg == "-g3" || arg == "-ggdb" {
                if arg != "-g0" { out.debug_flag = true; }
                i++;
                continue;
            }
        }
        if arg == "-O0" || arg == "-O1" || arg == "-O2" || arg == "-O3" || arg == "-Os" || arg == "-Oz" || arg == "-Og" {
            clutch::set_bounded(out.opt_level, arg[1..]);
            i++;
            continue;
        }
        if arg == "-o" && i + 1 < args.len {
            clutch::path_ref_set(out.out_path, out.path_arena, args[i + 1]);
            i += 2;
            continue;
        }
        if clutch::starts_with(arg, "-o") && arg.len > 2 {
            clutch::path_ref_set(out.out_path, out.path_arena, arg[2..]);
            i++;
            continue;
        }
        if (arg == "-I" || arg == "-D" || arg == "-U" || arg == "-include" || arg == "-isystem" || arg == "--param") &&
            i + 1 < args.len {
            push_arg_ref(out.compile_flags, out.path_arena, arg);
            push_arg_ref(out.compile_flags, out.path_arena, args[i + 1]);
            i += 2;
            continue;
        }
        if (arg == "-L" || arg == "-l" || arg == "-Xlinker") && i + 1 < args.len {
            push_arg_ref(out.link_flags, out.path_arena, arg);
            push_arg_ref(out.link_flags, out.path_arena, args[i + 1]);
            i += 2;
            continue;
        }
        if clutch::starts_with(arg, "@") && arg.len > 1 {
            push_arg_ref(out.rsp_inputs, out.path_arena, arg[1..]);
            i++;
            continue;
        }
        if is_cc_link_only_flag(arg) {
            push_arg_ref(out.link_flags, out.path_arena, arg);
            i++;
            continue;
        }
        if !clutch::starts_with(arg, "-") {
            if is_c_source_path(arg) {
                push_arg_ref(out.c_inputs, out.path_arena, arg);
                i++;
                continue;
            }
            if is_obj_or_lib_input(arg) {
                push_arg_ref(out.obj_inputs, out.path_arena, arg);
                i++;
                continue;
            }
        }
        push_arg_ref(out.compile_flags, out.path_arena, arg);
        i++;
    }
}

fn parse_msvc_style_argv(args: const u8[:][:], out: ParsedCCArgs&) {
    var i:            i64  = 0;
    var in_link_tail: bool = false;
    while i < args.len {
        let arg = args[i];
        if in_link_tail {
            push_arg_ref(out.link_flags, out.path_arena, arg);
            i++;
            continue;
        }
        if arg == "--version" || arg == "/?" || arg == "-?" {
            out.is_version_probe = true;
            i++;
            continue;
        }
        if arg == "/link" || arg == "-link" {
            in_link_tail = true;
            push_arg_ref(out.link_flags, out.path_arena, arg);
            i++;
            continue;
        }
        if arg == "/c" || arg == "-c" {
            out.compile_only = true;
            i++;
            continue;
        }
        if arg == "/LD" || arg == "/LDd" || arg == "-LD" {
            out.is_shared = true;
            i++;
            continue;
        }
        if arg == "/Zi" || arg == "/Z7" || arg == "-Zi" || arg == "-Z7" {
            out.debug_flag = true;
            i++;
            continue;
        }
        if arg == "/Od" || arg == "-Od" {
            clutch::set_bounded(out.opt_level, "O0");
            i++;
            continue;
        }
        if arg == "/O1" || arg == "-O1" {
            clutch::set_bounded(out.opt_level, "O1");
            i++;
            continue;
        }
        if arg == "/O2" || arg == "-O2" || arg == "/Ox" {
            clutch::set_bounded(out.opt_level, "O2");
            i++;
            continue;
        }
        if clutch::starts_with(arg, "/Fe:") || clutch::starts_with(arg, "-Fe:") {
            clutch::path_ref_set(out.out_path, out.path_arena, arg[4..]);
            i++;
            continue;
        }
        if clutch::starts_with(arg, "/Fe") && arg.len > 3 {
            clutch::path_ref_set(out.out_path, out.path_arena, arg[3..]);
            i++;
            continue;
        }
        if clutch::starts_with(arg, "/Fo:") || clutch::starts_with(arg, "-Fo:") {
            clutch::path_ref_set(out.fo_dir, out.path_arena, arg[4..]);
            i++;
            continue;
        }
        if clutch::starts_with(arg, "/Fo") && arg.len > 3 {
            clutch::path_ref_set(out.fo_dir, out.path_arena, arg[3..]);
            i++;
            continue;
        }
        if clutch::starts_with(arg, "/Fd:") || clutch::starts_with(arg, "-Fd:") {
            clutch::path_ref_set(out.pdb_path, out.path_arena, arg[4..]);
            i++;
            continue;
        }
        if (arg == "/I" || arg == "/D" || arg == "/U" || arg == "/FI") && i + 1 < args.len {
            push_arg_ref(out.compile_flags, out.path_arena, arg);
            push_arg_ref(out.compile_flags, out.path_arena, args[i + 1]);
            i += 2;
            continue;
        }
        if clutch::starts_with(arg, "@") && arg.len > 1 {
            push_arg_ref(out.rsp_inputs, out.path_arena, arg[1..]);
            i++;
            continue;
        }
        if is_msvc_link_only_flag(arg) {
            push_arg_ref(out.link_flags, out.path_arena, arg);
            i++;
            continue;
        }
        if !clutch::starts_with(arg, "/") && !clutch::starts_with(arg, "-") {
            if is_c_source_path(arg) {
                push_arg_ref(out.c_inputs, out.path_arena, arg);
                i++;
                continue;
            }
            if is_obj_or_lib_input(arg) {
                push_arg_ref(out.obj_inputs, out.path_arena, arg);
                i++;
                continue;
            }
        }
        push_arg_ref(out.compile_flags, out.path_arena, arg);
        i++;
    }
}

fn parse_cc_argv(args: const u8[:][:], default_style: i32, out: ParsedCCArgs&) {
    reset_parsed_cc_args(out);
    out.style = if default_style == STYLE_MSVC { STYLE_MSVC } else { STYLE_CC };
    if args.len == 0 {
        out.is_version_probe = true;
        return;
    }
    if out.style == STYLE_MSVC {
        parse_msvc_style_argv(args, out);
    } else {
        parse_cc_style_argv(args, out);
    }
}

// Probes up to 64 bytes of the first `.c` input to decide passthrough vs Goose shard build.
fn is_passthrough_invocation(parsed: const ParsedCCArgs&) -> bool {
    if parsed.is_version_probe || parsed.compile_only || parsed.c_inputs.len != 1 {
        return true;
    }
    let c_path = clutch::path_ref_view(parsed.c_inputs[0], parsed.path_arena);
    guard c_path.len > 0 else { return true; }
    var head: u8[>..] = [];
    let got = read_file(c_path, 0, 64, head);
    guard got > 0 else { return true; }
    return !clutch::is_goose_c(head[..]);
}
