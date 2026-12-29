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

struct BloatSummary {
    total_c:    i64 = 0,
    hits:       i64 = 0,
    misses:     i64 = 0,
    split_ms:   i64 = 0,
    wall_ms:    i64 = 0,
    link_ms:    i64 = 0,
    peak_rss:   i64 = 0,
    total_text: i64 = 0,
    total_ro:   i64 = 0,
}

struct SpecFamRow {
    name:    u8[..128] = [],
    ns:      u8[..64]  = [],
    specs:   i64       = 0,
    c_bytes: i64       = 0,
}

fn make_json_key_pat(key: const u8[:], pat: u8[..64]&) -> bool {
    pat.clear();
    guard key.len + 3 <= pat.cap else { return false; }
    pat.push('"');
    pat.append(key);
    pat.append("\":");
    return true;
}

fn json_extract_i64_field(line: const u8[:], key: const u8[:]) -> i64 {
    var pat: u8[..64] = [];
    if !make_json_key_pat(key, pat) { return 0; }
    let pos = clutch::index_of(line, pat[..]);
    guard pos >= 0 else { return 0; }
    let start = pos + pat.len;
    guard start >= 0 && start <= line.len else { return 0; }
    let rem = clutch::trim_ascii(line[start..]);
    var end: i64 = 0;
    for k in rem.len {
        let ch = rem[k];
        if !(clutch::is_ascii_digit(ch) || (k == 0 && ch == '-')) { break; }
        end = k + 1;
    }
    guard end > 0 && end <= rem.len else { return 0; }
    let v, ok = clutch::parse_i64(rem[..end]);
    return if ok { v } else { 0 };
}

fn json_extract_str_field(line: const u8[:], key: const u8[:], out: u8[..128]&) {
    out.clear();
    var pat: u8[..64] = [];
    if !make_json_key_pat(key, pat) { return; }
    let pos = clutch::index_of(line, pat[..]);
    guard pos >= 0 else { return; }
    let start = pos + pat.len;
    guard start >= 0 && start <= line.len else { return; }
    let rem = line[start..];
    var i: i64 = 0;
    for k in rem.len {
        if !clutch::is_ascii_space(rem[k]) { break; }
        i = k + 1;
    }
    guard i < rem.len && rem[i] == '"' else { return; }
    i++;
    let rlen = rem.len;
    while i < rlen {
        let ch = rem[i];
        if ch == '"' { break; }
        if ch == '\\' {
            i++;
            if i >= rem.len { break; }
            if out.len < out.cap { out.push(rem[i]); }
        } else {
            if out.len < out.cap { out.push(ch); }
        }
        i++;
    }
}

fn next_json_object(arr: const u8[:], pos: i64&) -> const u8[:] {
    let p = pos;
    guard p >= 0 && p < arr.len else { return ""; }
    let ob = clutch::index_of_byte(arr[p..], '{');
    guard ob >= 0 else { return ""; }
    let start = p + ob;
    guard start >= 0 && start <= arr.len else { return ""; }
    let rest = arr[start..];
    let cb = clutch::index_of_byte(rest, '}');
    guard cb >= 0 && cb < rest.len else { return ""; }
    pos = start + cb + 1;
    return rest[..cb + 1];
}

fn find_json_array_bounds(src: const u8[:], key: const u8[:], arr_s: i64&, arr_e: i64&) -> bool {
    let idx = clutch::index_of(src, key);
    guard idx >= 0 && idx < src.len else { return false; }
    let slice = src[idx..];
    let s = clutch::index_of_byte(slice, '[');
    let e = clutch::index_of_byte(slice, ']');
    guard s >= 0 && e > s && e < slice.len else { return false; }
    arr_s = idx + s;
    arr_e = idx + e + 1;
    return true;
}

fn i64_abs(v: i64) -> i64 {
    return if v < 0 { -v } else { v };
}

fn format_dec1(val_x10: i64, out: u8[>..]&) {
    clutch::append_i64(out, val_x10 / 10);
    out.push('.');
    clutch::append_i64(out, val_x10 % 10);
}

fn append_signed_i64(out: u8[>..]&, v: i64) {
    if v >= 0 {
        out.push('+');
        clutch::append_i64(out, v);
    } else {
        out.push('-');
        clutch::append_i64(out, -v);
    }
}

fn append_signed_dec1(val_x10: i64, out: u8[>..]&) {
    if val_x10 >= 0 {
        out.push('+');
        format_dec1(val_x10, out);
    } else {
        out.push('-');
        format_dec1(-val_x10, out);
    }
}

fn append_signed_kb(bytes: i64, out: u8[>..]&) {
    append_signed_dec1((bytes * 10) / 1024, out);
    out.append(" KB");
}

fn append_signed_ms(ms: i64, out: u8[>..]&) {
    append_signed_i64(out, ms);
    out.append(" ms");
}

fn append_signed_rss_kb(kb: i64, out: u8[>..]&) {
    append_signed_i64(out, kb);
    out.append(" KB");
}

fn row_sort_key(r: const NsBloatRow&, sort_by: const u8[:]) -> i64 {
    if sort_by == "time" { return r.compile_ms; }
    if sort_by == "rodata" { return r.rodata_bytes; }
    if sort_by == "cbytes" { return r.c_bytes; }
    if sort_by == "rss" { return r.peak_rss_kb; }
    if sort_by == "fns" { return r.fns; }
    return r.text_bytes;
}

fn sort_ns_rows(rows: NsBloatRow[>..]&, sort_by: const u8[:], use_abs: bool) {
    let n = rows.len;
    var gap: i64 = n / 2;
    while gap > 0 {
        for i in gap..n {
            let cur = rows[i];
            let raw_k = row_sort_key(cur, sort_by);
            let cur_k = if use_abs { i64_abs(raw_k) } else { raw_k };
            var j: i64 = i;
            let lim = rows.len;
            while j >= gap && j < lim {
                let prev_idx = j - gap;
                guard prev_idx >= 0 && prev_idx < rows.len else { break; }
                let prev_raw = row_sort_key(rows[prev_idx], sort_by);
                let prev_k = if use_abs { i64_abs(prev_raw) } else { prev_raw };
                if prev_k >= cur_k { break; }
                rows[j] = rows[prev_idx];
                j = prev_idx;
            }
            if j >= 0 && j < rows.len { rows[j] = cur; }
        }
        gap /= 2;
    }
}

fn sort_spec_rows_abs(specs: SpecFamRow[>..]&) {
    let n = specs.len;
    var gap: i64 = n / 2;
    while gap > 0 {
        for i in gap..n {
            let cur = specs[i];
            let cur_k = i64_abs(cur.c_bytes);
            var j: i64 = i;
            let lim = specs.len;
            while j >= gap && j < lim {
                let prev_idx = j - gap;
                guard prev_idx >= 0 && prev_idx < specs.len else { break; }
                if i64_abs(specs[prev_idx].c_bytes) >= cur_k { break; }
                specs[j] = specs[prev_idx];
                j = prev_idx;
            }
            if j >= 0 && j < specs.len { specs[j] = cur; }
        }
        gap /= 2;
    }
}

fn append_pad_right(out: u8[>..]&, s: const u8[:], width: i64) {
    out.append(s);
    if s.len >= width {
        out.push(' ');
        return;
    }
    for _ in width - s.len {
        out.push(' ');
    }
}

fn append_pad_left(out: u8[>..]&, s: const u8[:], width: i64) {
    if s.len < width {
        for _ in width - s.len {
            out.push(' ');
        }
    }
    out.append(s);
}

fn parse_bloat_report(
    report_json: const u8[:],
    sum:         BloatSummary&,
    rows:        NsBloatRow[>..]&,
    specs:       SpecFamRow[>..]&,
) {
    rows.clear();
    specs.clear();
    sum.total_c = json_extract_i64_field(report_json, "total_c_bytes");
    sum.hits = json_extract_i64_field(report_json, "hits");
    sum.misses = json_extract_i64_field(report_json, "misses");
    sum.split_ms = json_extract_i64_field(report_json, "split_ms");
    sum.wall_ms = json_extract_i64_field(report_json, "compile_wall_ms");
    sum.link_ms = json_extract_i64_field(report_json, "link_ms");
    sum.peak_rss = 0;
    sum.total_text = 0;
    sum.total_ro = 0;

    var arr_s: i64 = 0;
    var arr_e: i64 = 0;
    if find_json_array_bounds(report_json, "\"shards\":", arr_s, arr_e) {
        let s = arr_s;
        let e = arr_e;
        if s >= 0 && s <= report_json.len {
            sum.peak_rss = json_extract_i64_field(report_json[..s], "peak_rss_kb");
        }
        if sum.peak_rss == 0 && e >= 0 && e <= report_json.len {
            sum.peak_rss = json_extract_i64_field(report_json[e..], "peak_rss_kb");
        }
        if s >= 0 && e > s && e <= report_json.len {
            let sh_arr = report_json[s..e];
            var pos:  i64       = 1;
            var ns_b: u8[..128] = [];
            while true {
                let item = next_json_object(sh_arr, pos);
                if item.len == 0 { break; }
                json_extract_str_field(item, "ns", ns_b);
                let c_bytes = json_extract_i64_field(item, "c_bytes");
                let fn_c = json_extract_i64_field(item, "fn_count");
                let cm = json_extract_i64_field(item, "compile_ms");
                let rk = json_extract_i64_field(item, "peak_rss_kb");
                let tb = json_extract_i64_field(item, "text_bytes");
                let rb = json_extract_i64_field(item, "rodata_bytes");
                let is_hit = clutch::index_of(item, "\"cache_hit\":true") >= 0;

                sum.total_text += tb;
                sum.total_ro += rb;
                if rk > sum.peak_rss { sum.peak_rss = rk; }

                var found = false;
                for &row in rows {
                    if row.ns[..] == ns_b[..] {
                        row.shards++;
                        row.fns += fn_c;
                        row.c_bytes += c_bytes;
                        row.text_bytes += tb;
                        row.rodata_bytes += rb;
                        row.compile_ms += cm;
                        if rk > row.peak_rss_kb { row.peak_rss_kb = rk; }
                        if is_hit { row.hits++; }
                        found = true;
                        break;
                    }
                }
                if !found {
                    var r = NsBloatRow {
                        shards:       1,
                        fns:          fn_c,
                        c_bytes:      c_bytes,
                        text_bytes:   tb,
                        rodata_bytes: rb,
                        compile_ms:   cm,
                        peak_rss_kb:  rk,
                        hits:         if is_hit { 1 } else { 0 },
                        ..
                    };
                    clutch::set_bounded(r.ns, ns_b[..]);
                    rows.push(r);
                }
            }
        }
    } else {
        sum.peak_rss = json_extract_i64_field(report_json, "peak_rss_kb");
    }

    if find_json_array_bounds(report_json, "\"spec_families\":", arr_s, arr_e) {
        let s = arr_s;
        let e = arr_e;
        if s >= 0 && s <= e && e <= report_json.len && e - s > 2 {
            let sf_arr = report_json[s..e];
            var pos:      i64       = 1;
            var fam_name: u8[..128] = [];
            var fam_ns:   u8[..128] = [];
            while true {
                let item = next_json_object(sf_arr, pos);
                if item.len == 0 { break; }
                json_extract_str_field(item, "name", fam_name);
                json_extract_str_field(item, "ns", fam_ns);
                if fam_name.len == 0 { continue; }
                var sf = SpecFamRow {
                    specs:   json_extract_i64_field(item, "specs"),
                    c_bytes: json_extract_i64_field(item, "c_bytes"),
                    ..
                };
                clutch::set_bounded(sf.name, fam_name[..]);
                clutch::set_bounded(sf.ns, fam_ns[..]);
                specs.push(sf);
            }
        }
    }
}

const PAD_U_I64: i32 = 0;
const PAD_DEC1:  i32 = 1;
const PAD_S_I64: i32 = 2;
const PAD_S_KB:  i32 = 3;
const PAD_S_MS:  i32 = 4;
const PAD_S_RSS: i32 = 5;

fn append_pad_val(out: u8[>..]&, cell: u8[>..]&, v: i64, kind: i32, width: i64) {
    cell.clear();
    if kind == PAD_U_I64 {
        clutch::append_i64(cell, v);
    } else if kind == PAD_DEC1 {
        format_dec1(v, cell);
    } else if kind == PAD_S_I64 {
        append_signed_i64(cell, v);
    } else if kind == PAD_S_KB {
        append_signed_kb(v, cell);
    } else if kind == PAD_S_MS {
        append_signed_ms(v, cell);
    } else {
        append_signed_rss_kb(v, cell);
    }
    append_pad_left(out, cell[..], width);
}

fn append_spec_section(
    out:     u8[>..]&,
    cell:    u8[>..]&,
    specs:   const SpecFamRow[:],
    top_n:   i64,
    fmt:     const u8[:],
    is_diff: bool,
) {
    let sf_cap = if top_n < 10 { top_n } else { 10 };
    let sf_lim = if sf_cap < specs.len { sf_cap } else { specs.len };
    if sf_lim == 0 { return; }

    let c_col = if is_diff { "c_delta" } else { "c_kb" };
    let w_sp: i64 = if is_diff { 8 } else { 7 };
    let w_cb: i64 = if is_diff { 12 } else { 9 };
    out.append(if is_diff { "\nSpecialization family deltas:\n" } else { "\nTop specialization families:\n" });
    if fmt == "md" {
        out.append("| family | namespace | specs | ");
        out.append(c_col);
        out.append(" |\n| :--- | :--- | ---: | ---: |\n");
    } else {
        append_pad_right(out, "family", 38);
        append_pad_right(out, "namespace", 18);
        append_pad_left(out, "specs", w_sp);
        append_pad_left(out, c_col, w_cb);
        out.push('\n');
    }
    for &sf in specs[..sf_lim] {
        if fmt == "md" {
            out.append("| ");
            out.append(sf.name[..]);
            out.append(" | ");
            out.append(sf.ns[..]);
            out.append(" | ");
            if is_diff {
                append_signed_i64(out, sf.specs);
                out.append(" | ");
                append_signed_kb(sf.c_bytes, out);
            } else {
                clutch::append_i64(out, sf.specs);
                out.append(" | ");
                clutch::append_i64(out, sf.c_bytes / 1024);
            }
            out.append(" |\n");
        } else {
            append_pad_right(out, sf.name[..], 38);
            append_pad_right(out, sf.ns[..], 18);
            append_pad_val(out, cell, sf.specs, if is_diff { PAD_S_I64 } else { PAD_U_I64 }, w_sp);
            append_pad_val(out, cell, if is_diff { sf.c_bytes } else { sf.c_bytes / 1024 }, if is_diff { PAD_S_KB } else { PAD_U_I64 }, w_cb);
            out.push('\n');
        }
    }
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

    var sum = BloatSummary { .. };
    var rows:  NsBloatRow[>..] = [];
    var specs: SpecFamRow[>..] = [];
    parse_bloat_report(report_json, sum, rows, specs);
    sort_ns_rows(rows, sort_by, false);

    var out: u8[>..] = [];
    out.append("clutch bloat summary: C ");
    format_dec1((sum.total_c * 10) / (1024 * 1024), out);
    append_json_i64(out, " MB | shards ", sum.hits + sum.misses);
    append_json_i64(out, " (", sum.hits);
    append_json_i64(out, " hits) | split ", sum.split_ms);
    append_json_i64(out, "ms | cc ", sum.wall_ms);
    append_json_i64(out, "ms | link ", sum.link_ms);
    append_json_i64(out, "ms | peak RSS ", sum.peak_rss / 1024);
    append_json_i64(out, " MB | .text ", sum.total_text / 1024);
    append_json_i64(out, " KB | .rodata ", sum.total_ro / 1024);
    out.append(" KB\n\n");

    if fmt == "md" {
        out.append("| namespace | shards | fns | c_mb | text_kb | rodata_kb | compile_s | peak_rss_mb | cache |\n| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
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

    let lim = if top_n < rows.len { top_n } else { rows.len };
    var num: u8[>..] = [];
    for &r in rows[..lim] {
        if fmt == "md" {
            out.append("| ");
            out.append(r.ns[..]);
            append_json_i64(out, " | ", r.shards);
            append_json_i64(out, " | ", r.fns);
            out.append(" | ");
            format_dec1((r.c_bytes * 10) / (1024 * 1024), out);
            append_json_i64(out, " | ", r.text_bytes / 1024);
            append_json_i64(out, " | ", r.rodata_bytes / 1024);
            out.append(" | ");
            format_dec1((r.compile_ms * 10) / 1000, out);
            append_json_i64(out, " | ", r.peak_rss_kb / 1024);
            append_json_i64(out, " | ", r.hits);
            append_json_i64(out, "/", r.shards);
            out.append(" |\n");
        } else {
            append_pad_right(out, r.ns[..], 22);
            append_pad_val(out, num, r.shards, PAD_U_I64, 7);
            append_pad_val(out, num, r.fns, PAD_U_I64, 7);
            append_pad_val(out, num, (r.c_bytes * 10) / (1024 * 1024), PAD_DEC1, 8);
            append_pad_val(out, num, r.text_bytes / 1024, PAD_U_I64, 9);
            append_pad_val(out, num, r.rodata_bytes / 1024, PAD_U_I64, 10);
            append_pad_val(out, num, (r.compile_ms * 10) / 1000, PAD_DEC1, 10);
            append_pad_val(out, num, r.peak_rss_kb / 1024, PAD_U_I64, 8);
            num.clear();
            clutch::append_i64(num, r.hits);
            num.push('/');
            clutch::append_i64(num, r.shards);
            append_pad_left(out, num[..], 8);
            out.push('\n');
        }
    }

    append_spec_section(out, num, specs[..], top_n, fmt, false);
    write_stdout(out[..]);
    return 0;
}

fn sum_row_shards(rows: const NsBloatRow[:]) -> i64 {
    var total: i64 = 0;
    for &r in rows {
        total += r.shards;
    }
    return total;
}

fn compute_bloat_diff(
    before_json: const u8[:],
    after_json:  const u8[:],
    sort_by:     const u8[:],
    d_sum:       BloatSummary&,
    d_shards:    i64&,
    d_rows:      NsBloatRow[>..]&,
    d_specs:     SpecFamRow[>..]&,
) {
    var b_sum = BloatSummary { .. };
    var a_sum = BloatSummary { .. };
    var b_rows:  NsBloatRow[>..] = [];
    var a_rows:  NsBloatRow[>..] = [];
    var b_specs: SpecFamRow[>..] = [];
    var a_specs: SpecFamRow[>..] = [];

    parse_bloat_report(before_json, b_sum, b_rows, b_specs);
    parse_bloat_report(after_json, a_sum, a_rows, a_specs);

    d_sum.total_c = a_sum.total_c - b_sum.total_c;
    d_sum.hits = a_sum.hits - b_sum.hits;
    d_sum.misses = a_sum.misses - b_sum.misses;
    d_sum.split_ms = a_sum.split_ms - b_sum.split_ms;
    d_sum.wall_ms = a_sum.wall_ms - b_sum.wall_ms;
    d_sum.link_ms = a_sum.link_ms - b_sum.link_ms;
    d_sum.peak_rss = a_sum.peak_rss - b_sum.peak_rss;
    d_sum.total_text = a_sum.total_text - b_sum.total_text;
    d_sum.total_ro = a_sum.total_ro - b_sum.total_ro;

    let b_sh = if b_sum.hits + b_sum.misses > 0 { b_sum.hits + b_sum.misses } else { sum_row_shards(b_rows[..]) };
    let a_sh = if a_sum.hits + a_sum.misses > 0 { a_sum.hits + a_sum.misses } else { sum_row_shards(a_rows[..]) };
    d_shards = a_sh - b_sh;

    d_rows.clear();
    for &ar in a_rows {
        var r = ar;
        for &br in b_rows {
            if br.ns[..] == r.ns[..] {
                r.shards -= br.shards;
                r.fns -= br.fns;
                r.c_bytes -= br.c_bytes;
                r.text_bytes -= br.text_bytes;
                r.rodata_bytes -= br.rodata_bytes;
                r.compile_ms -= br.compile_ms;
                r.peak_rss_kb -= br.peak_rss_kb;
                r.hits -= br.hits;
                break;
            }
        }
        d_rows.push(r);
    }
    for &br in b_rows {
        var found = false;
        for &ar in a_rows {
            if ar.ns[..] == br.ns[..] {
                found = true;
                break;
            }
        }
        if !found {
            var r = NsBloatRow {
                shards:       -br.shards,
                fns:          -br.fns,
                c_bytes:      -br.c_bytes,
                text_bytes:   -br.text_bytes,
                rodata_bytes: -br.rodata_bytes,
                compile_ms:   -br.compile_ms,
                peak_rss_kb:  -br.peak_rss_kb,
                hits:         -br.hits,
                ..
            };
            clutch::set_bounded(r.ns, br.ns[..]);
            d_rows.push(r);
        }
    }
    sort_ns_rows(d_rows, sort_by, true);

    d_specs.clear();
    for &asp in a_specs {
        var s = asp;
        for &bsp in b_specs {
            if bsp.name[..] == s.name[..] && bsp.ns[..] == s.ns[..] {
                s.specs -= bsp.specs;
                s.c_bytes -= bsp.c_bytes;
                break;
            }
        }
        d_specs.push(s);
    }
    for &bsp in b_specs {
        var found = false;
        for &asp in a_specs {
            if asp.name[..] == bsp.name[..] && asp.ns[..] == bsp.ns[..] {
                found = true;
                break;
            }
        }
        if !found {
            var s = SpecFamRow {
                specs:   -bsp.specs,
                c_bytes: -bsp.c_bytes,
                ..
            };
            clutch::set_bounded(s.name, bsp.name[..]);
            clutch::set_bounded(s.ns, bsp.ns[..]);
            d_specs.push(s);
        }
    }
    sort_spec_rows_abs(d_specs);
}

fn render_bloat_diff_json(
    d_sum:    const BloatSummary&,
    d_shards: i64,
    d_rows:   const NsBloatRow[:],
    d_specs:  const SpecFamRow[:],
    top_n:    i64,
) -> i32 {
    var out: u8[>..] = [];
    append_json_i64(out, "{\n  \"summary\": {\"total_c_bytes\":", d_sum.total_c);
    append_json_i64(out, ",\"shards\":", d_shards);
    append_json_i64(out, ",\"split_ms\":", d_sum.split_ms);
    append_json_i64(out, ",\"compile_wall_ms\":", d_sum.wall_ms);
    append_json_i64(out, ",\"link_ms\":", d_sum.link_ms);
    append_json_i64(out, ",\"peak_rss_kb\":", d_sum.peak_rss);
    append_json_i64(out, ",\"text_bytes\":", d_sum.total_text);
    append_json_i64(out, ",\"rodata_bytes\":", d_sum.total_ro);
    out.append("},\n  \"namespaces\": [\n");

    let lim = if top_n < d_rows.len { top_n } else { d_rows.len };
    for i in lim {
        guard i < d_rows.len else { break; }
        let r .= d_rows[i];
        out.append("    {\"ns\":\"");
        clutch::append_json_escaped(out, r.ns[..]);
        out.push('"');
        append_json_i64(out, ",\"shards\":", r.shards);
        append_json_i64(out, ",\"fns\":", r.fns);
        append_json_i64(out, ",\"c_bytes\":", r.c_bytes);
        append_json_i64(out, ",\"text_bytes\":", r.text_bytes);
        append_json_i64(out, ",\"rodata_bytes\":", r.rodata_bytes);
        append_json_i64(out, ",\"compile_ms\":", r.compile_ms);
        append_json_i64(out, ",\"peak_rss_kb\":", r.peak_rss_kb);
        out.append(if i + 1 < lim { "},\n" } else { "}\n" });
    }
    out.append("  ],\n  \"spec_families\": [\n");

    let sf_cap = if top_n < 10 { top_n } else { 10 };
    let sf_lim = if sf_cap < d_specs.len { sf_cap } else { d_specs.len };
    for i in sf_lim {
        guard i < d_specs.len else { break; }
        let s .= d_specs[i];
        out.append("    {\"name\":\"");
        clutch::append_json_escaped(out, s.name[..]);
        out.append("\",\"ns\":\"");
        clutch::append_json_escaped(out, s.ns[..]);
        out.push('"');
        append_json_i64(out, ",\"specs\":", s.specs);
        append_json_i64(out, ",\"c_bytes\":", s.c_bytes);
        out.append(if i + 1 < sf_lim { "},\n" } else { "}\n" });
    }
    out.append("  ]\n}\n");
    write_stdout(out[..]);
    return 0;
}

fn render_bloat_diff(
    before_json: const u8[:],
    after_json:  const u8[:],
    sort_by:     const u8[:],
    top_n:       i64,
    fmt:         const u8[:],
) -> i32 {
    var d_sum = BloatSummary { .. };
    var d_shards: i64             = 0;
    var d_rows:   NsBloatRow[>..] = [];
    var d_specs:  SpecFamRow[>..] = [];
    compute_bloat_diff(before_json, after_json, sort_by, d_sum, d_shards, d_rows, d_specs);

    if fmt == "json" {
        return render_bloat_diff_json(d_sum, d_shards, d_rows[..], d_specs[..], top_n);
    }

    var out: u8[>..] = [];
    out.append("clutch bloat diff: C ");
    append_signed_kb(d_sum.total_c, out);
    out.append(" | shards ");
    append_signed_i64(out, d_shards);
    out.append(" | split ");
    append_signed_ms(d_sum.split_ms, out);
    out.append(" | cc ");
    append_signed_ms(d_sum.wall_ms, out);
    out.append(" | link ");
    append_signed_ms(d_sum.link_ms, out);
    out.append(" | peak RSS ");
    append_signed_rss_kb(d_sum.peak_rss, out);
    out.append(" | .text ");
    append_signed_kb(d_sum.total_text, out);
    out.append(" | .rodata ");
    append_signed_kb(d_sum.total_ro, out);
    out.append("\n\n");

    if fmt == "md" {
        out.append("| namespace | shards | fns | c_delta | text_delta | rodata_delta | compile_delta | rss_delta |\n");
        out.append("| :--- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |\n");
    } else {
        append_pad_right(out, "namespace", 22);
        append_pad_left(out, "shards", 8);
        append_pad_left(out, "fns", 8);
        append_pad_left(out, "c_delta", 12);
        append_pad_left(out, "text_delta", 12);
        append_pad_left(out, "rodata_delta", 13);
        append_pad_left(out, "compile_ms", 12);
        append_pad_left(out, "rss_delta", 12);
        out.push('\n');
    }

    let lim = if top_n < d_rows.len { top_n } else { d_rows.len };
    var cell: u8[>..] = [];
    for &r in d_rows[..lim] {
        if fmt == "md" {
            out.append("| ");
            out.append(r.ns[..]);
            out.append(" | ");
            append_signed_i64(out, r.shards);
            out.append(" | ");
            append_signed_i64(out, r.fns);
            out.append(" | ");
            append_signed_kb(r.c_bytes, out);
            out.append(" | ");
            append_signed_kb(r.text_bytes, out);
            out.append(" | ");
            append_signed_kb(r.rodata_bytes, out);
            out.append(" | ");
            append_signed_ms(r.compile_ms, out);
            out.append(" | ");
            append_signed_rss_kb(r.peak_rss_kb, out);
            out.append(" |\n");
        } else {
            append_pad_right(out, r.ns[..], 22);
            append_pad_val(out, cell, r.shards, PAD_S_I64, 8);
            append_pad_val(out, cell, r.fns, PAD_S_I64, 8);
            append_pad_val(out, cell, r.c_bytes, PAD_S_KB, 12);
            append_pad_val(out, cell, r.text_bytes, PAD_S_KB, 12);
            append_pad_val(out, cell, r.rodata_bytes, PAD_S_KB, 13);
            append_pad_val(out, cell, r.compile_ms, PAD_S_MS, 12);
            append_pad_val(out, cell, r.peak_rss_kb, PAD_S_RSS, 12);
            out.push('\n');
        }
    }

    append_spec_section(out, cell, d_specs[..], top_n, fmt, true);
    write_stdout(out[..]);
    return 0;
}

fn bloat_prepare_c_env(
    req_cc_arg:    const u8[:],
    c_path:        const u8[:],
    cfg:           clutch::ClutchConfig&,
    tc:            ResolvedToolchain&,
    cache_root:    u8[>..]&,
    work_dir:      u8[>..]&,
    common_rt_out: u8[>..]&,
) -> bool {
    var goose_home: u8[>..] = [];
    default_goose_home(goose_home);
    var self_p: u8[>..] = [];
    let _ = clutch_sys::self_exe(self_p);

    let _ = clutch::load_config(".", cfg);
    clutch::apply_env_overrides(cfg);
    cfg.coalesce_kb = 0;

    let eff_cc = if req_cc_arg.len > 0 { req_cc_arg } else { clutch::cfg_cc(cfg) };
    var tc_err: u8[>..] = [];
    if !resolve_toolchain(eff_cc, goose_home[..], self_p[..], tc, tc_err) {
        write_stderr("clutch bloat --from-c: ");
        write_stderr(tc_err[..]);
        write_stderr("\n");
        return false;
    }

    default_cache_root(goose_home[..], clutch::cfg_cache_dir(cfg), cache_root);

    work_dir.clear();
    work_dir.append(goose_home[..]);
    work_dir.append("/clutch/sessions/bloat-");
    clutch::append_i64(work_dir, clutch_sys::pid());
    let _ = clutch_sys::mkdir_p(work_dir[..]);

    common_rt_out.clear();
    common_rt_out.append(work_dir[..]);
    common_rt_out.append("/clutch_common_rt.h");
    return true;
}

fn bloat_split_c(
    c_path:        const u8[:],
    cfg:           const clutch::ClutchConfig&,
    work_dir:      const u8[:],
    common_rt_out: const u8[:],
    emit_res:      clutch::EmitResult&,
    total_c:       i64&,
    split_ms:      i64&,
) -> bool {
    var src: u8[>..] = [];
    if !read_file(c_path, src) {
        write_stderr("clutch bloat --from-c: cannot read file\n");
        return false;
    }
    var parsed = clutch::ParsedC { .. };
    if !clutch::parse_goose_c(src[..], parsed) {
        write_stderr("clutch bloat --from-c: not a valid Goose C file\n");
        return false;
    }
    let t0 = clock_ns();
    var canon = clutch::CanonTable { .. };
    clutch::build_canon_table(src[..], parsed, canon);
    var spec_canon = clutch::SpecCanonTable { .. };
    clutch::build_spec_canon_table(src[..], parsed, canon, spec_canon);
    var tg = clutch::TypeGraph { .. };
    clutch::build_type_graph(src[..], parsed, tg);
    var plan = clutch::PartitionPlan { .. };
    clutch::build_partition_plan_canon(src[..], parsed, spec_canon, cfg, "", "", plan);

    let opts = clutch::EmitOptions {
        out_dir:             work_dir,
        header_include_rel:  "clutch_common_rt.h",
        common_rt_out_path:  common_rt_out,
        max_consts_shard_mb: cfg.max_shard_mb,
        emit_files:          true,
        ..
    };
    if !clutch::emit_split_project_with_spec(src[..], parsed, canon, spec_canon, tg, plan, opts, emit_res) {
        return false;
    }
    total_c = src.len;
    src.clear();
    split_ms = (clock_ns() - t0) / 1000000;
    return true;
}

fn bloat_compile_and_write_report(
    c_path:        const u8[:],
    rep_p:         const u8[:],
    tc:            const ResolvedToolchain&,
    cfg:           const clutch::ClutchConfig&,
    emit_res:      const clutch::EmitResult&,
    cache_root:    const u8[:],
    work_dir:      const u8[:],
    common_rt_out: const u8[:],
    total_c:       i64,
    split_ms:      i64,
    rep_out:       u8[>..]&,
) -> bool {
    var p_args = ParsedCCArgs { style: tc.style, .. };
    var comp_res = CompileRunResult { .. };
    var comp_err: u8[>..] = [];
    let ok = compile_shards_parallel(emit_res, tc, cfg, p_args, "", cache_root, work_dir, comp_res, comp_err);
    let _ = clutch_sys::remove_tree(work_dir);
    let _ = delete_file(common_rt_out);
    if !ok {
        write_stderr(comp_err[..]);
        return false;
    }
    write_last_build_report(rep_p, c_path, total_c, comp_res, 0, split_ms, emit_res.spec_families_json[..]);
    return read_file(rep_p, rep_out);
}

fn bloat_from_c_file(
    c_path:      const u8[:],
    req_cc_arg:  const u8[:],
    report_path: const u8[:],
    sort_by:     const u8[:],
    top_n:       i64,
    fmt:         const u8[:],
) -> i32 {
    var cfg = clutch::ClutchConfig { .. };
    var tc = ResolvedToolchain { .. };
    var cache_root:    u8[>..] = [];
    var work_dir:      u8[>..] = [];
    var common_rt_out: u8[>..] = [];
    if !bloat_prepare_c_env(req_cc_arg, c_path, cfg, tc, cache_root, work_dir, common_rt_out) {
        return 1;
    }

    var emit_res = clutch::EmitResult { .. };
    var total_c:  i64 = 0;
    var split_ms: i64 = 0;
    if !bloat_split_c(c_path, cfg, work_dir[..], common_rt_out[..], emit_res, total_c, split_ms) {
        let _ = clutch_sys::remove_tree(work_dir[..]);
        let _ = delete_file(common_rt_out[..]);
        return 1;
    }

    let rep_p = if report_path.len > 0 { report_path } else { ".clutch-last-build.json" };
    var rep: u8[>..] = [];
    if !bloat_compile_and_write_report(
        c_path, rep_p, tc, cfg, emit_res, cache_root[..],
        work_dir[..], common_rt_out[..], total_c, split_ms, rep,
    ) {
        return 1;
    }
    return render_bloat_report(rep[..], sort_by, top_n, fmt);
}

fn print_bloat_help() {
    write_stdout("usage: clutch bloat [options] [<file.goose> [build-opts...]]\n\nmodes:\n  <file.goose>                        Build and profile compile time, RSS, C size, and sections\n  --last                              Render the last saved build report (.clutch-last-build.json)\n  --from-c <file.c>                   Profile an existing standalone Goose C file\n  --diff <before.json> <after.json>   Compare two bloat JSON reports and show signed deltas\n\noptions:\n  --sort text|rodata|cbytes|time|rss|fns  Sort rows descending (by abs(delta) for --diff)\n  --top N                             Limit displayed rows (default: 20)\n  --table|--json|--md                 Output format (default: --table)\n  --report <path>                     Report JSON path (default: .clutch-last-build.json)\n  --cc <compiler>                     C compiler override (gcc, clang, cl, ...)\n  --profile <name>                    Build profile (forwarded to clutch build)\n  -O*                                 Optimization level (forwarded to clutch build)\n  -h, --help                          Show this help message\n");
}

fn read_diff_file(path: const u8[:], out: u8[>..]&) -> bool {
    if read_file(path, out) { return true; }
    write_stderr("clutch bloat --diff: cannot read file: ");
    write_stderr(path);
    write_stderr("\n");
    return false;
}

fn cmd_bloat_diff(
    before_path: const u8[:],
    after_path:  const u8[:],
    sort_by:     const u8[:],
    top_n:       i64,
    fmt:         const u8[:],
) -> i32 {
    var before_buf: u8[>..] = [];
    var after_buf:  u8[>..] = [];
    if !read_diff_file(before_path, before_buf) || !read_diff_file(after_path, after_buf) {
        return 1;
    }
    return render_bloat_diff(before_buf[..], after_buf[..], sort_by, top_n, fmt);
}

fn cmd_bloat_build_target(
    build_args:       const clutch::PathRef[:],
    build_args_arena: const clutch::PathOverflowArena&,
    report_path:      const u8[:],
) -> i32 {
    if build_args.len == 0 {
        write_stderr("usage: clutch bloat [--last | --from-c main.c | --diff <before.json> <after.json> | <file.goose> [build-opts...]] [--sort time|text|rodata|cbytes|rss|fns] [--top N] [--table|--json|--md]\n");
        return 2;
    }
    var has_out = false;
    var has_coal = false;
    for &ba in build_args {
        let v = clutch::path_ref_view(ba, build_args_arena);
        if v == "-o" { has_out = true; }
        if v == "--coalesce-kb" { has_coal = true; }
    }
    var tmp_out: u8[>..] = [];
    if !has_out {
        default_goose_home(tmp_out);
        tmp_out.append("/clutch/sessions");
        let _ = clutch_sys::mkdir_p(tmp_out[..]);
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
        fwd.push(report_path);
    }
    if tmp_out.len > 0 {
        fwd.push("-o");
        fwd.push(tmp_out[..]);
    }
    for &ba in build_args {
        fwd.push(clutch::path_ref_view(ba, build_args_arena));
    }
    let rc = cmd_build(fwd[..]);
    if tmp_out.len > 0 { let _ = delete_file(tmp_out[..]); }
    return rc;
}

fn cmd_bloat(args: const u8[:][:]) -> i32 {
    var sort_by: u8[..16] = ['t', 'e', 'x', 't'];
    var fmt:     u8[..16] = ['t', 'a', 'b', 'l', 'e'];
    var top_n:   i64      = 20;
    var use_last = false;
    var diff_b_idx: i64 = -1;
    var diff_a_idx: i64 = -1;
    var from_c_idx: i64 = -1;
    var req_cc_idx: i64 = -1;
    var rep_idx:    i64 = -1;
    var build_args_arena = clutch::PathOverflowArena { .. };
    var build_args: clutch::PathRef[>..] = [];

    let argc = args.len;
    var i: i64 = 0;
    while i < argc {
        let a = args[i];
        if a == "-h" || a == "--help" {
            print_bloat_help();
            return 0;
        } else if a == "--last" {
            use_last = true;
            i++;
        } else if a == "--diff" {
            if i + 2 >= args.len {
                write_stderr("clutch bloat --diff: expected <before.json> <after.json>\n");
                return 2;
            }
            diff_b_idx = i + 1;
            diff_a_idx = i + 2;
            i += 3;
        } else if a == "--from-c" && i + 1 < args.len {
            from_c_idx = i + 1;
            i += 2;
        } else if a == "--report" && i + 1 < args.len {
            rep_idx = i + 1;
            i += 2;
        } else if a == "--cc" && i + 1 < args.len {
            req_cc_idx = i + 1;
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

    if diff_b_idx >= 0 && diff_b_idx < args.len && diff_a_idx >= 0 && diff_a_idx < args.len {
        return cmd_bloat_diff(args[diff_b_idx], args[diff_a_idx], sort_by[..], top_n, fmt[..]);
    }
    let req_cc_arg:  const u8[:] = if req_cc_idx >= 0 && req_cc_idx < args.len { args[req_cc_idx] } else { "" };
    let report_path: const u8[:] = if rep_idx >= 0 && rep_idx < args.len { args[rep_idx] } else { "" };
    if from_c_idx >= 0 && from_c_idx < args.len {
        return bloat_from_c_file(args[from_c_idx], req_cc_arg, report_path, sort_by[..], top_n, fmt[..]);
    }

    let rep_p = if report_path.len > 0 { report_path } else { ".clutch-last-build.json" };
    if !use_last {
        let rc = cmd_bloat_build_target(build_args[..], build_args_arena, report_path);
        if rc != 0 { return rc; }
    }

    var rep: u8[>..] = [];
    if !read_file(rep_p, rep) {
        write_stderr("clutch bloat: report file not found (run `clutch build` first)\n");
        return 1;
    }
    return render_bloat_report(rep[..], sort_by[..], top_n, fmt[..]);
}
