// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// `goosew` (--target c --c-split-dir) frontend driver reusing clutch's C shard pool and linker.
namespace clutch_cli;

import std;
import os;
import goose_core from "github.com/Lemon4ksan/goose-core@v0.1.0";
import core.bytes;
import core.hash;
import core.config;
import core.build_sidecar;
import core.path;
import split.partition;
import split.emit;
import sys.proc;
import sys.fs;
import driver.argv;
import driver.toolchain;
import driver.cache;
import driver.pool;
import driver.linker;

root struct GoosewBuildOpts {
    path_arena:    clutch::PathOverflowArena = clutch::PathOverflowArena { .. },
    src_file:      clutch::PathRef           = clutch::PathRef { .. },
    out_path:      clutch::PathRef           = clutch::PathRef { .. },
    stdlib_dir:    clutch::PathRef           = clutch::PathRef { .. },
    stack_reserve: u8[..32]                  = [],
    opt_level:     u8[..16]                  = [],
    gw_jobs:       i64                       = 0,
    debug_flag:    bool                      = false,
    is_shared:     bool                      = false,
    is_dry_run:    bool                      = false,
}

fn goosew_opt_level(opt_s: const u8[:]) -> const u8[:] {
    if opt_s == "O0" || opt_s == "Od" || opt_s == "Og" { return "-O0"; }
    if opt_s == "O1" { return "-O1"; }
    return "-O2";
}

fn parse_gw_opt_value(a: const u8[:], opts: GoosewBuildOpts&) -> bool {
    guard a.len >= 3 else { return false; }
    if a == "-O0" || a == "-O1" || a == "-O2" || a == "-O3" || a == "-Os" || a == "-Oz" || a == "-Og" {
        clutch::set_bounded(opts.opt_level, a[1..]);
        return true;
    }
    if a == "/Od" { clutch::set_bounded(opts.opt_level, "O0"); return true; }
    if a == "/O1" || a == "/O2" { clutch::set_bounded(opts.opt_level, a[1..]); return true; }
    return false;
}

fn try_gw_bool_or_skip_flag(a: const u8[:], has_next: bool, i: i64&, opts: GoosewBuildOpts&) -> bool {
    if a == "--no-bce" || a == "--standalone" { i++; return true; }
    if a == "--cc" && has_next { i += 2; return true; }
    if a == "--shared" { opts.is_shared = true; i++; return true; }
    if a == "--dry-run" { opts.is_dry_run = true; i++; return true; }
    if a == "-g" || a == "--debug" || a == "--debug-info" { opts.debug_flag = true; i++; return true; }
    return false;
}

fn try_gw_value_flag(a: const u8[:], next_v: const u8[:], i: i64&, opts: GoosewBuildOpts&) -> bool {
    if a == "-o" {
        let _ = clutch::path_ref_set(opts.out_path, opts.path_arena, next_v);
        i += 2;
        return true;
    }
    if a == "--stdlib" {
        let _ = clutch::path_ref_set(opts.stdlib_dir, opts.path_arena, next_v);
        i += 2;
        return true;
    }
    if a == "--stack-reserve" {
        clutch::set_bounded(opts.stack_reserve, next_v);
        i += 2;
        return true;
    }
    if a == "--jobs" || a == "-j" {
        let n, ok = clutch::parse_i64(next_v);
        if ok && n > 0 { opts.gw_jobs = n; }
        i += 2;
        return true;
    }
    return false;
}

fn step_goosew_arg(
    goose_args:       const clutch::PathRef[:],
    goose_args_arena: const clutch::PathOverflowArena&,
    i:                i64&,
    opts:             GoosewBuildOpts&,
) {
    let cur = i;
    let argc = goose_args.len;
    guard cur >= 0 && cur < argc else { i = argc; return; }
    let a = clutch::path_ref_view(goose_args[cur], goose_args_arena);
    let nxt = cur + 1;
    let has_next = nxt > cur && nxt < argc;
    let next_v = if has_next && nxt >= 0 && nxt < argc {
        clutch::path_ref_view(goose_args[nxt], goose_args_arena)
    } else {
        ""
    };

    if try_gw_bool_or_skip_flag(a, has_next, i, opts) { return; }
    if has_next && try_gw_value_flag(a, next_v, i, opts) { return; }
    if parse_gw_opt_value(a, opts) { i++; return; }
    if goose_flag_takes_value(a) && has_next { i += 2; return; }
    if !clutch::starts_with(a, "-") && clutch::ends_with(a, ".goose") && clutch::path_ref_len(opts.src_file) == 0 {
        let _ = clutch::path_ref_set(opts.src_file, opts.path_arena, a);
    }
    i++;
}

fn parse_goosew_build_opts(
    goose_args:       const clutch::PathRef[:],
    goose_args_arena: const clutch::PathOverflowArena&,
    forced_out_path:  const u8[:],
    sess:             const SessionManifest&,
    cfg:              const clutch::ClutchConfig&,
    out:              GoosewBuildOpts&,
) -> bool {
    let argc = goose_args.len;
    var i: i64 = 0;
    while i >= 0 && i < argc {
        step_goosew_arg(goose_args, goose_args_arena, i, out);
    }
    guard clutch::path_ref_len(out.src_file) > 0 else {
        write_stderr("clutch build --frontend goosew: missing .goose input file\n");
        return false;
    }
    if forced_out_path.len > 0 {
        let _ = clutch::path_ref_set(out.out_path, out.path_arena, forced_out_path);
    } else if clutch::path_ref_len(out.out_path) == 0 {
        var stem: u8[>..] = [];
        run_path_stem(clutch::path_ref_view(out.src_file, out.path_arena), stem);
        if clutch_sys::host_os() == 1 { stem.append(".exe"); }
        let _ = clutch::path_ref_set(out.out_path, out.path_arena, stem[..]);
    }
    if sess.c_opt.len > 0 {
        clutch::set_bounded(out.opt_level, sess.c_opt[..]);
    } else if cfg.opt_override.len > 0 {
        clutch::set_bounded(out.opt_level, cfg.opt_override[..]);
    } else if out.opt_level.len == 0 && sess.cli_opt.len > 0 {
        clutch::set_bounded(out.opt_level, sess.cli_opt[..]);
    } else if out.opt_level.len == 0 {
        clutch::set_bounded(out.opt_level, "O2");
    }
    return true;
}

fn goosew_unit_kind(filename: const u8[:]) -> i32 {
    if filename == "runtime.c" { return clutch::SHARD_RUNTIME; }
    if filename == "unit-entry.c" { return clutch::SHARD_ENTRY; }
    return clutch::SHARD_CODE;
}

fn push_hashed_c_shard(
    emit_res: clutch::EmitResult&,
    name:     const u8[:],
    ns:       const u8[:],
    kind:     i32,
    c_path:   const u8[:],
) -> bool {
    var content: u8[>..] = [];
    guard read_file(c_path, content) else {
        write_stderr("clutch (goosew): cannot read C unit: ");
        write_stderr(c_path);
        write_stderr("\n");
        return false;
    }
    var shard = clutch::EmittedShard {
        kind:    kind,
        c_bytes: content.len,
        ..
    };
    clutch::set_bounded(shard.name, name);
    guard clutch::path_ref_set(shard.ns, emit_res.path_arena, ns) else { return false; }
    guard clutch::path_ref_set(shard.c_path, emit_res.path_arena, c_path) else { return false; }
    clutch::sha256_hex(content[..], shard.content_sha256);
    emit_res.shards.push(shard);
    return true;
}

fn collect_manifest_shards(split_dir: const u8[:], emit_res: clutch::EmitResult&) -> i64, bool {
    var mpath: u8[>..] = [];
    mpath.append(split_dir);
    mpath.append("/manifest.txt");
    var mtxt: u8[>..] = [];
    guard read_file(mpath[..], mtxt) else {
        write_stderr("clutch (goosew): missing manifest.txt in split directory\n");
        return 0, false;
    }
    var total_bytes: i64         = 0;
    var rem:         const u8[:] = mtxt[..];
    var unit_p:      u8[>..]     = [];
    var stem:        u8[>..]     = [];
    while rem.len > 0 {
        let line, rest = clutch::take_next_line(rem);
        rem = rest;
        let name = clutch::trim_ascii(line);
        if name.len == 0 { continue; }
        unit_p.clear();
        unit_p.append(split_dir);
        unit_p.push('/');
        unit_p.append(name);
        run_path_stem(name, stem);
        let kind = goosew_unit_kind(name);
        guard push_hashed_c_shard(emit_res, stem[..], "goosew", kind, unit_p[..]) else {
            return 0, false;
        }
        let last_i = emit_res.shards.len - 1;
        if last_i >= 0 && last_i < emit_res.shards.len {
            total_bytes += emit_res.shards[last_i].c_bytes;
        }
    }
    let _ = clutch::path_ref_set(emit_res.common_rt_path, emit_res.path_arena, mpath[..]);
    return total_bytes, true;
}

fn path_list_contains(list: const clutch::PathRef[:], arena: const clutch::PathOverflowArena&, val: const u8[:]) -> bool {
    for &item in list {
        if clutch::path_ref_view(item, arena) == val { return true; }
    }
    return false;
}

fn add_unique_path(list: clutch::PathRef[>..]&, arena: clutch::PathOverflowArena&, val: const u8[:]) {
    let t = clutch::trim_ascii(val);
    if t.len == 0 || path_list_contains(list[..], arena, t) { return; }
    var r = clutch::PathRef { .. };
    if clutch::path_ref_set(r, arena, t) { list.push(r); }
}

fn collect_build_sidecar_paths(
    deps_json_path: const u8[:],
    src_file:       const u8[:],
    out_paths:      clutch::PathRef[>..]&,
    out_arena:      clutch::PathOverflowArena&,
) {
    var deps_txt: u8[>..] = [];
    if read_file(deps_json_path, deps_txt) {
        clutch::extract_goosew_deps_build_paths(deps_txt[..], out_paths, out_arena);
    }
    var src_dir: u8[>..] = [];
    dir_of_path(src_file, src_dir);
    var stem: u8[>..] = [];
    run_path_stem(src_file, stem);
    var sib: u8[>..] = [];
    if src_dir.len > 0 {
        sib.append(src_dir[..]);
        sib.push('/');
    }
    sib.append(stem[..]);
    sib.append(".build");
    if file_exists(sib[..]) {
        var norm: u8[>..] = [];
        clutch::normalize_slashes(sib[..], norm);
        add_unique_path(out_paths, out_arena, norm[..]);
    }
}

fn parse_discovered_sidecars(
    build_paths: const clutch::PathRef[:],
    build_arena: const clutch::PathOverflowArena&,
    spec:        clutch::BuildSidecarSpec&,
    inc_dirs:    clutch::PathRef[>..]&,
    inc_arena:   clutch::PathOverflowArena&,
) -> bool {
    let hos = clutch_sys::host_os();
    var txt:  u8[>..] = [];
    var bdir: u8[>..] = [];
    for &bp_ref in build_paths {
        let bp = clutch::path_ref_view(bp_ref, build_arena);
        txt.clear();
        if !read_file(bp, txt) { continue; }
        dir_of_path(bp, bdir);
        let dir_v: const u8[:] = if bdir.len > 0 { bdir[..] } else { "." };
        guard clutch::parse_build_sidecar(txt[..], dir_v, hos, spec) else {
            write_stderr("clutch (goosew): failed to parse sidecar: ");
            write_stderr(bp);
            write_stderr("\n");
            return false;
        }
        add_unique_path(inc_dirs, inc_arena, dir_v);
    }
    for &ic in spec.c_includes {
        add_unique_path(inc_dirs, inc_arena, clutch::path_ref_view(ic, spec.path_arena));
    }
    return true;
}

fn add_sidecar_c_sources(spec: const clutch::BuildSidecarSpec&, emit_res: clutch::EmitResult&) -> i64, bool {
    var total_bytes: i64      = 0;
    var stem:        u8[>..]  = [];
    var sname:       u8[..96] = [];
    var i:           i64      = 0;
    for &src_ref in spec.c_sources {
        let cp = clutch::path_ref_view(src_ref, spec.path_arena);
        if !file_exists(cp) {
            write_stderr("clutch (goosew): missing C source from .build sidecar: ");
            write_stderr(cp);
            write_stderr("\n");
            return 0, false;
        }
        run_path_stem(cp, stem);
        sname.clear();
        sname.append("shim_");
        if i < 10 { sname.push('0'); }
        clutch::append_i64(sname, i);
        sname.push('_');
        let avail = sname.cap - sname.len;
        let take = min(stem.len, max(avail, 0));
        if take > 0 && take <= stem.len { sname.append(stem[..take]); }
        guard push_hashed_c_shard(emit_res, sname[..], "c_shim", clutch::SHARD_DATA, cp) else {
            return 0, false;
        }
        let last_i = emit_res.shards.len - 1;
        if last_i >= 0 && last_i < emit_res.shards.len {
            total_bytes += emit_res.shards[last_i].c_bytes;
        }
        i++;
    }
    return total_bytes, true;
}

fn hash_one_header(dir: const u8[:], entry: const u8[:], h: clutch::Sha256&) {
    var fp: u8[>..] = [];
    fp.append(dir);
    fp.push('/');
    fp.append(entry);
    var buf: u8[>..] = [];
    if read_file(fp[..], buf) {
        clutch::sha256_update(h, entry);
        clutch::sha256_update(h, "\n");
        clutch::sha256_update(h, buf[..]);
        clutch::sha256_update(h, "\n");
    }
}

fn hash_dir_headers(dir: const u8[:], h: clutch::Sha256&) {
    var listing: u8[>..] = [];
    if !is_dir(dir) || !list_dir(dir, listing) { return; }
    var rem: const u8[:] = listing[..];
    while rem.len > 0 {
        let entry, rest = clutch::take_next_line(rem);
        rem = rest;
        if clutch::ends_with(entry, ".h") {
            hash_one_header(dir, entry, h);
        }
    }
}

fn compute_goosew_common_sha(
    goosew_ver: const u8[:],
    spec:       const clutch::BuildSidecarSpec&,
    inc_dirs:   const clutch::PathRef[:],
    inc_arena:  const clutch::PathOverflowArena&,
    out_sha:    u8[..64]&,
) {
    var h = clutch::Sha256 { .. };
    clutch::sha256_update(h, "goosew-common-v1\n");
    clutch::sha256_update(h, goosew_ver);
    clutch::sha256_update(h, "\n");
    for &d in spec.c_defines {
        clutch::sha256_update(h, "D=");
        clutch::sha256_update(h, clutch::path_ref_view(d, spec.path_arena));
        clutch::sha256_update(h, "\n");
    }
    for &dir_ref in inc_dirs {
        hash_dir_headers(clutch::path_ref_view(dir_ref, inc_arena), h);
    }
    out_sha.clear();
    clutch::sha256_final_hex(h, out_sha);
}

fn append_sidecar_define_flag(
    def_v:       const u8[:],
    style:       i32,
    parsed_args: ParsedCCArgs&,
) {
    if def_v.len == 0 { return; }
    if clutch::starts_with(def_v, "-D") || clutch::starts_with(def_v, "/D") {
        push_arg_ref(parsed_args.compile_flags, parsed_args.path_arena, def_v);
        return;
    }
    var buf: u8[>..] = [];
    buf.append(if style == STYLE_MSVC { "/D" } else { "-D" });
    buf.append(def_v);
    push_arg_ref(parsed_args.compile_flags, parsed_args.path_arena, buf[..]);
}

fn append_sidecar_lib_flag(
    lib_v:       const u8[:],
    style:       i32,
    parsed_args: ParsedCCArgs&,
) {
    if lib_v.len == 0 { return; }
    if clutch::starts_with(lib_v, "-") || (style == STYLE_MSVC && clutch::starts_with(lib_v, "/")) {
        push_arg_ref(parsed_args.link_flags, parsed_args.path_arena, lib_v);
        return;
    }
    let has_sep = clutch::index_of_byte(lib_v, '/') >= 0 || clutch::index_of_byte(lib_v, '\\') >= 0;
    if has_sep || is_obj_or_lib_input(lib_v) {
        push_arg_ref(parsed_args.obj_inputs, parsed_args.path_arena, lib_v);
        return;
    }
    var buf: u8[>..] = [];
    if style == STYLE_MSVC {
        buf.append(lib_v);
        buf.append(".lib");
    } else {
        buf.append("-l");
        buf.append(lib_v);
    }
    push_arg_ref(parsed_args.link_flags, parsed_args.path_arena, buf[..]);
}

fn append_sidecar_cc_flags(
    tc:          const ResolvedToolchain&,
    spec:        const clutch::BuildSidecarSpec&,
    inc_dirs:    const clutch::PathRef[:],
    inc_arena:   const clutch::PathOverflowArena&,
    parsed_args: ParsedCCArgs&,
) {
    var inc_buf: u8[>..] = [];
    let inc_pref = if tc.style == STYLE_MSVC { "/I" } else { "-I" };
    for &dr in inc_dirs {
        inc_buf.clear();
        inc_buf.append(inc_pref);
        inc_buf.append(clutch::path_ref_view(dr, inc_arena));
        push_arg_ref(parsed_args.compile_flags, parsed_args.path_arena, inc_buf[..]);
    }
    for &def_ref in spec.c_defines {
        append_sidecar_define_flag(clutch::path_ref_view(def_ref, spec.path_arena), tc.style, parsed_args);
    }
    let extra_flags = if tc.style == STYLE_MSVC { spec.c_flags_msvc[..] } else { spec.c_flags_cc[..] };
    for &f in extra_flags {
        push_arg_ref(parsed_args.compile_flags, parsed_args.path_arena, clutch::path_ref_view(f, spec.path_arena));
    }
}

fn append_goosew_link_flags(
    tc:          const ResolvedToolchain&,
    cfg:         const clutch::ClutchConfig&,
    spec:        const clutch::BuildSidecarSpec&,
    hos:         i32,
    parsed_args: ParsedCCArgs&,
) {
    for &lb in spec.c_libs {
        append_sidecar_lib_flag(clutch::path_ref_view(lb, spec.path_arena), tc.style, parsed_args);
    }
    if hos != 1 && tc.style == STYLE_CC {
        push_arg_ref(parsed_args.link_flags, parsed_args.path_arena, "-lpthread");
        push_arg_ref(parsed_args.link_flags, parsed_args.path_arena, "-lm");
    }
    if hos == 1 && !goose_core::contains_fold(cfg.ld_flags[..], "stack") {
        let stk = if tc.style == STYLE_MSVC { "/STACK:16777216" } else { "-Wl,--stack,16777216" };
        push_arg_ref(parsed_args.link_flags, parsed_args.path_arena, stk);
    }
}

fn build_goosew_cc_args(
    tc:          const ResolvedToolchain&,
    cfg:         const clutch::ClutchConfig&,
    opts:        const GoosewBuildOpts&,
    spec:        const clutch::BuildSidecarSpec&,
    inc_dirs:    const clutch::PathRef[:],
    inc_arena:   const clutch::PathOverflowArena&,
    parsed_args: ParsedCCArgs&,
) {
    reset_parsed_cc_args(parsed_args);
    parsed_args.style = tc.style;
    parsed_args.debug_flag = opts.debug_flag;
    parsed_args.is_shared = opts.is_shared;
    clutch::set_bounded(parsed_args.opt_level, opts.opt_level[..]);
    let _ = clutch::path_ref_copy(parsed_args.out_path, parsed_args.path_arena, opts.out_path, opts.path_arena);

    let hos = clutch_sys::host_os();
    let std_flag = if tc.style == STYLE_MSVC { "/std:c11" } else { "-std=c11" };
    push_arg_ref(parsed_args.compile_flags, parsed_args.path_arena, std_flag);
    if tc.style != STYLE_MSVC && hos == 1 {
        push_arg_ref(parsed_args.compile_flags, parsed_args.path_arena, "-Wno-attributes");
    }
    append_sidecar_cc_flags(tc, spec, inc_dirs, inc_arena, parsed_args);
    append_goosew_link_flags(tc, cfg, spec, hos, parsed_args);
}

fn run_goosew_frontend(
    goosew_path: const u8[:],
    opts:        const GoosewBuildOpts&,
    split_dir:   const u8[:],
    gw_cache:    const u8[:],
    deps_json:   const u8[:],
    c_units:     i64,
    gw_ms:       i64&,
) -> i32 {
    var argv: u8[>..] = [];
    push_nul_arg(argv, goosew_path);
    push_nul_arg(argv, clutch::path_ref_view(opts.src_file, opts.path_arena));
    push_nul_arg(argv, "--target");
    push_nul_arg(argv, "c");
    push_nul_arg(argv, "--c-split-dir");
    push_nul_arg(argv, split_dir);
    var u_buf: u8[..24] = [];
    clutch::append_i64(u_buf, c_units);
    push_nul_arg(argv, "--c-units");
    push_nul_arg(argv, u_buf[..]);
    if gw_cache.len > 0 {
        push_nul_arg(argv, "--cache-dir");
        push_nul_arg(argv, gw_cache);
    }
    push_nul_arg(argv, "--wasm-deps");
    push_nul_arg(argv, deps_json);
    push_nul_arg(argv, goosew_opt_level(opts.opt_level[..]));
    if opts.debug_flag { push_nul_arg(argv, "--debug"); }
    if clutch::path_ref_len(opts.stdlib_dir) > 0 {
        push_nul_arg(argv, "--stdlib");
        push_nul_arg(argv, clutch::path_ref_view(opts.stdlib_dir, opts.path_arena));
    }
    if opts.stack_reserve.len > 0 {
        push_nul_arg(argv, "--stack-reserve");
        push_nul_arg(argv, opts.stack_reserve[..]);
    }
    if opts.gw_jobs > 0 {
        var j_buf: u8[..24] = [];
        clutch::append_i64(j_buf, opts.gw_jobs);
        push_nul_arg(argv, "--jobs");
        push_nul_arg(argv, j_buf[..]);
    }
    let t0 = clock_ns();
    let rc = clutch_sys::exec_argv_passthrough(argv[..]);
    gw_ms = (clock_ns() - t0) / 1000000;
    return rc;
}

fn prepare_goosew_work_dir(out_p: const u8[:], keep_shards: bool, work_dir: u8[>..]&, split_dir: u8[>..]&, deps_json: u8[>..]&) -> bool {
    var out_dir: u8[>..] = [];
    dir_of_path(out_p, out_dir);
    if out_dir.len > 0 { let _ = clutch_sys::mkdir_p(out_dir[..]); }
    work_dir.clear();
    work_dir.append(if out_dir.len > 0 { out_dir[..] } else { "." });
    work_dir.append("/clutch_goosew");
    if !keep_shards {
        work_dir.push('_');
        clutch::append_i64(work_dir, clutch_sys::pid());
        work_dir.push('_');
        clutch::append_i64(work_dir, clock_ns());
    }
    split_dir.clear();
    split_dir.append(work_dir[..]);
    split_dir.append("/split");
    deps_json.clear();
    deps_json.append(work_dir[..]);
    deps_json.append("/deps.json");
    guard clutch_sys::mkdir_p(split_dir[..]) else {
        write_stderr("clutch (goosew): cannot create split work directory\n");
        return false;
    }
    return true;
}

fn print_goosew_summary(comp_res: const CompileRunResult&, gw_ms: i64, link_ms: i64) {
    var msg: u8[>..] = [];
    msg.append("clutch (goosew): ");
    clutch::append_i64(msg, comp_res.hits);
    msg.push('/');
    clutch::append_i64(msg, comp_res.hits + comp_res.misses);
    msg.append(" cache hits | front ");
    clutch::append_i64(msg, gw_ms);
    msg.append("ms | cc ");
    clutch::append_i64(msg, comp_res.wall_ms);
    msg.append("ms | link ");
    clutch::append_i64(msg, link_ms);
    msg.append("ms | peak RSS ");
    clutch::append_i64(msg, comp_res.peak_rss_kb / 1024);
    msg.append(" MB\n");
    write_stderr(msg[..]);
}

fn resolve_goosew_c_units(sess: const SessionManifest&, cfg: const clutch::ClutchConfig&) -> i64 {
    if sess.c_units > 0 { return sess.c_units; }
    if cfg.c_units > 0 { return cfg.c_units; }
    return min(max(compute_worker_jobs(cfg.jobs) as i64, 4), 16);
}

fn finish_goosew_compile(
    goosew_path: const u8[:],
    tc:          const ResolvedToolchain&,
    cfg:         const clutch::ClutchConfig&,
    opts:        const GoosewBuildOpts&,
    split_dir:   const u8[:],
    deps_json:   const u8[:],
    work_dir:    const u8[:],
    eff_cache:   const u8[:],
    report_path: const u8[:],
    gw_ms:       i64,
) -> i32 {
    var emit_res = clutch::EmitResult { .. };
    let unit_bytes, ok_m = collect_manifest_shards(split_dir, emit_res);
    guard ok_m else { return 1; }

    var build_arena = clutch::PathOverflowArena { .. };
    var build_paths: clutch::PathRef[>..] = [];
    let src_v = clutch::path_ref_view(opts.src_file, opts.path_arena);
    collect_build_sidecar_paths(deps_json, src_v, build_paths, build_arena);

    var spec = clutch::BuildSidecarSpec { .. };
    var inc_arena = clutch::PathOverflowArena { .. };
    var inc_dirs: clutch::PathRef[>..] = [];
    guard parse_discovered_sidecars(build_paths[..], build_arena, spec, inc_dirs, inc_arena) else {
        return 1;
    }

    let shim_bytes, ok_s = add_sidecar_c_sources(spec, emit_res);
    guard ok_s else { return 1; }

    var gw_ver: u8[>..] = [];
    probe_goosew_version_line(goosew_path, gw_ver);
    compute_goosew_common_sha(gw_ver[..], spec, inc_dirs[..], inc_arena, emit_res.common_rt_sha256);

    var parsed_args = ParsedCCArgs { .. };
    build_goosew_cc_args(tc, cfg, opts, spec, inc_dirs[..], inc_arena, parsed_args);

    var comp_res = CompileRunResult { .. };
    var scratch: u8[>..] = [];
    if !compile_shards_parallel(emit_res, tc, cfg, parsed_args, "", eff_cache, work_dir, comp_res, scratch) {
        write_stderr(scratch[..]);
        return 1;
    }

    var link_ms: i64 = 0;
    scratch.clear();
    if !link_objects(
        tc, cfg, parsed_args, comp_res.obj_paths[..], comp_res.path_arena,
        comp_res.active_sanitizers[..], work_dir, link_ms, scratch,
    ) {
        write_stderr(scratch[..]);
        return 1;
    }

    write_last_build_report(report_path, src_v, unit_bytes + shim_bytes, comp_res, link_ms, gw_ms, "[]");
    maybe_prune_after_compile(eff_cache, cfg, comp_res.misses);
    print_goosew_summary(comp_res, gw_ms, link_ms);
    return 0;
}

fn exec_build_goosew_session(
    goosew_path:      const u8[:],
    tc:               const ResolvedToolchain&,
    cfg:              const clutch::ClutchConfig&,
    sess:             const SessionManifest&,
    goose_args:       const clutch::PathRef[:],
    goose_args_arena: const clutch::PathOverflowArena&,
    cache_root:       const u8[:],
    report_path:      const u8[:],
    forced_out_path:  const u8[:],
) -> i32 {
    var opts = GoosewBuildOpts { .. };
    guard parse_goosew_build_opts(goose_args, goose_args_arena, forced_out_path, sess, cfg, opts) else {
        return 1;
    }

    var work_dir:  u8[>..] = [];
    var split_dir: u8[>..] = [];
    var deps_json: u8[>..] = [];
    let out_p = clutch::path_ref_view(opts.out_path, opts.path_arena);
    guard prepare_goosew_work_dir(out_p, cfg.keep_shards, work_dir, split_dir, deps_json) else {
        return 1;
    }
    defer if !cfg.keep_shards { let _ = clutch_sys::remove_tree(work_dir[..]); };

    var gw_cache: u8[>..] = [];
    if !sess.no_cache && cache_root.len > 0 {
        gw_cache.append(cache_root);
        gw_cache.append("/goosew_cache");
        let _ = clutch_sys::mkdir_p(gw_cache[..]);
    }

    var gw_ms: i64 = 0;
    let c_units = resolve_goosew_c_units(sess, cfg);
    let gw_rc = run_goosew_frontend(goosew_path, opts, split_dir[..], gw_cache[..], deps_json[..], c_units, gw_ms);
    if gw_rc != 0 || opts.is_dry_run {
        return gw_rc;
    }

    let eff_cache: const u8[:] = if sess.no_cache { "" } else { cache_root };
    return finish_goosew_compile(
        goosew_path, tc, cfg, opts, split_dir[..], deps_json[..],
        work_dir[..], eff_cache, report_path, gw_ms,
    );
}
