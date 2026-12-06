// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// `clutch bloat` compile-time, peak RSS, C size, specialization, and section-size profiler.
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
import .build_cmd;

struct NsBloatRow {
    ns:           u8[..64] = [],
    shards:       i64      = 0,
    fns:          i64      = 0,
    c_bytes:      i64      = 0,
    text_bytes:   i64      = 0,
    rodata_bytes: i64      = 0,
    compile_ms:   i64      = 0,
    peak_rss_kb:  i64      = 0,
    hits:         i64      = 0,
}

fn json_extract_i64_field(line: const u8[:], key: const u8[:]) -> i64 {
    var pat: u8[>..] = [];
    pat.push('"');
    pat.append(key);
    pat.append("\":");
    let pos = clutch::index_of(line, pat[..]);
    if pos < 0 { return 0; }
    var rem: const u8[:] = clutch::trim_ascii(line[pos + pat.len..]);
    var end: i64         = 0;
    while end < rem.len && (clutch::is_ascii_digit(rem[end]) || (end == 0 && rem[end] == '-')) {
        end++;
    }
    if end == 0 { return 0; }
    let v, ok = clutch::parse_i64(rem[..end]);
    return if ok { v } else { 0 };
}

fn json_extract_str_field(line: const u8[:], key: const u8[:], out: u8[..128]&) {
    out.clear();
    var pat: u8[>..] = [];
    pat.push('"');
    pat.append(key);
    pat.append("\":\"");
    let pos = clutch::index_of(line, pat[..]);
    if pos < 0 { return; }
    var i = pos + pat.len;
    while i < line.len && line[i] != '"' {
        if line[i] == '\\' && i + 1 < line.len { i++; }
        if out.len < out.cap { out.push(line[i]); }
        i++;
    }
}

fn row_sort_key(r: const NsBloatRow&, sort_by: const u8[:]) -> i64 {
    if sort_by == "time" { return r.compile_ms; }
    if sort_by == "rodata" { return r.rodata_bytes; }
    if sort_by == "cbytes" { return r.c_bytes; }
    if sort_by == "rss" { return r.peak_rss_kb; }
    if sort_by == "fns" { return r.fns; }
    return r.text_bytes;
}

fn append_pad_right(out: u8[>..]&, s: const u8[:], width: i64) {
    out.append(s);
    var p = s.len;
    while p < width {
        out.push(' ');
        p++;
    }
}

fn append_pad_left(out: u8[>..]&, s: const u8[:], width: i64) {
    var p = s.len;
    while p < width {
        out.push(' ');
        p++;
    }
    out.append(s);
}

fn format_dec1(val_x10: i64, out: u8[>..]&) {
    clutch::append_i64(out, val_x10 / 10);
    out.push('.');
    clutch::append_i64(out, val_x10 % 10);
}

fn render_bloat_report(
    report_json: const u8[:],
    sort_by:     const u8[:],
    top_n:       i64,
    fmt:         const u8[:],
) -> i32 {
    if fmt == "json" {
        write_stdout(report_json);
        return 0;
    }

    var total_c:    i64             = 0;
    var hits:       i64             = 0;
    var misses:     i64             = 0;
    var split_ms:   i64             = 0;
    var wall_ms:    i64             = 0;
    var link_ms:    i64             = 0;
    var peak_rss:   i64             = 0;
    var total_text: i64             = 0;
    var total_ro:   i64             = 0;
    var rows:       NsBloatRow[>..] = [];

    var rem: const u8[:] = report_json;
    while rem.len > 0 {
        let line, rest = clutch::take_next_line(rem);
        rem = rest;
        if clutch::index_of(line, "\"total_c_bytes\":") >= 0 {
            total_c = json_extract_i64_field(line, "total_c_bytes");
        } else if clutch::index_of(line, "\"hits\":") >= 0 {
            hits = json_extract_i64_field(line, "hits");
        } else if clutch::index_of(line, "\"misses\":") >= 0 {
            misses = json_extract_i64_field(line, "misses");
        } else if clutch::index_of(line, "\"split_ms\":") >= 0 {
            split_ms = json_extract_i64_field(line, "split_ms");
        } else if clutch::index_of(line, "\"compile_wall_ms\":") >= 0 {
            wall_ms = json_extract_i64_field(line, "compile_wall_ms");
        } else if clutch::index_of(line, "\"link_ms\":") >= 0 {
            link_ms = json_extract_i64_field(line, "link_ms");
        } else if clutch::index_of(line, "\"peak_rss_kb\":") >= 0 && clutch::index_of(line, "\"shard\":") < 0 {
            peak_rss = json_extract_i64_field(line, "peak_rss_kb");
        } else if clutch::index_of(line, "\"shard\":") >= 0 {
            var ns_b: u8[..128] = [];
            json_extract_str_field(line, "ns", ns_b);
            let cb = json_extract_i64_field(line, "c_bytes");
            let fn_c = json_extract_i64_field(line, "fn_count");
            let cm = json_extract_i64_field(line, "compile_ms");
            let rk = json_extract_i64_field(line, "peak_rss_kb");
            let tb = json_extract_i64_field(line, "text_bytes");
            let rb = json_extract_i64_field(line, "rodata_bytes");
            let is_hit = clutch::index_of(line, "\"cache_hit\":true") >= 0;

            total_text += tb;
            total_ro += rb;

            var idx: i64 = -1;
            for i in rows.len {
                if rows[i].ns[..] == ns_b[..] {
                    idx = i;
                    break;
                }
            }
            if idx < 0 {
                var r = NsBloatRow { .. };
                let lim = min(ns_b.len, r.ns.cap);
                r.ns.append(ns_b[..lim]);
                rows.push(r);
                idx = rows.len - 1;
            }
            rows[idx].shards++;
            rows[idx].fns += fn_c;
            rows[idx].c_bytes += cb;
            rows[idx].text_bytes += tb;
            rows[idx].rodata_bytes += rb;
            rows[idx].compile_ms += cm;
            if rk > rows[idx].peak_rss_kb { rows[idx].peak_rss_kb = rk; }
            if is_hit { rows[idx].hits++; }
        }
    }

    // Sort rows descending by selected sort key.
    var gap: i64 = rows.len / 2;
    while gap > 0 {
        var i: i64 = gap;
        while i < rows.len {
            let cur = rows[i];
            let cur_k = row_sort_key(cur, sort_by);
            var j: i64 = i;
            while j >= gap && row_sort_key(rows[j - gap], sort_by) < cur_k {
                rows[j] = rows[j - gap];
                j -= gap;
            }
            rows[j] = cur;
            i++;
        }
        gap /= 2;
    }

    var out: u8[>..] = [];
    out.append("clutch bloat summary: C ");
    format_dec1((total_c * 10) / (1024 * 1024), out);
    out.append(" MB | shards ");
    clutch::append_i64(out, hits + misses);
    out.append(" (");
    clutch::append_i64(out, hits);
    out.append(" hits) | split ");
    clutch::append_i64(out, split_ms);
    out.append("ms | cc ");
    clutch::append_i64(out, wall_ms);
    out.append("ms | link ");
    clutch::append_i64(out, link_ms);
    out.append("ms | peak RSS ");
    clutch::append_i64(out, peak_rss / 1024);
    out.append(" MB | .text ");
    clutch::append_i64(out, total_text / 1024);
    out.append(" KB | .rodata ");
    clutch::append_i64(out, total_ro / 1024);
    out.append(" KB\n\n");

    if fmt == "md" {
        out.append("| namespace | shards | fns | c_mb | text_kb | rodata_kb | compile_s | peak_rss_mb | cache |\n");
        out.append("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
    } else {
        append_pad_right(out, "namespace", 22);
        append_pad_left(out, "shards", 7);
        append_pad_left(out, "fns", 7);
        append_pad_left(out, "c_mb", 8);
        append_pad_left(out, "text_kb", 9);
        append_pad_left(out, "rodata_kb", 10);
        append_pad_left(out, "compile_s", 10);
        append_pad_left(out, "rss_mb", 8);
        append_pad_left(out, "cache", 8);
        out.push('\n');
    }

    let lim = min(rows.len, top_n);
    var num: u8[>..] = [];
    for i in lim {
        let r .= rows[i];
        if fmt == "md" {
            out.append("| ");
            out.append(r.ns[..]);
            out.append(" | ");
            clutch::append_i64(out, r.shards);
            out.append(" | ");
            clutch::append_i64(out, r.fns);
            out.append(" | ");
            format_dec1((r.c_bytes * 10) / (1024 * 1024), out);
            out.append(" | ");
            clutch::append_i64(out, r.text_bytes / 1024);
            out.append(" | ");
            clutch::append_i64(out, r.rodata_bytes / 1024);
            out.append(" | ");
            format_dec1((r.compile_ms * 10) / 1000, out);
            out.append(" | ");
            clutch::append_i64(out, r.peak_rss_kb / 1024);
            out.append(" | ");
            clutch::append_i64(out, r.hits);
            out.push('/');
            clutch::append_i64(out, r.shards);
            out.append(" |\n");
        } else {
            append_pad_right(out, r.ns[..], 22);
            num.clear(); clutch::append_i64(num, r.shards); append_pad_left(out, num[..], 7);
            num.clear(); clutch::append_i64(num, r.fns); append_pad_left(out, num[..], 7);
            num.clear(); format_dec1((r.c_bytes * 10) / (1024 * 1024), num); append_pad_left(out, num[..], 8);
            num.clear(); clutch::append_i64(num, r.text_bytes / 1024); append_pad_left(out, num[..], 9);
            num.clear(); clutch::append_i64(num, r.rodata_bytes / 1024); append_pad_left(out, num[..], 10);
            num.clear(); format_dec1((r.compile_ms * 10) / 1000, num); append_pad_left(out, num[..], 10);
            num.clear(); clutch::append_i64(num, r.peak_rss_kb / 1024); append_pad_left(out, num[..], 8);
            num.clear(); clutch::append_i64(num, r.hits); num.push('/'); clutch::append_i64(num, r.shards); append_pad_left(out, num[..], 8);
            out.push('\n');
        }
    }

    // Render Top-N specialization families (when present in report JSON).
    let sf_idx = clutch::index_of(report_json, "\"spec_families\":");
    if sf_idx >= 0 {
        let sf_slice = report_json[sf_idx..];
        let arr_s = clutch::index_of_byte(sf_slice, '[');
        let arr_e = clutch::index_of_byte(sf_slice, ']');
        if arr_s >= 0 && arr_e > arr_s + 1 {
            var spec_items: u8[>..] = [];
            var s_pos = arr_s + 1;
            var printed: i64 = 0;
            let sf_lim = min(top_n, 10);
            var fam_name: u8[..128] = [];
            var fam_ns:   u8[..128] = [];
            while s_pos < arr_e && printed < sf_lim {
                let ob = clutch::index_of_byte(sf_slice[s_pos..arr_e], '{');
                if ob < 0 { break; }
                let cb = clutch::index_of_byte(sf_slice[s_pos + ob..arr_e], '}');
                if cb < 0 { break; }
                let item = sf_slice[s_pos + ob..s_pos + ob + cb + 1];
                s_pos = s_pos + ob + cb + 1;

                json_extract_str_field(item, "name", fam_name);
                json_extract_str_field(item, "ns", fam_ns);
                let sp_cnt = json_extract_i64_field(item, "specs");
                let sp_cb = json_extract_i64_field(item, "c_bytes");
                if fam_name.len == 0 { continue; }
                if printed == 0 {
                    spec_items.append("\nTop specialization families:\n");
                    if fmt == "md" {
                        spec_items.append("| family | namespace | specs | c_kb |\n| :--- | :--- | ---: | ---: |\n");
                    } else {
                        append_pad_right(spec_items, "family", 38);
                        append_pad_right(spec_items, "namespace", 18);
                        append_pad_left(spec_items, "specs", 7);
                        append_pad_left(spec_items, "c_kb", 9);
                        spec_items.push('\n');
                    }
                }
                if fmt == "md" {
                    spec_items.append("| ");
                    spec_items.append(fam_name[..]);
                    spec_items.append(" | ");
                    spec_items.append(fam_ns[..]);
                    spec_items.append(" | ");
                    clutch::append_i64(spec_items, sp_cnt);
                    spec_items.append(" | ");
                    clutch::append_i64(spec_items, sp_cb / 1024);
                    spec_items.append(" |\n");
                } else {
                    append_pad_right(spec_items, fam_name[..], 38);
                    append_pad_right(spec_items, fam_ns[..], 18);
                    num.clear(); clutch::append_i64(num, sp_cnt); append_pad_left(spec_items, num[..], 7);
                    num.clear(); clutch::append_i64(num, sp_cb / 1024); append_pad_left(spec_items, num[..], 9);
                    spec_items.push('\n');
                }
                printed++;
            }
            if spec_items.len > 0 {
                out.append(spec_items[..]);
            }
        }
    }

    write_stdout(out[..]);
    return 0;
}

fn bloat_from_c_file(
    c_path:      const u8[:],
    req_cc_arg:  const u8[:],
    report_path: const u8[:],
    sort_by:     const u8[:],
    top_n:       i64,
    fmt:         const u8[:],
) -> i32 {
    var goose_home: u8[>..] = [];
    default_goose_home(goose_home);
    var self_p: u8[>..] = [];
    let _ = clutch_sys::self_exe(self_p);

    var cfg = clutch::ClutchConfig { .. };
    let _ = clutch::load_config(".", cfg);
    clutch::apply_env_overrides(cfg);
    cfg.coalesce_kb = 0;

    let eff_cc = if req_cc_arg.len > 0 { req_cc_arg } else { clutch::cfg_cc(cfg) };
    var tc = ResolvedToolchain { .. };
    var tc_err: u8[>..] = [];
    if !resolve_toolchain(eff_cc, goose_home[..], self_p[..], tc, tc_err) {
        write_stderr("clutch bloat --from-c: ");
        write_stderr(tc_err[..]);
        write_stderr("\n");
        return 1;
    }

    var src: u8[>..] = [];
    if !read_file(c_path, src) {
        write_stderr("clutch bloat --from-c: cannot read file\n");
        return 1;
    }
    var parsed = clutch::ParsedC { .. };
    if !clutch::parse_goose_c(src[..], parsed) {
        write_stderr("clutch bloat --from-c: not a valid Goose C file\n");
        return 1;
    }
    let t0 = clock_ns();
    var canon = clutch::CanonTable { .. };
    clutch::build_canon_table(src[..], parsed, canon);
    var tg = clutch::TypeGraph { .. };
    clutch::build_type_graph(src[..], parsed, tg);
    var plan = clutch::PartitionPlan { .. };
    clutch::build_partition_plan(src[..], parsed, cfg, "", "", plan);

    var work_dir: u8[>..] = [];
    work_dir.append(goose_home[..]);
    work_dir.append("/clutch/sessions/bloat-");
    clutch::append_i64(work_dir, clutch_sys::pid());
    let _ = clutch_sys::mkdir_p(work_dir[..]);

    var c_dir: u8[>..] = [];
    dir_of_path(c_path, c_dir);
    if c_dir.len == 0 { c_dir.append("."); }
    var common_rt_out: u8[>..] = [];
    common_rt_out.append(c_dir[..]);
    common_rt_out.append("/clutch_bloat_rt_");
    clutch::append_i64(common_rt_out, clutch_sys::pid());
    common_rt_out.append(".h");
    var rt_base: u8[>..] = [];
    rt_base.append("clutch_bloat_rt_");
    clutch::append_i64(rt_base, clutch_sys::pid());
    rt_base.append(".h");

    var emit_res = clutch::EmitResult { .. };
    let opts = clutch::EmitOptions {
        out_dir:             work_dir[..],
        header_include_rel:  rt_base[..],
        common_rt_out_path:  common_rt_out[..],
        max_consts_shard_mb: cfg.max_shard_mb,
        emit_files:          true,
        ..
    };
    if !clutch::emit_split_project(src[..], parsed, canon, tg, plan, opts, emit_res) {
        let _ = clutch_sys::remove_tree(work_dir[..]);
        let _ = delete_file(common_rt_out[..]);
        return 1;
    }
    let total_c = src.len;
    src.clear();
    let split_ms = (clock_ns() - t0) / 1000000;

    var cache_root: u8[>..] = [];
    default_cache_root(goose_home[..], clutch::cfg_cache_dir(cfg), cache_root);
    var p_args = ParsedCCArgs { style: tc.style, .. };
    var comp_res = CompileRunResult { .. };
    var comp_err: u8[>..] = [];
    if !compile_shards_parallel(emit_res, tc, cfg, p_args, "", cache_root[..], work_dir[..], comp_res, comp_err) {
        write_stderr(comp_err[..]);
        let _ = clutch_sys::remove_tree(work_dir[..]);
        let _ = delete_file(common_rt_out[..]);
        return 1;
    }
    let _ = clutch_sys::remove_tree(work_dir[..]);
    let _ = delete_file(common_rt_out[..]);

    let rep_p = if report_path.len > 0 { report_path } else { ".clutch-last-build.json" };
    write_last_build_report(rep_p, c_path, total_c, comp_res, 0, split_ms, emit_res.spec_families_json[..]);
    var rep: u8[>..] = [];
    if !read_file(rep_p, rep) { return 1; }
    return render_bloat_report(rep[..], sort_by, top_n, fmt);
}

fn cmd_bloat(args: const u8[:][:]) -> i32 {
    var sort_by: u8[..16] = ['t', 'e', 'x', 't'];
    var fmt:     u8[..16] = ['t', 'a', 'b', 'l', 'e'];
    var top_n:   i64      = 20;
    var use_last = false;
    var from_c:      u8[>..] = [];
    var req_cc_arg:  u8[>..] = [];
    var report_path: u8[>..] = [];
    var build_args_arena = clutch::PathOverflowArena { .. };
    var build_args: clutch::PathRef[>..] = [];

    var i: i64 = 0;
    while i < args.len {
        let a = args[i];
        if a == "--last" {
            use_last = true;
            i++;
        } else if a == "--from-c" && i + 1 < args.len {
            from_c.clear();
            from_c.append(args[i + 1]);
            i += 2;
        } else if a == "--report" && i + 1 < args.len {
            report_path.clear();
            report_path.append(args[i + 1]);
            i += 2;
        } else if a == "--cc" && i + 1 < args.len {
            req_cc_arg.clear();
            req_cc_arg.append(args[i + 1]);
            push_arg_ref(build_args, build_args_arena, a);
            push_arg_ref(build_args, build_args_arena, args[i + 1]);
            i += 2;
        } else if a == "--sort" && i + 1 < args.len {
            clutch::set_bounded(sort_by, args[i + 1]);
            i += 2;
        } else if a == "--top" && i + 1 < args.len {
            let n, ok = clutch::parse_i64(args[i + 1]);
            if ok && n > 0 { top_n = n; }
            i += 2;
        } else if a == "--json" {
            clutch::set_bounded(fmt, "json");
            i++;
        } else if a == "--md" {
            clutch::set_bounded(fmt, "md");
            i++;
        } else if a == "--table" {
            clutch::set_bounded(fmt, "table");
            i++;
        } else {
            push_arg_ref(build_args, build_args_arena, a);
            i++;
        }
    }

    if from_c.len > 0 {
        return bloat_from_c_file(from_c[..], req_cc_arg[..], report_path[..], sort_by[..], top_n, fmt[..]);
    }

    let rep_p = if report_path.len > 0 { report_path[..] } else { ".clutch-last-build.json" };
    if !use_last {
        if build_args.len == 0 {
            write_stderr("usage: clutch bloat [--last | --from-c main.c | <file.goose> [build-opts...]] [--sort time|text|rodata|cbytes|rss|fns] [--top N] [--table|--json|--md]\n");
            return 2;
        }
        var has_out = false;
        var has_coal = false;
        for bi in build_args.len {
            let v = clutch::path_ref_view(build_args[bi], build_args_arena);
            if v == "-o" { has_out = true; }
            if v == "--coalesce-kb" { has_coal = true; }
        }
        var tmp_out: u8[>..] = [];
        if !has_out {
            var gh: u8[>..] = [];
            default_goose_home(gh);
            var sess_dir: u8[>..] = [];
            sess_dir.append(gh[..]);
            sess_dir.append("/clutch/sessions");
            let _ = clutch_sys::mkdir_p(sess_dir[..]);
            tmp_out.append(sess_dir[..]);
            tmp_out.append("/bloat-bin-");
            clutch::append_i64(tmp_out, clutch_sys::pid());
            if clutch_sys::host_os() == 1 { tmp_out.append(".exe"); }
        }
        var fwd: (const u8[:])[>..] = [];
        if !has_coal {
            fwd.push("--coalesce-kb");
            fwd.push("0");
        }
        if report_path.len > 0 {
            fwd.push("--report");
            fwd.push(report_path[..]);
        }
        if tmp_out.len > 0 {
            fwd.push("-o");
            fwd.push(tmp_out[..]);
        }
        for bi in build_args.len {
            fwd.push(clutch::path_ref_view(build_args[bi], build_args_arena));
        }
        let rc = cmd_build(fwd[..]);
        if tmp_out.len > 0 {
            let _ = delete_file(tmp_out[..]);
        }
        if rc != 0 { return rc; }
    }

    var rep: u8[>..] = [];
    if !read_file(rep_p, rep) {
        write_stderr("clutch bloat: report file not found (run `clutch build` first)\n");
        return 1;
    }
    return render_bloat_report(rep[..], sort_by[..], top_n, fmt[..]);
}
