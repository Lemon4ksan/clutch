// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Interception pipeline (`run_intercept`) and CLI build orchestrator (`cmd_build`).
namespace clutch_cli;

import std;
import os;
import core.bytes;
import core.config;
import core.path;
import split.scanner;
import split.canon;
import split.type_closure;
import split.partition;
import split.emit;
import sys.proc;
import sys.fs;
import driver.argv;
import driver.toolchain;
import driver.cache;
import driver.pool;
import driver.linker;
import .dll_cmd;

root struct SessionManifest {
    path_arena:   clutch::PathOverflowArena = clutch::PathOverflowArena { .. },
    req_cc:       clutch::PathRef           = clutch::PathRef { .. },
    profile_name: u8[..64]                  = [],
    c_opt:        u8[..16]                  = [],
    cli_opt:      u8[..16]                  = [],
    lto:          u8[..16]                  = [],
    jobs:         i64                       = 0,
    max_shard_mb: i64                       = 0,
    coalesce_kb:  i64                       = -1,
    cache_root:   clutch::PathRef           = clutch::PathRef { .. },
    report_path:  clutch::PathRef           = clutch::PathRef { .. },
    keep_shards:  bool                      = false,
    no_cache:     bool                      = false,
    injected_g:   bool                      = false,
    extra_rules:  clutch::ProfileRule[>..]  = [],
}

fn write_session_manifest(path: const u8[:], s: const SessionManifest&) -> bool {
    var out: u8[>..] = [];
    out.append("req_cc=");
    out.append(clutch::path_ref_view(s.req_cc, s.path_arena));
    out.append("\nprofile=");
    out.append(s.profile_name[..]);
    out.append("\nc_opt=");
    out.append(s.c_opt[..]);
    out.append("\ncli_opt=");
    out.append(s.cli_opt[..]);
    out.append("\nlto=");
    out.append(s.lto[..]);
    out.append("\njobs=");
    clutch::append_i64(out, s.jobs);
    out.append("\nmax_shard_mb=");
    clutch::append_i64(out, s.max_shard_mb);
    out.append("\ncoalesce_kb=");
    clutch::append_i64(out, s.coalesce_kb);
    out.append("\ncache_root=");
    out.append(clutch::path_ref_view(s.cache_root, s.path_arena));
    out.append("\nreport_path=");
    out.append(clutch::path_ref_view(s.report_path, s.path_arena));
    out.append("\nkeep_shards=");
    out.append(if s.keep_shards { "1\n" } else { "0\n" });
    out.append("no_cache=");
    out.append(if s.no_cache { "1\n" } else { "0\n" });
    out.append("injected_g=");
    out.append(if s.injected_g { "1\n" } else { "0\n" });
    for &r in s.extra_rules {
        out.append("rule=");
        out.append(r.ns_glob[..]);
        out.push('|');
        out.append(r.opt[..]);
        out.push('|');
        out.append(if r.has_debug { if r.debug { "1" } else { "0" } } else { "" });
        out.push('|');
        out.append(r.sanitizers[..]);
        out.push('\n');
    }
    return write_file(path, out[..]);
}

fn load_session_manifest(path: const u8[:], out: SessionManifest&) -> bool {
    var txt: u8[>..] = [];
    guard read_file(path, txt) else { return false; }
    var rem: const u8[:] = txt[..];
    while rem.len > 0 {
        let line, rest = clutch::take_next_line(rem);
        rem = rest;
        let eq = clutch::index_of_byte(line, '=');
        if eq <= 0 { continue; }
        let k = line[..eq];
        let v = line[eq + 1..];
        if k == "req_cc" {
            let _ = clutch::path_ref_set(out.req_cc, out.path_arena, v);
        } else if k == "profile" {
            clutch::set_bounded(out.profile_name, v);
        } else if k == "c_opt" {
            clutch::set_bounded(out.c_opt, v);
        } else if k == "cli_opt" {
            clutch::set_bounded(out.cli_opt, v);
        } else if k == "lto" {
            clutch::set_bounded(out.lto, v);
        } else if k == "jobs" {
            let n, ok = clutch::parse_i64(v);
            if ok { out.jobs = n; }
        } else if k == "max_shard_mb" {
            let n, ok = clutch::parse_i64(v);
            if ok { out.max_shard_mb = n; }
        } else if k == "coalesce_kb" {
            let n, ok = clutch::parse_i64(v);
            if ok { out.coalesce_kb = n; }
        } else if k == "cache_root" {
            let _ = clutch::path_ref_set(out.cache_root, out.path_arena, v);
        } else if k == "report_path" {
            let _ = clutch::path_ref_set(out.report_path, out.path_arena, v);
        } else if k == "keep_shards" {
            out.keep_shards = v == "1";
        } else if k == "no_cache" {
            out.no_cache = v == "1";
        } else if k == "injected_g" {
            out.injected_g = v == "1";
        } else if k == "rule" {
            let ns_g, r1 = clutch::take_next_delim(v, '|');
            let opt_s, r2 = clutch::take_next_delim(r1, '|');
            let dbg_s, san_s = clutch::take_next_delim(r2, '|');
            var pr = clutch::ProfileRule { .. };
            clutch::set_bounded(pr.profile, "__cli__");
            clutch::set_bounded(pr.ns_glob, ns_g);
            clutch::set_bounded(pr.opt, opt_s);
            if dbg_s == "1" || dbg_s == "0" {
                pr.has_debug = true;
                pr.debug = dbg_s == "1";
            }
            clutch::set_bounded(pr.sanitizers, san_s);
            out.extra_rules.push(pr);
        }
    }
    return true;
}

fn write_last_build_report(
    report_path:    const u8[:],
    c_input_path:   const u8[:],
    total_c_bytes:  i64,
    run_res:        const CompileRunResult&,
    link_ms:        i64,
    split_ms:       i64,
    spec_fams_json: const u8[:],
) {
    var out: u8[>..] = [];
    out.append("{\n  \"source_c\": \"");
    clutch::append_json_escaped(out, c_input_path);
    out.append("\",\n  \"total_c_bytes\": ");
    clutch::append_i64(out, total_c_bytes);
    out.append(",\n  \"hits\": ");
    clutch::append_i64(out, run_res.hits);
    out.append(",\n  \"misses\": ");
    clutch::append_i64(out, run_res.misses);
    out.append(",\n  \"split_ms\": ");
    clutch::append_i64(out, split_ms);
    out.append(",\n  \"compile_wall_ms\": ");
    clutch::append_i64(out, run_res.wall_ms);
    out.append(",\n  \"link_ms\": ");
    clutch::append_i64(out, link_ms);
    out.append(",\n  \"peak_rss_kb\": ");
    clutch::append_i64(out, run_res.peak_rss_kb);
    out.append(",\n  \"shards\": [\n");
    for i in run_res.metas.len {
        let m .= run_res.metas[i];
        out.append("    {\"ns\":\"");
        clutch::append_json_escaped(out, m.ns[..]);
        out.append("\",\"shard\":\"");
        clutch::append_json_escaped(out, m.shard[..]);
        out.append("\",\"c_bytes\":");
        clutch::append_i64(out, m.c_bytes);
        out.append(",\"fn_count\":");
        clutch::append_i64(out, m.fn_count);
        out.append(",\"compile_ms\":");
        clutch::append_i64(out, m.compile_ms);
        out.append(",\"peak_rss_kb\":");
        clutch::append_i64(out, m.peak_rss_kb);
        out.append(",\"obj_bytes\":");
        clutch::append_i64(out, m.obj_bytes);
        out.append(",\"text_bytes\":");
        clutch::append_i64(out, m.text_bytes);
        out.append(",\"rodata_bytes\":");
        clutch::append_i64(out, m.rodata_bytes);
        out.append(",\"data_bytes\":");
        clutch::append_i64(out, m.data_bytes);
        out.append(",\"cache_hit\":");
        out.append(if m.cache_hit { "true}" } else { "false}" });
        if i + 1 < run_res.metas.len { out.push(','); }
        out.push('\n');
    }
    out.append("  ],\n  \"spec_families\": ");
    if spec_fams_json.len > 0 {
        out.append(spec_fams_json);
    } else {
        out.append("[]");
    }
    out.append("\n}\n");
    let _ = write_file_atomic(report_path, out[..]);
}

fn infer_abi_from_shim_exe(self_exe_path: const u8[:], out: u8[..48]&) -> bool {
    out.clear();
    var p_dir: u8[>..] = [];
    dir_of_path(self_exe_path, p_dir);
    var grand: u8[>..] = [];
    dir_of_path(p_dir[..], grand);
    var g_base: u8[..128] = [];
    base_name_lower_no_exe(grand[..], g_base);
    if g_base[..] != "shims" {
        return false;
    }
    var abi_base: u8[..128] = [];
    base_name_lower_no_exe(p_dir[..], abi_base);
    if abi_base.len > 0 && !clutch::starts_with(abi_base[..], "custom-") {
        clutch::set_bounded(out, abi_base[..]);
        return true;
    }
    return false;
}

fn files_bytes_equal(a: const u8[:], b: const u8[:]) -> bool {
    let sa = clutch_sys::file_size(a);
    let sb = clutch_sys::file_size(b);
    if sa < 0 || sa != sb { return false; }
    var ba: u8[>..] = [];
    var bb: u8[>..] = [];
    guard read_file(a, ba) && read_file(b, bb) else { return false; }
    return ba[..] == bb[..];
}

fn exec_passthrough(
    tc:        const ResolvedToolchain&,
    cfg:       const clutch::ClutchConfig&,
    is_cxx:    bool,
    orig_args: const u8[:][:],
    is_ver:    bool,
    is_comp:   bool,
) -> i32 {
    var argv_nul: u8[>..] = [];
    let tool_p = if is_cxx {
        let cx = clutch::path_ref_view(tc.cxx_path, tc.path_arena);
        if cx.len > 0 { cx } else { clutch::path_ref_view(tc.cc_path, tc.path_arena) }
    } else {
        clutch::path_ref_view(tc.cc_path, tc.path_arena)
    };
    push_nul_arg(argv_nul, tool_p);
    if !is_ver {
        for i in tc.abi_flags.len {
            push_nul_arg(argv_nul, clutch::path_ref_view(tc.abi_flags[i], tc.path_arena));
        }
        var pt_rem: const u8[:] = cfg.passthrough_flags[..];
        while pt_rem.len > 0 {
            let f, rest = clutch::take_next_line(pt_rem);
            pt_rem = rest;
            if f.len > 0 { push_nul_arg(argv_nul, f); }
        }
    }

    // For `-c` / `/c` single-object passthrough (e.g. `goose` compiling shared package `.o` files),
    // compile into a PID-unique sibling temp object and skip replacing when byte-identical,
    // preventing parallel `goose build` processes from overwriting `.o` files while another linker reads them.
    var orig_obj_dst: u8[>..] = [];
    var tmp_obj_dst:  u8[>..] = [];

    var oi: i64 = 0;
    while oi < orig_args.len {
        let a = orig_args[oi];
        if is_comp && tc.style == STYLE_CC && (a == "-L" || a == "-l" || a == "-Xlinker") && oi + 1 < orig_args.len {
            oi += 2;
            continue;
        }
        if is_comp && ((tc.style == STYLE_CC && is_cc_link_only_flag(a)) ||
            (tc.style == STYLE_MSVC && is_msvc_link_only_flag(a))) {
            oi++;
            continue;
        }
        if is_comp && !is_ver && orig_obj_dst.len == 0 {
            if tc.style == STYLE_CC && a == "-o" && oi + 1 < orig_args.len {
                let dst = orig_args[oi + 1];
                if dst.len > 0 && dst != "-" {
                    orig_obj_dst.append(dst);
                    tmp_obj_dst.append(dst);
                    tmp_obj_dst.append(".clutch_tmp.");
                    clutch::append_i64(tmp_obj_dst, clutch_sys::pid());
                    tmp_obj_dst.append(".o");
                    push_nul_arg(argv_nul, "-o");
                    push_nul_arg(argv_nul, tmp_obj_dst[..]);
                    oi += 2;
                    continue;
                }
            } else if tc.style == STYLE_CC && clutch::starts_with(a, "-o") && a.len > 2 {
                let dst = a[2..];
                orig_obj_dst.append(dst);
                tmp_obj_dst.append(dst);
                tmp_obj_dst.append(".clutch_tmp.");
                clutch::append_i64(tmp_obj_dst, clutch_sys::pid());
                tmp_obj_dst.append(".o");
                push_nul_arg(argv_nul, "-o");
                push_nul_arg(argv_nul, tmp_obj_dst[..]);
                oi++;
                continue;
            } else if tc.style == STYLE_MSVC &&
                (ascii_starts_with_ci(a, "/fo:") || ascii_starts_with_ci(a, "-fo:") ||
                    (ascii_starts_with_ci(a, "/fo") && a.len > 3)) {
                    let off: i64 = if a.len > 3 && a[3] == ':' { 4 } else { 3 };
                    let dst = a[off..];
                    if dst.len > 0 && ascii_ends_with_ci(dst, ".obj") {
                        orig_obj_dst.append(dst);
                        tmp_obj_dst.append(dst);
                        tmp_obj_dst.append(".clutch_tmp.");
                        clutch::append_i64(tmp_obj_dst, clutch_sys::pid());
                        tmp_obj_dst.append(".obj");
                        var fo: u8[>..] = [];
                        fo.append("/Fo:");
                        fo.append(tmp_obj_dst[..]);
                        push_nul_arg(argv_nul, fo[..]);
                        oi++;
                        continue;
                    }
                }
        }
        push_nul_arg(argv_nul, a);
        oi++;
    }
    let rc = clutch_sys::exec_argv_passthrough(argv_nul[..]);
    if orig_obj_dst.len == 0 {
        return rc;
    }
    if rc != 0 {
        let _ = delete_file(tmp_obj_dst[..]);
        return rc;
    }
    if file_exists(orig_obj_dst[..]) && files_bytes_equal(orig_obj_dst[..], tmp_obj_dst[..]) {
        let _ = delete_file(tmp_obj_dst[..]);
        return 0;
    }
    if !clutch_sys::atomic_rename(tmp_obj_dst[..], orig_obj_dst[..]) {
        // If another parallel process holds `orig_obj_dst` open and wrote the same bytes, keep it.
        if file_exists(orig_obj_dst[..]) && files_bytes_equal(orig_obj_dst[..], tmp_obj_dst[..]) {
            let _ = delete_file(tmp_obj_dst[..]);
            return 0;
        }
        let ok_cp = clutch_sys::copy_file(tmp_obj_dst[..], orig_obj_dst[..]);
        let _ = delete_file(tmp_obj_dst[..]);
        if !ok_cp { return 1; }
    }
    return 0;
}

// Handles `--cc` interception mode (invoked by `goose build` or `GOOSE_CC=clutch`).
fn run_intercept(argv0: const u8[:], cc_args: const u8[:][:]) -> i32 {
    var goose_home: u8[>..] = [];
    default_goose_home(goose_home);
    var self_p: u8[>..] = [];
    let _ = clutch_sys::self_exe(self_p);

    var cfg = clutch::ClutchConfig { .. };
    let _ = clutch::load_config(".", cfg);
    clutch::apply_env_overrides(cfg);

    var sess = SessionManifest { .. };
    var sess_path: u8[>..] = [];
    var has_sess = false;
    if env("CLUTCH_SESSION", sess_path) && sess_path.len > 0 {
        has_sess = load_session_manifest(sess_path[..], sess);
    }

    var base0: u8[..128] = [];
    base_name_lower_no_exe(argv0, base0);
    let is_cxx_shim = base0[..] == "clang++" || base0[..] == "g++" || base0[..] == "c++";
    let default_style = if base0[..] == "cl" || base0[..] == "clang-cl" { STYLE_MSVC } else { STYLE_CC };

    var req_cc: u8[>..] = [];
    if has_sess && clutch::path_ref_len(sess.req_cc) > 0 {
        req_cc.append(clutch::path_ref_view(sess.req_cc, sess.path_arena));
    } else {
        var env_cc: u8[>..] = [];
        if env("CLUTCH_REAL_CC", env_cc) && env_cc.len > 0 {
            req_cc.append(env_cc[..]);
        } else {
            var inferred: u8[..48] = [];
            if infer_abi_from_shim_exe(self_p[..], inferred) {
                req_cc.append(inferred[..]);
            } else {
                req_cc.append(clutch::cfg_cc(cfg));
            }
        }
    }

    var tc = ResolvedToolchain { .. };
    var tc_err: u8[>..] = [];
    if !resolve_toolchain(req_cc[..], goose_home[..], self_p[..], tc, tc_err) {
        write_stderr("clutch: ");
        write_stderr(tc_err[..]);
        write_stderr("\n");
        return 1;
    }
    let _ = ensure_msvc_env_if_needed(tc, goose_home[..]);

    var parsed_args = ParsedCCArgs { .. };
    parse_cc_argv(cc_args, if tc.style == STYLE_MSVC { STYLE_MSVC } else { default_style }, parsed_args);

    if is_cxx_shim || is_passthrough_invocation(parsed_args) {
        return exec_passthrough(tc, cfg, is_cxx_shim, cc_args, parsed_args.is_version_probe, parsed_args.compile_only);
    }

    // Apply session overrides on top of clutch.toml + env.
    var active_profile: u8[..64] = [];
    clutch::set_bounded(active_profile, cfg.default_profile[..]);
    if has_sess {
        if sess.profile_name.len > 0 { clutch::set_bounded(active_profile, sess.profile_name[..]); }
        if sess.c_opt.len > 0 { clutch::set_bounded(cfg.opt_override, sess.c_opt[..]); }
        if sess.lto.len > 0 { clutch::set_bounded(cfg.lto, sess.lto[..]); }
        if sess.jobs > 0 { cfg.jobs = sess.jobs; }
        if sess.max_shard_mb > 0 { cfg.max_shard_mb = sess.max_shard_mb; }
        if sess.keep_shards { cfg.keep_shards = true; }
        if sess.injected_g {
            // `-g` was injected solely so goose emitted `#line` directives for profiled debug shards.
            // Keep non-debugged shards at release/CLI opt without `-DGS_DEBUG=1 -g`.
            parsed_args.debug_flag = false;
            parsed_args.opt_level.clear();
            if sess.cli_opt.len > 0 {
                clutch::set_bounded(parsed_args.opt_level, sess.cli_opt[..]);
            }
        }
        if sess.extra_rules.len > 0 {
            if active_profile.len == 0 {
                clutch::set_bounded(active_profile, "__cli__");
            }
            for i in sess.extra_rules.len {
                var r = sess.extra_rules[i];
                clutch::set_bounded(r.profile, active_profile[..]);
                cfg.rules.push(r);
            }
        }
    }

    var cache_root: u8[>..] = [];
    if has_sess && sess.coalesce_kb >= 0 {
        cfg.coalesce_kb = sess.coalesce_kb;
    }
    if !(has_sess && sess.no_cache) {
        if has_sess && clutch::path_ref_len(sess.cache_root) > 0 {
            cache_root.append(clutch::path_ref_view(sess.cache_root, sess.path_arena));
        } else {
            default_cache_root(goose_home[..], clutch::cfg_cache_dir(cfg), cache_root);
        }
    }

    let c_in_path = clutch::path_ref_view(parsed_args.c_inputs[0], parsed_args.path_arena);
    var build_dir: u8[>..] = [];
    dir_of_path(c_in_path, build_dir);
    if build_dir.len == 0 { build_dir.append("."); }

    var shard_work_dir: u8[>..] = [];
    shard_work_dir.append(build_dir[..]);
    shard_work_dir.append("/clutch_shards");
    if !clutch_sys::mkdir_p(shard_work_dir[..]) {
        write_stderr("clutch: cannot create shard work directory\n");
        return 1;
    }

    let t_split0 = clock_ns();
    var src: u8[>..] = [];
    if !read_file(c_in_path, src) {
        write_stderr("clutch: cannot read Goose C file: ");
        write_stderr(c_in_path);
        write_stderr("\n");
        return 1;
    }

    var parsed_c = clutch::ParsedC { .. };
    if !clutch::parse_goose_c(src[..], parsed_c) {
        // Fallback safely to passthrough if C layout wasn't recognized.
        return exec_passthrough(tc, cfg, false, cc_args, false, parsed_args.compile_only);
    }

    var canon = clutch::CanonTable { .. };
    clutch::build_canon_table(src[..], parsed_c, canon);

    var tg = clutch::TypeGraph { .. };
    clutch::build_type_graph(src[..], parsed_c, tg);

    var layout_path: u8[>..] = [];
    layout_path.append(build_dir[..]);
    layout_path.append("/.clutch-layout.json");
    var prev_layout: u8[>..] = [];
    if file_exists(layout_path[..]) {
        let _ = read_file(layout_path[..], prev_layout);
    }

    var plan = clutch::PartitionPlan { .. };
    clutch::build_partition_plan(src[..], parsed_c, cfg, active_profile[..], prev_layout[..], plan);

    var new_layout: u8[>..] = [];
    clutch::serialize_layout_json(plan, new_layout);
    let _ = write_file_atomic(layout_path[..], new_layout[..]);

    var common_rt_out: u8[>..] = [];
    common_rt_out.append(build_dir[..]);
    common_rt_out.append("/clutch_common_rt.h");

    var emit_res = clutch::EmitResult { .. };
    let emit_opts = clutch::EmitOptions {
        out_dir:               shard_work_dir[..],
        header_include_rel:    "clutch_common_rt.h",
        common_rt_out_path:    common_rt_out[..],
        max_consts_shard_mb:   cfg.max_shard_mb,
        emit_files:            true,
        inject_shared_exports: false,
        ..
    };
    if !clutch::emit_split_project(src[..], parsed_c, canon, tg, plan, emit_opts, emit_res) {
        write_stderr("clutch: failed to emit split C shards\n");
        return 1;
    }
    let total_c_bytes = src.len;
    // Free monolithic C buffer pages back to OS before spawning compiler workers!
    src.clear();
    let _ = trim_memory();
    let split_ms = (clock_ns() - t_split0) / 1000000;

    var comp_res = CompileRunResult { .. };
    var comp_err: u8[>..] = [];
    if !compile_shards_parallel(
        emit_res, tc, cfg, parsed_args, active_profile[..],
        cache_root[..], shard_work_dir[..], comp_res, comp_err,
    ) {
        write_stderr(comp_err[..]);
        if !cfg.keep_shards {
            let _ = clutch_sys::remove_tree(shard_work_dir[..]);
            let _ = delete_file(common_rt_out[..]);
        }
        return 1;
    }

    var link_ms:  i64     = 0;
    var link_err: u8[>..] = [];
    if !link_objects(
        tc, cfg, parsed_args, comp_res.obj_paths[..], comp_res.path_arena,
        comp_res.active_sanitizers[..], shard_work_dir[..], link_ms, link_err,
    ) {
        write_stderr(link_err[..]);
        if !cfg.keep_shards {
            let _ = clutch_sys::remove_tree(shard_work_dir[..]);
            let _ = delete_file(common_rt_out[..]);
        }
        return 1;
    }

    var report_p: u8[>..] = [];
    if has_sess && clutch::path_ref_len(sess.report_path) > 0 {
        report_p.append(clutch::path_ref_view(sess.report_path, sess.path_arena));
    } else {
        report_p.append(".clutch-last-build.json");
    }
    write_last_build_report(
        report_p[..], c_in_path, total_c_bytes, comp_res,
        link_ms, split_ms, emit_res.spec_families_json[..],
    );

    if !cfg.keep_shards {
        let _ = clutch_sys::remove_tree(shard_work_dir[..]);
        let _ = delete_file(common_rt_out[..]);
    }

    // Concise one-line summary on stderr.
    var sum: u8[>..] = [];
    sum.append("clutch: ");
    clutch::append_i64(sum, comp_res.hits);
    sum.push('/');
    clutch::append_i64(sum, comp_res.hits + comp_res.misses);
    sum.append(" cache hits | split ");
    clutch::append_i64(sum, split_ms);
    sum.append("ms | cc ");
    clutch::append_i64(sum, comp_res.wall_ms);
    sum.append("ms | link ");
    clutch::append_i64(sum, link_ms);
    sum.append("ms | peak RSS ");
    clutch::append_i64(sum, comp_res.peak_rss_kb / 1024);
    sum.append(" MB\n");
    write_stderr(sum[..]);
    return 0;
}

fn profile_needs_debug_or_standalone(
    cfg:          const clutch::ClutchConfig&,
    profile_name: const u8[:],
    extra_rules:  const clutch::ProfileRule[:],
    needs_debug:  bool&,
    needs_san:    bool&,
) {
    needs_debug = false;
    needs_san = false;
    for &r in extra_rules {
        if r.has_debug && r.debug { needs_debug = true; }
        if r.sanitizers.len > 0 { needs_san = true; }
    }
    guard profile_name.len > 0 else { return; }
    for &r in cfg.rules {
        if r.profile[..] != profile_name { continue; }
        if r.has_debug && r.debug { needs_debug = true; }
        if r.sanitizers.len > 0 { needs_san = true; }
    }
}

fn cmd_build(args: const u8[:][:]) -> i32 {
    var goose_home: u8[>..] = [];
    default_goose_home(goose_home);
    var self_p: u8[>..] = [];
    let _ = clutch_sys::self_exe(self_p);

    var sess = SessionManifest { .. };
    var goose_args_arena = clutch::PathOverflowArena { .. };
    var goose_args:  clutch::PathRef[>..] = [];
    var source_file: u8[>..]              = [];
    var no_dll = false;
    var dll_debug = false;
    var has_standalone = false;
    var has_g_or_debug = false;
    var after_dd = false;

    var i: i64 = 0;
    while i < args.len {
        let a = args[i];
        if after_dd {
            push_arg_ref(goose_args, goose_args_arena, a);
            i++;
            continue;
        }
        if a == "--" {
            after_dd = true;
            i++;
            continue;
        }
        if a == "--profile" && i + 1 < args.len {
            clutch::set_bounded(sess.profile_name, args[i + 1]);
            i += 2;
            continue;
        }
        if a == "--c-opt" && i + 1 < args.len {
            clutch::set_bounded(sess.c_opt, args[i + 1]);
            i += 2;
            continue;
        }
        if a == "--lto" && i + 1 < args.len {
            clutch::set_bounded(sess.lto, args[i + 1]);
            i += 2;
            continue;
        }
        if clutch::starts_with(a, "--lto=") {
            clutch::set_bounded(sess.lto, a[6..]);
            i++;
            continue;
        }
        if (a == "-j" || a == "--jobs") && i + 1 < args.len {
            let n, ok = clutch::parse_i64(args[i + 1]);
            if ok && n > 0 { sess.jobs = n; }
            i += 2;
            continue;
        }
        if a == "--max-shard-mb" && i + 1 < args.len {
            let n, ok = clutch::parse_i64(args[i + 1]);
            if ok && n > 0 { sess.max_shard_mb = n; }
            i += 2;
            continue;
        }
        if a == "--coalesce-kb" && i + 1 < args.len {
            let n, ok = clutch::parse_i64(args[i + 1]);
            if ok && n >= 0 { sess.coalesce_kb = n; }
            i += 2;
            continue;
        }
        if a == "--no-cache" {
            sess.no_cache = true;
            i++;
            continue;
        }
        if a == "--keep-shards" {
            sess.keep_shards = true;
            i++;
            continue;
        }
        if a == "--no-dll" {
            no_dll = true;
            i++;
            continue;
        }
        if a == "--dll-debug" {
            dll_debug = true;
            i++;
            continue;
        }
        if a == "--cc" && i + 1 < args.len {
            let _ = clutch::path_ref_set(sess.req_cc, sess.path_arena, args[i + 1]);
            i += 2;
            continue;
        }
        if a == "--opt" && i + 1 < args.len {
            let kv = args[i + 1];
            let eq = clutch::index_of_byte(kv, '=');
            if eq > 0 {
                var r = clutch::ProfileRule { .. };
                clutch::set_bounded(r.ns_glob, kv[..eq]);
                clutch::set_bounded(r.opt, kv[eq + 1..]);
                sess.extra_rules.push(r);
            }
            i += 2;
            continue;
        }
        if a == "--debug-ns" && i + 1 < args.len {
            var r = clutch::ProfileRule { has_debug: true, debug: true, .. };
            clutch::set_bounded(r.ns_glob, args[i + 1]);
            clutch::set_bounded(r.opt, "O0");
            sess.extra_rules.push(r);
            i += 2;
            continue;
        }
        if a == "--san" && i + 1 < args.len {
            let kv = args[i + 1];
            let eq = clutch::index_of_byte(kv, '=');
            if eq > 0 {
                var r = clutch::ProfileRule { .. };
                clutch::set_bounded(r.ns_glob, kv[..eq]);
                clutch::set_bounded(r.sanitizers, kv[eq + 1..]);
                sess.extra_rules.push(r);
            }
            i += 2;
            continue;
        }
        if a == "--report" && i + 1 < args.len {
            let _ = clutch::path_ref_set(sess.report_path, sess.path_arena, args[i + 1]);
            i += 2;
            continue;
        }
        if a == "--standalone" || a == "--shared" {
            has_standalone = true;
        }
        if a == "-g" || a == "--debug" || a == "--debug-info" {
            has_g_or_debug = true;
        }
        if a == "-O0" || a == "-O1" || a == "-O2" || a == "-O3" || a == "-Os" || a == "-Oz" || a == "-Og" {
            clutch::set_bounded(sess.cli_opt, a[1..]);
        } else if a == "/Od" {
            clutch::set_bounded(sess.cli_opt, "O0");
        } else if a == "/O1" || a == "/O2" {
            clutch::set_bounded(sess.cli_opt, a[1..]);
        }
        if !clutch::starts_with(a, "-") && clutch::ends_with(a, ".goose") && source_file.len == 0 {
            source_file.append(a);
        }
        push_arg_ref(goose_args, goose_args_arena, a);
        i++;
    }

    if goose_args.len == 0 {
        write_stderr("usage: clutch build [clutch-opts] <file.goose> [goose-build-opts...]\n");
        return 2;
    }

    var start_dir: u8[>..] = [];
    if source_file.len > 0 {
        dir_of_path(source_file[..], start_dir);
    }
    if start_dir.len == 0 { start_dir.append("."); }

    var cfg = clutch::ClutchConfig { .. };
    let _ = clutch::load_config(start_dir[..], cfg);
    clutch::apply_env_overrides(cfg);

    if sess.profile_name.len == 0 {
        clutch::set_bounded(sess.profile_name, cfg.default_profile[..]);
    }
    if sess.lto.len == 0 {
        clutch::set_bounded(sess.lto, cfg.lto[..]);
    }

    var req_cc: u8[>..] = [];
    if clutch::path_ref_len(sess.req_cc) > 0 {
        req_cc.append(clutch::path_ref_view(sess.req_cc, sess.path_arena));
    } else {
        req_cc.append(clutch::cfg_cc(cfg));
    }

    var tc = ResolvedToolchain { .. };
    var tc_err: u8[>..] = [];
    if !resolve_toolchain(req_cc[..], goose_home[..], self_p[..], tc, tc_err) {
        write_stderr("clutch build: ");
        write_stderr(tc_err[..]);
        write_stderr("\n");
        return 1;
    }
    if !ensure_abi_shims(tc, goose_home[..], self_p[..]) {
        write_stderr("clutch build: failed to prepare per-ABI compiler shims\n");
        return 1;
    }
    let _ = ensure_msvc_env_if_needed(tc, goose_home[..]);

    // Level 2 DLL pre-step if configured in clutch.toml.
    if !no_dll && cfg.dlls.len > 0 {
        let d_rc = ensure_dll_targets(cfg, tc, goose_home[..], self_p[..], "", false, dll_debug);
        if d_rc != 0 { return d_rc; }
    }

    var needs_debug = false;
    var needs_san = false;
    profile_needs_debug_or_standalone(cfg, sess.profile_name[..], sess.extra_rules[..], needs_debug, needs_san);
    if needs_debug && !has_g_or_debug {
        sess.injected_g = true;
    }

    var cache_root: u8[>..] = [];
    default_cache_root(goose_home[..], clutch::cfg_cache_dir(cfg), cache_root);
    let _ = clutch::path_ref_set(sess.cache_root, sess.path_arena, cache_root[..]);
    let _ = clutch::path_ref_set(sess.req_cc, sess.path_arena, req_cc[..]);

    if clutch::path_ref_len(sess.report_path) == 0 {
        var abs_rep: u8[>..] = [];
        if !clutch_sys::abs_path(".clutch-last-build.json", abs_rep) {
            abs_rep.append(".clutch-last-build.json");
        }
        let _ = clutch::path_ref_set(sess.report_path, sess.path_arena, abs_rep[..]);
    }

    var sess_dir: u8[>..] = [];
    sess_dir.append(goose_home[..]);
    sess_dir.append("/clutch/sessions");
    let _ = clutch_sys::mkdir_p(sess_dir[..]);

    var sess_file: u8[>..] = [];
    sess_file.append(sess_dir[..]);
    sess_file.append("/sess-");
    clutch::append_i64(sess_file, clutch_sys::pid());
    sess_file.push('-');
    clutch::append_u64(sess_file, clock_ns() as u64);
    sess_file.append(".cfg");
    if !write_session_manifest(sess_file[..], sess) {
        write_stderr("clutch build: failed to write session manifest\n");
        return 1;
    }

    let _ = clutch_sys::setenv("CLUTCH_INTERCEPT", "1");
    let _ = clutch_sys::setenv("CLUTCH_SESSION", sess_file[..]);

    var g_argv: u8[>..] = [];
    push_nul_arg(g_argv, "goose");
    push_nul_arg(g_argv, "build");
    push_nul_arg(g_argv, "--cc");
    push_nul_arg(g_argv, clutch::path_ref_view(tc.shim_cc_path, tc.path_arena));
    if (needs_san || sess.lto[..] == "thin") && !has_standalone {
        push_nul_arg(g_argv, "--standalone");
    }
    if needs_debug && !has_g_or_debug {
        push_nul_arg(g_argv, "-g");
    }
    for gi in goose_args.len {
        push_nul_arg(g_argv, clutch::path_ref_view(goose_args[gi], goose_args_arena));
    }

    let rc = clutch_sys::exec_argv_passthrough(g_argv[..]);
    let _ = delete_file(sess_file[..]);
    return rc;
}
