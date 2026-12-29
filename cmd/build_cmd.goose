// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Interception pipeline (`run_intercept`), `clutch build`, and `clutch run`.
namespace clutch_cli;

import std;
import os;
import core.bytes;
import core.hash;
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
    req_frontend: clutch::PathRef           = clutch::PathRef { .. },
    config_dir:   clutch::PathRef           = clutch::PathRef { .. },
    profile_name: u8[..64]                  = [],
    c_opt:        u8[..16]                  = [],
    cli_opt:      u8[..16]                  = [],
    lto:          u8[..16]                  = [],
    jobs:         i64                       = 0,
    c_units:      i64                       = 0,
    max_shard_mb: i64                       = 0,
    coalesce_kb:  i64                       = -1,
    cache_root:   clutch::PathRef           = clutch::PathRef { .. },
    report_path:  clutch::PathRef           = clutch::PathRef { .. },
    keep_shards:  bool                      = false,
    no_cache:     bool                      = false,
    injected_g:   bool                      = false,
    extra_rules:  clutch::ProfileRule[>..]  = [],
}

fn append_kv_str(out: u8[>..]&, key: const u8[:], val: const u8[:]) {
    out.append(key);
    out.push('=');
    out.append(val);
    out.push('\n');
}

fn append_kv_i64(out: u8[>..]&, key: const u8[:], val: i64) {
    out.append(key);
    out.push('=');
    clutch::append_i64(out, val);
    out.push('\n');
}

fn append_json_i64(out: u8[>..]&, sep_key: const u8[:], val: i64) {
    out.append(sep_key);
    clutch::append_i64(out, val);
}

fn write_session_manifest(path: const u8[:], s: const SessionManifest&) -> bool {
    var out: u8[>..] = [];
    append_kv_str(out, "req_cc", clutch::path_ref_view(s.req_cc, s.path_arena));
    append_kv_str(out, "req_frontend", clutch::path_ref_view(s.req_frontend, s.path_arena));
    append_kv_str(out, "config_dir", clutch::path_ref_view(s.config_dir, s.path_arena));
    append_kv_str(out, "profile", s.profile_name[..]);
    append_kv_str(out, "c_opt", s.c_opt[..]);
    append_kv_str(out, "cli_opt", s.cli_opt[..]);
    append_kv_str(out, "lto", s.lto[..]);
    append_kv_i64(out, "jobs", s.jobs);
    append_kv_i64(out, "c_units", s.c_units);
    append_kv_i64(out, "max_shard_mb", s.max_shard_mb);
    append_kv_i64(out, "coalesce_kb", s.coalesce_kb);
    append_kv_str(out, "cache_root", clutch::path_ref_view(s.cache_root, s.path_arena));
    append_kv_str(out, "report_path", clutch::path_ref_view(s.report_path, s.path_arena));
    append_kv_str(out, "keep_shards", if s.keep_shards { "1" } else { "0" });
    append_kv_str(out, "no_cache", if s.no_cache { "1" } else { "0" });
    append_kv_str(out, "injected_g", if s.injected_g { "1" } else { "0" });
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

fn apply_session_rule_kv(v: const u8[:], out: SessionManifest&) {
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

fn apply_session_scalar_kv(k: const u8[:], v: const u8[:], out: SessionManifest&) -> bool {
    if k == "req_cc" { let _ = clutch::path_ref_set(out.req_cc, out.path_arena, v); return true; }
    if k == "req_frontend" { let _ = clutch::path_ref_set(out.req_frontend, out.path_arena, v); return true; }
    if k == "config_dir" { let _ = clutch::path_ref_set(out.config_dir, out.path_arena, v); return true; }
    if k == "cache_root" { let _ = clutch::path_ref_set(out.cache_root, out.path_arena, v); return true; }
    if k == "report_path" { let _ = clutch::path_ref_set(out.report_path, out.path_arena, v); return true; }
    if k == "profile" { clutch::set_bounded(out.profile_name, v); return true; }
    if k == "c_opt" { clutch::set_bounded(out.c_opt, v); return true; }
    if k == "cli_opt" { clutch::set_bounded(out.cli_opt, v); return true; }
    if k == "lto" { clutch::set_bounded(out.lto, v); return true; }
    return false;
}

fn apply_session_kv(k: const u8[:], v: const u8[:], out: SessionManifest&) {
    if apply_session_scalar_kv(k, v, out) { return; }
    if k == "jobs" {
        let n, ok = clutch::parse_i64(v);
        if ok { out.jobs = n; }
    } else if k == "c_units" {
        let n, ok = clutch::parse_i64(v);
        if ok { out.c_units = n; }
    } else if k == "max_shard_mb" {
        let n, ok = clutch::parse_i64(v);
        if ok { out.max_shard_mb = n; }
    } else if k == "coalesce_kb" {
        let n, ok = clutch::parse_i64(v);
        if ok { out.coalesce_kb = n; }
    } else if k == "keep_shards" {
        out.keep_shards = v == "1";
    } else if k == "no_cache" {
        out.no_cache = v == "1";
    } else if k == "injected_g" {
        out.injected_g = v == "1";
    } else if k == "rule" {
        apply_session_rule_kv(v, out);
    }
}

fn load_session_manifest(path: const u8[:], out: SessionManifest&) -> bool {
    var txt: u8[>..] = [];
    guard read_file(path, txt) else { return false; }
    var rem: const u8[:] = txt[..];
    while rem.len > 0 {
        let line, rest = clutch::take_next_line(rem);
        rem = rest;
        let eq = clutch::index_of_byte(line, '=');
        if eq <= 0 || eq >= line.len { continue; }
        apply_session_kv(line[..eq], line[eq + 1..], out);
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
    out.push('"');
    append_json_i64(out, ",\n  \"total_c_bytes\": ", total_c_bytes);
    append_json_i64(out, ",\n  \"hits\": ", run_res.hits);
    append_json_i64(out, ",\n  \"misses\": ", run_res.misses);
    append_json_i64(out, ",\n  \"split_ms\": ", split_ms);
    append_json_i64(out, ",\n  \"compile_wall_ms\": ", run_res.wall_ms);
    append_json_i64(out, ",\n  \"link_ms\": ", link_ms);
    append_json_i64(out, ",\n  \"peak_rss_kb\": ", run_res.peak_rss_kb);
    out.append(",\n  \"shards\": [\n");
    for i in run_res.metas.len {
        let m .= run_res.metas[i];
        out.append("    {\"ns\":\"");
        clutch::append_json_escaped(out, m.ns[..]);
        out.append("\",\"shard\":\"");
        clutch::append_json_escaped(out, m.shard[..]);
        out.push('"');
        append_json_i64(out, ",\"c_bytes\":", m.c_bytes);
        append_json_i64(out, ",\"fn_count\":", m.fn_count);
        append_json_i64(out, ",\"compile_ms\":", m.compile_ms);
        append_json_i64(out, ",\"peak_rss_kb\":", m.peak_rss_kb);
        append_json_i64(out, ",\"obj_bytes\":", m.obj_bytes);
        append_json_i64(out, ",\"text_bytes\":", m.text_bytes);
        append_json_i64(out, ",\"rodata_bytes\":", m.rodata_bytes);
        append_json_i64(out, ",\"data_bytes\":", m.data_bytes);
        out.append(if m.cache_hit { ",\"cache_hit\":true}" } else { ",\"cache_hit\":false}" });
        if i + 1 < run_res.metas.len { out.push(','); }
        out.push('\n');
    }
    out.append("  ],\n  \"spec_families\": ");
    out.append(if spec_fams_json.len > 0 { spec_fams_json } else { "[]" });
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

fn make_tmp_obj_path(dst: const u8[:], ext: const u8[:], out: u8[>..]&) {
    out.clear();
    out.append(dst);
    out.append(".clutch_tmp.");
    clutch::append_i64(out, clutch_sys::pid());
    out.append(ext);
}

fn finish_passthrough_obj(rc: i32, orig_obj_dst: const u8[:], tmp_obj_dst: const u8[:]) -> i32 {
    if orig_obj_dst.len == 0 { return rc; }
    if rc != 0 {
        let _ = delete_file(tmp_obj_dst);
        return rc;
    }
    if file_exists(orig_obj_dst) && files_bytes_equal(orig_obj_dst, tmp_obj_dst) {
        let _ = delete_file(tmp_obj_dst);
        return 0;
    }
    if !clutch_sys::atomic_rename(tmp_obj_dst, orig_obj_dst) {
        // If another parallel process holds `orig_obj_dst` open and wrote the same bytes, keep it.
        if file_exists(orig_obj_dst) && files_bytes_equal(orig_obj_dst, tmp_obj_dst) {
            let _ = delete_file(tmp_obj_dst);
            return 0;
        }
        let ok_cp = clutch_sys::copy_file(tmp_obj_dst, orig_obj_dst);
        let _ = delete_file(tmp_obj_dst);
        if !ok_cp { return 1; }
    }
    return 0;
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
    let cx = if is_cxx { clutch::path_ref_view(tc.cxx_path, tc.path_arena) } else { "" };
    let tool_p = if cx.len > 0 { cx } else { clutch::path_ref_view(tc.cc_path, tc.path_arena) };
    push_nul_arg(argv_nul, tool_p);
    if !is_ver {
        for &af in tc.abi_flags {
            push_nul_arg(argv_nul, clutch::path_ref_view(af, tc.path_arena));
        }
        var pt_rem: const u8[:] = cfg.passthrough_flags[..];
        while pt_rem.len > 0 {
            let f, rest = clutch::take_next_line(pt_rem);
            pt_rem = rest;
            if f.len > 0 { push_nul_arg(argv_nul, f); }
        }
    }

    // For `-c` / `/c` single-object passthrough, compile to a PID-unique sibling temp object
    // and skip replacing when byte-identical so parallel linkers never read a truncated `.o`.
    var orig_obj_dst: u8[>..] = [];
    var tmp_obj_dst:  u8[>..] = [];

    let orig_argc = orig_args.len;
    var oi: i64 = 0;
    while oi < orig_argc {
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
                    make_tmp_obj_path(dst, ".o", tmp_obj_dst);
                    push_nul_arg(argv_nul, "-o");
                    push_nul_arg(argv_nul, tmp_obj_dst[..]);
                    oi += 2;
                    continue;
                }
            } else if tc.style == STYLE_CC && clutch::starts_with(a, "-o") && a.len > 2 {
                let dst = a[2..];
                orig_obj_dst.append(dst);
                make_tmp_obj_path(dst, ".o", tmp_obj_dst);
                push_nul_arg(argv_nul, "-o");
                push_nul_arg(argv_nul, tmp_obj_dst[..]);
                oi++;
                continue;
            } else if tc.style == STYLE_MSVC &&
                (ascii_starts_with_ci(a, "/fo:") || ascii_starts_with_ci(a, "-fo:") ||
                    (ascii_starts_with_ci(a, "/fo") && a.len > 3)) {
                    let off: i64 = if a.len > 3 && a[3] == ':' { 4 } else { 3 };
                    if off <= a.len {
                        let dst = a[off..];
                        if dst.len > 0 && ascii_ends_with_ci(dst, ".obj") {
                            orig_obj_dst.append(dst);
                            make_tmp_obj_path(dst, ".obj", tmp_obj_dst);
                            push_prefixed_nul_arg(argv_nul, "/Fo:", tmp_obj_dst[..]);
                            oi++;
                            continue;
                        }
                    }
                }
        }
        push_nul_arg(argv_nul, a);
        oi++;
    }
    let rc = clutch_sys::exec_argv_passthrough(argv_nul[..]);
    return finish_passthrough_obj(rc, orig_obj_dst[..], tmp_obj_dst[..]);
}

fn cleanup_shards_if_needed(keep_shards: bool, shard_work_dir: const u8[:], common_rt_out: const u8[:]) {
    if !keep_shards {
        let _ = clutch_sys::remove_tree(shard_work_dir);
        let _ = delete_file(common_rt_out);
    }
}

fn load_intercept_cfg_and_session(cfg: clutch::ClutchConfig&, sess: SessionManifest&) -> bool {
    var buf: u8[>..] = [];
    let has_sess = env("CLUTCH_SESSION", buf) && buf.len > 0 && load_session_manifest(buf[..], sess);
    let cfg_dir: const u8[:] = if has_sess && clutch::path_ref_len(sess.config_dir) > 0 {
        clutch::path_ref_view(sess.config_dir, sess.path_arena)
    } else {
        "."
    };
    let _ = clutch::load_config(cfg_dir, cfg);
    clutch::apply_env_overrides(cfg);
    return has_sess;
}

fn select_intercept_req_cc(
    has_sess: bool,
    sess:     const SessionManifest&,
    cfg:      const clutch::ClutchConfig&,
    self_p:   const u8[:],
    out:      u8[>..]&,
) {
    out.clear();
    if has_sess && clutch::path_ref_len(sess.req_cc) > 0 {
        out.append(clutch::path_ref_view(sess.req_cc, sess.path_arena));
        return;
    }
    if env("CLUTCH_REAL_CC", out) && out.len > 0 { return; }
    out.clear();
    var inferred: u8[..48] = [];
    if infer_abi_from_shim_exe(self_p, inferred) {
        out.append(inferred[..]);
    } else {
        out.append(clutch::cfg_cc(cfg));
    }
}

// Returns -1 to continue with shard split+compile, or >=0 exit code for early exit/passthrough.
fn setup_intercept_session(
    argv0:          const u8[:],
    cc_args:        const u8[:][:],
    cfg:            clutch::ClutchConfig&,
    tc:             ResolvedToolchain&,
    parsed_args:    ParsedCCArgs&,
    path_arena:     clutch::PathOverflowArena&,
    cache_ref:      clutch::PathRef&,
    report_ref:     clutch::PathRef&,
    active_profile: u8[..64]&,
) -> i32 {
    var goose_home: u8[>..] = [];
    default_goose_home(goose_home);
    var self_p: u8[>..] = [];
    let _ = clutch_sys::self_exe(self_p);

    var sess = SessionManifest { .. };
    let has_sess = load_intercept_cfg_and_session(cfg, sess);

    var base0: u8[..128] = [];
    base_name_lower_no_exe(argv0, base0);
    let is_cxx_shim = base0[..] == "clang++" || base0[..] == "g++" || base0[..] == "c++";
    let default_style = if base0[..] == "cl" || base0[..] == "clang-cl" { STYLE_MSVC } else { STYLE_CC };

    var buf: u8[>..] = [];
    select_intercept_req_cc(has_sess, sess, cfg, self_p[..], buf);

    var tc_err: u8[>..] = [];
    if !resolve_toolchain(buf[..], goose_home[..], self_p[..], tc, tc_err) {
        write_stderr("clutch: ");
        write_stderr(tc_err[..]);
        write_stderr("\n");
        return 1;
    }
    let _ = ensure_msvc_env_if_needed(tc, goose_home[..]);

    parse_cc_argv(cc_args, if tc.style == STYLE_MSVC { STYLE_MSVC } else { default_style }, parsed_args);
    if is_cxx_shim || is_passthrough_invocation(parsed_args) || parsed_args.c_inputs.len == 0 {
        return exec_passthrough(tc, cfg, is_cxx_shim, cc_args, parsed_args.is_version_probe, parsed_args.compile_only);
    }

    clutch::set_bounded(active_profile, cfg.default_profile[..]);
    if has_sess {
        apply_session_overrides(cfg, sess, parsed_args, active_profile);
        if sess.coalesce_kb >= 0 { cfg.coalesce_kb = sess.coalesce_kb; }
    }
    if !(has_sess && sess.no_cache) {
        if has_sess && clutch::path_ref_len(sess.cache_root) > 0 {
            let _ = clutch::path_ref_copy(cache_ref, path_arena, sess.cache_root, sess.path_arena);
        } else {
            default_cache_root(goose_home[..], clutch::cfg_cache_dir(cfg), buf);
            let _ = clutch::path_ref_set(cache_ref, path_arena, buf[..]);
        }
    }
    let rep_s: const u8[:] = if has_sess && clutch::path_ref_len(sess.report_path) > 0 {
        clutch::path_ref_view(sess.report_path, sess.path_arena)
    } else {
        ".clutch-last-build.json"
    };
    let _ = clutch::path_ref_set(report_ref, path_arena, rep_s);
    return -1;
}

fn apply_session_overrides(
    cfg:            clutch::ClutchConfig&,
    sess:           const SessionManifest&,
    parsed_args:    ParsedCCArgs&,
    active_profile: u8[..64]&,
) {
    if sess.profile_name.len > 0 { clutch::set_bounded(active_profile, sess.profile_name[..]); }
    if sess.c_opt.len > 0 { clutch::set_bounded(cfg.opt_override, sess.c_opt[..]); }
    if sess.lto.len > 0 { clutch::set_bounded(cfg.lto, sess.lto[..]); }
    if sess.jobs > 0 { cfg.jobs = sess.jobs; }
    if sess.max_shard_mb > 0 { cfg.max_shard_mb = sess.max_shard_mb; }
    if sess.keep_shards { cfg.keep_shards = true; }
    if sess.injected_g {
        parsed_args.debug_flag = false;
        parsed_args.opt_level.clear();
    }
    if sess.cli_opt.len > 0 && sess.c_opt.len == 0 && cfg.opt_override.len == 0 {
        clutch::set_bounded(parsed_args.opt_level, sess.cli_opt[..]);
    }
    if sess.extra_rules.len > 0 {
        if active_profile.len == 0 { clutch::set_bounded(active_profile, "__cli__"); }
        for &sr in sess.extra_rules {
            var r = sr;
            clutch::set_bounded(r.profile, active_profile[..]);
            cfg.rules.push(r);
        }
    }
}

fn resolve_shared_layout_path(cache_root: const u8[:], c_in_path: const u8[:], out: u8[>..]&) {
    out.clear();
    if cache_root.len > 0 {
        var layout_dir: u8[>..] = [];
        layout_dir.append(cache_root);
        layout_dir.append("/layout");
        if clutch_sys::mkdir_p(layout_dir[..]) {
            var cwd_abs: u8[>..] = [];
            if !clutch_sys::abs_path(".", cwd_abs) { cwd_abs.append("."); }
            var norm_cwd: u8[>..] = [];
            clutch::normalize_slashes(cwd_abs[..], norm_cwd);
            var h16: u8[..16] = [];
            clutch::sha256_hex16(norm_cwd[..], h16);
            out.append(layout_dir[..]);
            out.push('/');
            out.append(h16[..]);
            out.append(".json");
            return;
        }
    }
    dir_of_path(c_in_path, out);
    if out.len == 0 { out.append("."); }
    out.append("/.clutch-layout.json");
}

// Returns 0 on success, 1 on fatal error, 2 to fall back to passthrough.
fn intercept_split_stage(
    c_in_path:      const u8[:],
    shard_work_dir: const u8[:],
    common_rt_out:  const u8[:],
    cache_root:     const u8[:],
    cfg:            const clutch::ClutchConfig&,
    active_profile: const u8[:],
    emit_res:       clutch::EmitResult&,
    total_c_bytes:  i64&,
    split_ms:       i64&,
) -> i32 {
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
        return 2;
    }

    var canon = clutch::CanonTable { .. };
    clutch::build_canon_table(src[..], parsed_c, canon);
    var spec_canon = clutch::SpecCanonTable { .. };
    clutch::build_spec_canon_table(src[..], parsed_c, canon, spec_canon);
    var tg = clutch::TypeGraph { .. };
    clutch::build_type_graph(src[..], parsed_c, tg);

    var layout_path: u8[>..] = [];
    resolve_shared_layout_path(cache_root, c_in_path, layout_path);
    var layout_buf: u8[>..] = [];
    if file_exists(layout_path[..]) {
        let _ = read_file(layout_path[..], layout_buf);
    }

    var plan = clutch::PartitionPlan { .. };
    clutch::build_partition_plan_canon(
        src[..], parsed_c, spec_canon, cfg, active_profile, layout_buf[..], plan,
    );
    layout_buf.clear();
    clutch::serialize_layout_json(plan, layout_buf);
    let _ = write_file_atomic(layout_path[..], layout_buf[..]);

    let emit_opts = clutch::EmitOptions {
        out_dir:               shard_work_dir,
        header_include_rel:    "clutch_common_rt.h",
        common_rt_out_path:    common_rt_out,
        max_consts_shard_mb:   cfg.max_shard_mb,
        emit_files:            true,
        inject_shared_exports: false,
        ..
    };
    if !clutch::emit_split_project_with_spec(
        src[..], parsed_c, canon, spec_canon, tg, plan, emit_opts, emit_res,
    ) {
        write_stderr("clutch: failed to emit split C shards\n");
        return 1;
    }
    total_c_bytes = src.len;
    src.clear();
    let _ = trim_memory();
    split_ms = (clock_ns() - t_split0) / 1000000;
    return 0;
}

fn maybe_prune_after_compile(cache_root: const u8[:], cfg: const clutch::ClutchConfig&, misses: i64) {
    guard cache_root.len > 0 && misses > 0 else { return; }
    var gh: u8[>..] = [];
    default_goose_home(gh);
    maybe_auto_prune(cache_root, gh[..], cfg.cache_max_gb, cfg.cache_max_days);
}

fn intercept_compile_and_link(
    emit_res:       const clutch::EmitResult&,
    tc:             const ResolvedToolchain&,
    cfg:            const clutch::ClutchConfig&,
    parsed_args:    const ParsedCCArgs&,
    active_profile: const u8[:],
    cache_root:     const u8[:],
    shard_work_dir: const u8[:],
    common_rt_out:  const u8[:],
    c_in_path:      const u8[:],
    total_c_bytes:  i64,
    split_ms:       i64,
    report_path:    const u8[:],
) -> i32 {
    var comp_res = CompileRunResult { .. };
    var scratch: u8[>..] = [];
    if !compile_shards_parallel(
        emit_res, tc, cfg, parsed_args, active_profile,
        cache_root, shard_work_dir, comp_res, scratch,
    ) {
        write_stderr(scratch[..]);
        cleanup_shards_if_needed(cfg.keep_shards, shard_work_dir, common_rt_out);
        return 1;
    }

    var link_ms: i64 = 0;
    scratch.clear();
    if !link_objects(
        tc, cfg, parsed_args, comp_res.obj_paths[..], comp_res.path_arena,
        comp_res.active_sanitizers[..], shard_work_dir, link_ms, scratch,
    ) {
        write_stderr(scratch[..]);
        cleanup_shards_if_needed(cfg.keep_shards, shard_work_dir, common_rt_out);
        return 1;
    }

    write_last_build_report(
        report_path, c_in_path, total_c_bytes, comp_res,
        link_ms, split_ms, emit_res.spec_families_json[..],
    );
    cleanup_shards_if_needed(cfg.keep_shards, shard_work_dir, common_rt_out);
    maybe_prune_after_compile(cache_root, cfg, comp_res.misses);

    scratch.clear();
    scratch.append("clutch: ");
    clutch::append_i64(scratch, comp_res.hits);
    scratch.push('/');
    clutch::append_i64(scratch, comp_res.hits + comp_res.misses);
    scratch.append(" cache hits | split ");
    clutch::append_i64(scratch, split_ms);
    scratch.append("ms | cc ");
    clutch::append_i64(scratch, comp_res.wall_ms);
    scratch.append("ms | link ");
    clutch::append_i64(scratch, link_ms);
    scratch.append("ms | peak RSS ");
    clutch::append_i64(scratch, comp_res.peak_rss_kb / 1024);
    scratch.append(" MB\n");
    write_stderr(scratch[..]);
    return 0;
}

// Handles `--cc` interception mode (invoked by `goose build` or `GOOSE_CC=clutch`).
fn run_intercept(argv0: const u8[:], cc_args: const u8[:][:]) -> i32 {
    var cfg = clutch::ClutchConfig { .. };
    var tc = ResolvedToolchain { .. };
    var parsed_args = ParsedCCArgs { .. };
    var path_arena = clutch::PathOverflowArena { .. };
    var cache_ref = clutch::PathRef { .. };
    var report_ref = clutch::PathRef { .. };
    var active_profile: u8[..64] = [];

    let early_rc = setup_intercept_session(
        argv0, cc_args, cfg, tc, parsed_args,
        path_arena, cache_ref, report_ref, active_profile,
    );
    if early_rc >= 0 { return early_rc; }

    guard parsed_args.c_inputs.len > 0 else { return 1; }
    let c_in_path = clutch::path_ref_view(parsed_args.c_inputs[0], parsed_args.path_arena);

    var shard_work_ref = clutch::PathRef { .. };
    var common_rt_ref = clutch::PathRef { .. };
    {
        var tmp_p: u8[>..] = [];
        dir_of_path(c_in_path, tmp_p);
        if tmp_p.len == 0 { tmp_p.append("."); }
        tmp_p.append("/clutch_shards");
        if !cfg.keep_shards {
            tmp_p.push('_');
            clutch::append_i64(tmp_p, clutch_sys::pid());
            tmp_p.push('_');
            clutch::append_i64(tmp_p, clock_ns());
        }
        let _ = clutch::path_ref_set(shard_work_ref, path_arena, tmp_p[..]);
        tmp_p.append("/clutch_common_rt.h");
        let _ = clutch::path_ref_set(common_rt_ref, path_arena, tmp_p[..]);
    }
    let shard_work_dir = clutch::path_ref_view(shard_work_ref, path_arena);
    let common_rt_out = clutch::path_ref_view(common_rt_ref, path_arena);
    if !clutch_sys::mkdir_p(shard_work_dir) {
        write_stderr("clutch: cannot create shard work directory\n");
        return 1;
    }

    var emit_res = clutch::EmitResult { .. };
    var total_c_bytes: i64 = 0;
    var split_ms:      i64 = 0;
    let split_rc = intercept_split_stage(
        c_in_path, shard_work_dir, common_rt_out,
        clutch::path_ref_view(cache_ref, path_arena),
        cfg, active_profile[..], emit_res, total_c_bytes, split_ms,
    );
    if split_rc == 2 {
        return exec_passthrough(tc, cfg, false, cc_args, false, parsed_args.compile_only);
    }
    if split_rc != 0 { return split_rc; }

    return intercept_compile_and_link(
        emit_res, tc, cfg, parsed_args, active_profile[..],
        clutch::path_ref_view(cache_ref, path_arena),
        shard_work_dir, common_rt_out, c_in_path, total_c_bytes, split_ms,
        clutch::path_ref_view(report_ref, path_arena),
    );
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

fn has_help_flag_before_dd(args: const u8[:][:]) -> bool {
    for i in args.len {
        let a = args[i];
        if a == "--" { return false; }
        if a == "--help" || a == "-h" { return true; }
    }
    return false;
}

fn print_build_help() {
    write_stdout("Usage:\n  clutch build [clutch-opts] <file.goose> [goose-build-opts...]\n\nBuild a Goose program using clutch's shard splitter and object cache.\n\nClutch options:\n  --cc <cc>                Compiler/ABI (auto, gcc, clang, clang-cl, cl, or path)\n  --frontend <mode|path>   Goose frontend (goose, goosew, auto, or path)\n  --c-units <N>            Split C unit count for --frontend goosew\n  --profile <name>         Profile from clutch.toml\n  --c-opt <O0..O3|Os|Oz>   Override C optimization level for all shards\n  --opt <glob>=<opt>       Per-namespace optimization rule\n  --debug-ns <glob>        Enable -O0 -g for matching namespaces\n  --san <glob>=<sans>      Enable sanitizers for matching namespaces\n  --lto <none|thin>        Link-time optimization mode\n  -j, --jobs <N>           Parallel C compiler jobs\n  --max-shard-mb <N>       Maximum C shard size in MB\n  --coalesce-kb <N>        Coalesce tiny shards below N KB (0 disables)\n  --no-cache               Disable object shard cache\n  --keep-shards            Keep intermediate clutch_shards/ directory\n  --no-dll                 Skip [[dll]] pre-build step\n  --dll-debug              Build [[dll]] targets with debug info\n  --report <path>          Write build report JSON to <path>\n  -h, --help               Show this help message\n");
}

fn print_run_help() {
    write_stdout("Usage:\n  clutch run [clutch-opts] <file.goose> [goose-build-opts...] [-- <prog-args...>]\n\nBuild a Goose program into GOOSE_HOME/clutch/run/ and execute it.\nArguments before `--` go to the build; arguments after `--` are passed to the binary.\n\nOptions:\n  Accepts all `clutch build` options (--cc, --profile, -O*, --c-opt, --opt,\n  --debug-ns, --san, -j, --lto, --no-cache, --no-dll, --dll-debug, etc.)\n  -h, --help               Show this help message\n");
}

fn push_kv_profile_rule(rules: clutch::ProfileRule[>..]&, kv: const u8[:], is_san: bool) {
    let eq = clutch::index_of_byte(kv, '=');
    guard eq > 0 && eq < kv.len else { return; }
    var r = clutch::ProfileRule { .. };
    clutch::set_bounded(r.ns_glob, kv[..eq]);
    let val = kv[eq + 1..];
    if is_san {
        clutch::set_bounded(r.sanitizers, val);
    } else {
        clutch::set_bounded(r.opt, val);
    }
    rules.push(r);
}

fn exec_build_goose_session(
    goose_home:       const u8[:],
    shim_cc_path:     const u8[:],
    sess:             const SessionManifest&,
    goose_args:       const clutch::PathRef[:],
    goose_args_arena: const clutch::PathOverflowArena&,
    needs_san:        bool,
    needs_debug:      bool,
    has_standalone:   bool,
    has_g_or_debug:   bool,
    forced_out_path:  const u8[:],
) -> i32 {
    var sess_file: u8[>..] = [];
    sess_file.append(goose_home);
    sess_file.append("/clutch/sessions");
    let _ = clutch_sys::mkdir_p(sess_file[..]);
    sess_file.append("/sess-");
    clutch::append_i64(sess_file, clutch_sys::pid());
    sess_file.push('-');
    clutch::append_u64(sess_file, clock_ns() as u64);
    sess_file.append(".cfg");
    if !write_session_manifest(sess_file[..], sess) {
        write_stderr("clutch build: failed to write session manifest\n");
        return 1;
    }

    var saved_intercept: u8[>..] = [];
    var saved_session:   u8[>..] = [];
    let had_intercept = env("CLUTCH_INTERCEPT", saved_intercept);
    let had_session = env("CLUTCH_SESSION", saved_session);

    let _ = clutch_sys::setenv("CLUTCH_INTERCEPT", "1");
    let _ = clutch_sys::setenv("CLUTCH_SESSION", sess_file[..]);

    var g_argv: u8[>..] = [];
    push_nul_arg(g_argv, "goose");
    push_nul_arg(g_argv, "build");
    push_nul_arg(g_argv, "--cc");
    push_nul_arg(g_argv, shim_cc_path);
    if (needs_san || sess.lto[..] == "thin") && !has_standalone {
        push_nul_arg(g_argv, "--standalone");
    }
    if needs_debug && !has_g_or_debug {
        push_nul_arg(g_argv, "-g");
    }
    if forced_out_path.len > 0 {
        push_nul_arg(g_argv, "-o");
        push_nul_arg(g_argv, forced_out_path);
    }
    for &ga in goose_args {
        push_nul_arg(g_argv, clutch::path_ref_view(ga, goose_args_arena));
    }

    let rc = clutch_sys::exec_argv_passthrough(g_argv[..]);
    let _ = delete_file(sess_file[..]);
    let _ = clutch_sys::setenv("CLUTCH_INTERCEPT", if had_intercept { saved_intercept[..] } else { "" });
    let _ = clutch_sys::setenv("CLUTCH_SESSION", if had_session { saved_session[..] } else { "" });
    return rc;
}

fn cmd_build(args: const u8[:][:]) -> i32 {
    if has_help_flag_before_dd(args) {
        print_build_help();
        return 0;
    }
    return cmd_build_impl(args, "");
}

fn record_forwarded_build_opt(
    a:              const u8[:],
    sess:           SessionManifest&,
    has_standalone: bool&,
    is_dry_run:     bool&,
    has_g_or_debug: bool&,
) {
    if a == "--standalone" || a == "--shared" { has_standalone = true; }
    if a == "--dry-run" { is_dry_run = true; }
    if a == "-g" || a == "--debug" || a == "--debug-info" { has_g_or_debug = true; }
    if a == "/Od" {
        clutch::set_bounded(sess.cli_opt, "O0");
    } else if a.len >= 2 && (a == "-O0" || a == "-O1" || a == "-O2" || a == "-O3" ||
        a == "-Os" || a == "-Oz" || a == "-Og" || a == "/O1" || a == "/O2") {
        clutch::set_bounded(sess.cli_opt, a[1..]);
    }
}

fn try_clutch_scalar_flag(
    args: const u8[:][:],
    i:    i64&,
    sess: SessionManifest&,
) -> bool {
    let a = args[i];
    if a == "--profile" && i + 1 < args.len {
        clutch::set_bounded(sess.profile_name, args[i + 1]);
        i += 2;
        return true;
    }
    if a == "--c-opt" && i + 1 < args.len {
        clutch::set_bounded(sess.c_opt, args[i + 1]);
        i += 2;
        return true;
    }
    if a == "--lto" && i + 1 < args.len {
        clutch::set_bounded(sess.lto, args[i + 1]);
        i += 2;
        return true;
    }
    if a.len >= 6 && clutch::starts_with(a, "--lto=") {
        clutch::set_bounded(sess.lto, a[6..]);
        i++;
        return true;
    }
    if a == "--cc" && i + 1 < args.len {
        let _ = clutch::path_ref_set(sess.req_cc, sess.path_arena, args[i + 1]);
        i += 2;
        return true;
    }
    if a == "--frontend" && i + 1 < args.len {
        let _ = clutch::path_ref_set(sess.req_frontend, sess.path_arena, args[i + 1]);
        i += 2;
        return true;
    }
    if a.len >= 11 && clutch::starts_with(a, "--frontend=") {
        let _ = clutch::path_ref_set(sess.req_frontend, sess.path_arena, a[11..]);
        i++;
        return true;
    }
    if a == "--report" && i + 1 < args.len {
        let _ = clutch::path_ref_set(sess.report_path, sess.path_arena, args[i + 1]);
        i += 2;
        return true;
    }
    return false;
}

fn parse_next_i64_arg(args: const u8[:][:], i: i64&, min_val: i64, dst: i64&) -> bool {
    guard i + 1 < args.len else { return false; }
    let n, ok = clutch::parse_i64(args[i + 1]);
    if ok && n >= min_val { dst = n; }
    i += 2;
    return true;
}

fn try_clutch_num_flag(args: const u8[:][:], i: i64&, sess: SessionManifest&) -> bool {
    let a = args[i];
    if a == "-j" || a == "--jobs" { return parse_next_i64_arg(args, i, 1, sess.jobs); }
    if a == "--c-units" { return parse_next_i64_arg(args, i, 1, sess.c_units); }
    if a == "--max-shard-mb" { return parse_next_i64_arg(args, i, 1, sess.max_shard_mb); }
    if a == "--coalesce-kb" { return parse_next_i64_arg(args, i, 0, sess.coalesce_kb); }
    return false;
}

fn try_clutch_bool_flag(
    args:      const u8[:][:],
    i:         i64&,
    sess:      SessionManifest&,
    no_dll:    bool&,
    dll_debug: bool&,
) -> bool {
    let a = args[i];
    if a == "--no-cache" { sess.no_cache = true; i++; return true; }
    if a == "--keep-shards" { sess.keep_shards = true; i++; return true; }
    if a == "--no-dll" { no_dll = true; i++; return true; }
    if a == "--dll-debug" { dll_debug = true; i++; return true; }
    return false;
}

fn try_clutch_rule_flag(args: const u8[:][:], i: i64&, sess: SessionManifest&) -> bool {
    let a = args[i];
    if a == "--opt" && i + 1 < args.len {
        push_kv_profile_rule(sess.extra_rules, args[i + 1], false);
        i += 2;
        return true;
    }
    if a == "--san" && i + 1 < args.len {
        push_kv_profile_rule(sess.extra_rules, args[i + 1], true);
        i += 2;
        return true;
    }
    if a == "--debug-ns" && i + 1 < args.len {
        var r = clutch::ProfileRule { has_debug: true, debug: true, .. };
        clutch::set_bounded(r.ns_glob, args[i + 1]);
        clutch::set_bounded(r.opt, "O0");
        sess.extra_rules.push(r);
        i += 2;
        return true;
    }
    return false;
}

fn step_build_cli_arg(
    args:             const u8[:][:],
    i:                i64&,
    sess:             SessionManifest&,
    goose_args:       clutch::PathRef[>..]&,
    goose_args_arena: clutch::PathOverflowArena&,
    src_idx:          i64&,
    no_dll:           bool&,
    dll_debug:        bool&,
    is_dry_run:       bool&,
    has_standalone:   bool&,
    has_g_or_debug:   bool&,
    after_dd:         bool&,
) {
    let a = args[i];
    if after_dd {
        push_arg_ref(goose_args, goose_args_arena, a);
        i++;
        return;
    }
    if a == "--" {
        after_dd = true;
        i++;
        return;
    }
    if try_clutch_scalar_flag(args, i, sess) ||
        try_clutch_num_flag(args, i, sess) ||
        try_clutch_bool_flag(args, i, sess, no_dll, dll_debug) ||
        try_clutch_rule_flag(args, i, sess) {
        return;
    }
    record_forwarded_build_opt(a, sess, has_standalone, is_dry_run, has_g_or_debug);
    push_arg_ref(goose_args, goose_args_arena, a);
    if goose_flag_takes_value(a) && i + 1 < args.len {
        push_arg_ref(goose_args, goose_args_arena, args[i + 1]);
        i += 2;
        return;
    }
    if !clutch::starts_with(a, "-") && clutch::ends_with(a, ".goose") && src_idx < 0 {
        src_idx = i;
    }
    i++;
}

fn set_session_config_dir(src_dir: const u8[:], sess: SessionManifest&) {
    var abs_cfg_dir: u8[>..] = [];
    let target = if clutch_sys::abs_path(src_dir, abs_cfg_dir) { abs_cfg_dir[..] } else { src_dir };
    let _ = clutch::path_ref_set(sess.config_dir, sess.path_arena, target);
}

fn try_dispatch_goosew_frontend(
    goose_home:       const u8[:],
    self_p:           const u8[:],
    tc:               const ResolvedToolchain&,
    cfg:              const clutch::ClutchConfig&,
    sess:             const SessionManifest&,
    goose_args:       const clutch::PathRef[:],
    goose_args_arena: const clutch::PathOverflowArena&,
    forced_out_path:  const u8[:],
) -> i32 {
    var eff_fe: u8[>..] = [];
    if clutch::path_ref_len(sess.req_frontend) > 0 {
        eff_fe.append(clutch::path_ref_view(sess.req_frontend, sess.path_arena));
    } else {
        eff_fe.append(clutch::cfg_frontend(cfg));
    }
    if eff_fe.len == 0 { eff_fe.append("goose"); }

    let want_gw = eff_fe[..] == "goosew" || is_explicit_frontend_path(eff_fe[..]);
    if !want_gw && eff_fe[..] != "auto" { return -1; }

    var shims_dir: u8[>..] = [];
    shims_dir.append(goose_home);
    shims_dir.append("/clutch/shims");
    var gw_path: u8[>..] = [];
    let req = if eff_fe[..] == "auto" { "" } else { eff_fe[..] };
    if resolve_goosew_binary(req, goose_home, shims_dir[..], self_p, gw_path) {
        return exec_build_goosew_session(
            gw_path[..],
            tc,
            cfg,
            sess,
            goose_args,
            goose_args_arena,
            clutch::path_ref_view(sess.cache_root, sess.path_arena),
            clutch::path_ref_view(sess.report_path, sess.path_arena),
            forced_out_path,
        );
    }
    if want_gw {
        write_stderr("clutch build: goosew frontend not found (set GOOSEW or pass --frontend <path>)\n");
        return 1;
    }
    return -1;
}

fn cmd_build_impl(args: const u8[:][:], forced_out_path: const u8[:]) -> i32 {
    var sess = SessionManifest { .. };
    var goose_args_arena = clutch::PathOverflowArena { .. };
    var goose_args: clutch::PathRef[>..] = [];
    var src_idx:    i64                  = -1;
    var no_dll = false;
    var dll_debug = false;
    var is_dry_run = false;
    var has_standalone = false;
    var has_g_or_debug = false;
    var after_dd = false;

    let argc = args.len;
    var i: i64 = 0;
    while i < argc {
        step_build_cli_arg(
            args, i, sess, goose_args, goose_args_arena,
            src_idx, no_dll, dll_debug, is_dry_run, has_standalone, has_g_or_debug, after_dd,
        );
    }

    if goose_args.len == 0 {
        write_stderr("usage: clutch build [clutch-opts] <file.goose> [goose-build-opts...]\n");
        return 2;
    }

    var buf: u8[>..] = [];
    if src_idx >= 0 && src_idx < args.len {
        dir_of_path(args[src_idx], buf);
    }
    if buf.len == 0 { buf.append("."); }
    set_session_config_dir(buf[..], sess);

    var cfg = clutch::ClutchConfig { .. };
    let _ = clutch::load_config(buf[..], cfg);
    clutch::apply_env_overrides(cfg);

    if sess.profile_name.len == 0 { clutch::set_bounded(sess.profile_name, cfg.default_profile[..]); }
    if sess.lto.len == 0 { clutch::set_bounded(sess.lto, cfg.lto[..]); }
    if sess.jobs <= 0 && cfg.jobs > 0 { sess.jobs = cfg.jobs; }

    var goose_home: u8[>..] = [];
    default_goose_home(goose_home);
    var self_p: u8[>..] = [];
    let _ = clutch_sys::self_exe(self_p);

    buf.clear();
    if clutch::path_ref_len(sess.req_cc) > 0 {
        buf.append(clutch::path_ref_view(sess.req_cc, sess.path_arena));
    } else {
        buf.append(clutch::cfg_cc(cfg));
    }
    let _ = clutch::path_ref_set(sess.req_cc, sess.path_arena, buf[..]);

    var tc = ResolvedToolchain { .. };
    var err: u8[>..] = [];
    if !resolve_toolchain(buf[..], goose_home[..], self_p[..], tc, err) {
        write_stderr("clutch build: ");
        write_stderr(err[..]);
        write_stderr("\n");
        return 1;
    }
    let _ = ensure_msvc_env_if_needed(tc, goose_home[..]);

    default_cache_root(goose_home[..], clutch::cfg_cache_dir(cfg), buf);
    let _ = clutch::path_ref_set(sess.cache_root, sess.path_arena, buf[..]);

    if clutch::path_ref_len(sess.report_path) == 0 {
        buf.clear();
        if !clutch_sys::abs_path(".clutch-last-build.json", buf) {
            buf.clear();
            buf.append(".clutch-last-build.json");
        }
        let _ = clutch::path_ref_set(sess.report_path, sess.path_arena, buf[..]);
    }

    let gw_rc = try_dispatch_goosew_frontend(
        goose_home[..], self_p[..], tc, cfg, sess,
        goose_args[..], goose_args_arena, forced_out_path,
    );
    if gw_rc >= 0 { return gw_rc; }

    if !ensure_abi_shims(tc, goose_home[..], self_p[..]) {
        write_stderr("clutch build: failed to prepare per-ABI compiler shims\n");
        return 1;
    }

    if !no_dll && !is_dry_run && cfg.dlls.len > 0 {
        let d_rc = ensure_dll_targets(cfg, tc, goose_home[..], self_p[..], "", false, dll_debug);
        if d_rc != 0 { return d_rc; }
    }

    var needs_debug = false;
    var needs_san = false;
    profile_needs_debug_or_standalone(cfg, sess.profile_name[..], sess.extra_rules[..], needs_debug, needs_san);
    if needs_debug && !has_g_or_debug { sess.injected_g = true; }

    return exec_build_goose_session(
        goose_home[..],
        clutch::path_ref_view(tc.shim_cc_path, tc.path_arena),
        sess,
        goose_args[..],
        goose_args_arena,
        needs_san,
        needs_debug,
        has_standalone,
        has_g_or_debug,
        forced_out_path,
    );
}

fn run_path_stem(path: const u8[:], out: u8[>..]&) {
    out.clear();
    var last_sep: i64 = -1;
    for i in path.len {
        if path[i] == '/' || path[i] == '\\' { last_sep = i; }
    }
    var base = if last_sep >= 0 && last_sep + 1 < path.len { path[last_sep + 1..] } else { path };
    let dot = clutch::last_index_of_byte(base, '.');
    if dot > 0 && dot < base.len { base = base[..dot]; }
    out.append(if base.len > 0 { base } else { "app" });
}

fn goose_flag_takes_value(a: const u8[:]) -> bool {
    return a == "-o" || a == "--header" || a == "--include" || a == "-D" || a == "-I" ||
        a == "-L" || a == "-l" || a == "--color" || a == "--diagnostics" ||
        a == "--stdlib" || a == "--stack-reserve";
}

fn build_flag_takes_value(a: const u8[:]) -> bool {
    return a == "--profile" || a == "--c-opt" || a == "--lto" || a == "-j" || a == "--jobs" ||
        a == "--max-shard-mb" || a == "--coalesce-kb" || a == "--cc" || a == "--frontend" ||
        a == "--c-units" || a == "--opt" || a == "--debug-ns" || a == "--san" ||
        a == "--report" || goose_flag_takes_value(a);
}

fn make_run_out_path(build_args: const u8[:][:], source_file: const u8[:], out_bin: u8[>..]&) -> bool {
    out_bin.clear();
    var buf: u8[>..] = [];
    default_goose_home(buf);
    buf.append("/clutch/run");
    if !clutch_sys::mkdir_p(buf[..]) {
        write_stderr("clutch run: cannot create run directory\n");
        return false;
    }

    var hash_in: u8[>..] = [];
    if source_file.len > 0 {
        if !clutch_sys::abs_path(source_file, hash_in) {
            hash_in.append(source_file);
        }
    }
    hash_in.push('\n');
    for &ba in build_args {
        hash_in.append(ba);
        hash_in.push(0);
    }

    var h_hex: u8[>..] = [];
    clutch::sha256_hex(hash_in[..], h_hex);
    out_bin.append(buf[..]);
    out_bin.push('/');
    out_bin.append(if h_hex.len >= 16 { h_hex[..16] } else { h_hex[..] });
    out_bin.push('_');
    run_path_stem(source_file, buf);
    out_bin.append(buf[..]);
    if clutch_sys::host_os() == 1 { out_bin.append(".exe"); }
    return true;
}

fn cmd_run(args: const u8[:][:]) -> i32 {
    if has_help_flag_before_dd(args) {
        print_run_help();
        return 0;
    }

    var dd_idx: i64 = -1;
    for i in args.len {
        if args[i] == "--" {
            dd_idx = i;
            break;
        }
    }

    let build_args: const u8[:][:] = if dd_idx >= 0 { args[..dd_idx] } else { args };
    let prog_args: const u8[:][:] = if dd_idx >= 0 && dd_idx + 1 < args.len {
        args[dd_idx + 1..]
    } else {
        args[args.len..]
    };

    if build_args.len == 0 {
        write_stderr("usage: clutch run [clutch-opts] <file.goose> [goose-build-opts...] [-- <prog-args...>]\n");
        return 2;
    }

    var src_idx:           i64 = -1;
    var out_idx:           i64 = -1;
    var explicit_o_inline: i64 = -1;
    let b_argc = build_args.len;
    var i: i64 = 0;
    while i < b_argc {
        let a = build_args[i];
        if a == "-o" && i + 1 < build_args.len {
            out_idx = i + 1;
            explicit_o_inline = -1;
            i += 2;
            continue;
        }
        if a.len > 2 && clutch::starts_with(a, "-o") {
            explicit_o_inline = i;
            out_idx = -1;
            i++;
            continue;
        }
        if build_flag_takes_value(a) && i + 1 < build_args.len {
            i += 2;
            continue;
        }
        if !clutch::starts_with(a, "-") && clutch::ends_with(a, ".goose") && src_idx < 0 {
            src_idx = i;
        }
        i++;
    }

    let source_file: const u8[:] = if src_idx >= 0 && src_idx < build_args.len { build_args[src_idx] } else { "" };
    var out_bin: u8[>..] = [];
    var is_forced = false;
    if out_idx >= 0 && out_idx < build_args.len {
        out_bin.append(build_args[out_idx]);
    } else if explicit_o_inline >= 0 && explicit_o_inline < build_args.len {
        let o_arg = build_args[explicit_o_inline];
        if o_arg.len > 2 { out_bin.append(o_arg[2..]); }
    } else {
        if !make_run_out_path(build_args, source_file, out_bin) { return 1; }
        is_forced = true;
    }

    let build_rc = cmd_build_impl(build_args, if is_forced { out_bin[..] } else { "" });
    if build_rc != 0 { return build_rc; }

    var exec_bin: u8[>..] = [];
    if !clutch_sys::abs_path(out_bin[..], exec_bin) {
        exec_bin.append(out_bin[..]);
    }

    var run_argv: u8[>..] = [];
    push_nul_arg(run_argv, exec_bin[..]);
    for &pa in prog_args {
        push_nul_arg(run_argv, pa);
    }
    return clutch_sys::exec_argv_passthrough(run_argv[..]);
}
