// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Content-hashed constant canonicalizer (pdata, gs_file*, gs_loc*) with cross-TU tagged structs.
namespace clutch;

import std;
import core.bytes;
import core.hash;
import .scanner;

struct CanonEntry {
    orig_name:           Span     = Span { .. },
    canon_name:          u8[..32] = [],
    kind:                i32      = 0,
    decl_span:           Span     = Span { .. },
    resolved_file_canon: u8[..32] = [],
    line_no:             i64      = 0,
    packed_struct:       bool     = false,
    byte_size:           i64      = 0,
}

struct OrigMapEntry {
    orig_name: Span = Span { .. },
    canon_idx: i64  = -1,
    hash:      u64  = 0,
}

root struct CanonTable {
    entries:       CanonEntry[>..]   = [],
    orig_map:      OrigMapEntry[>..] = [],
    orig_buckets:  i64[>..]          = [],
    canon_buckets: i64[>..]          = [],
    orig_mask:     u64               = 0,
    canon_mask: u64 = 0, }

fn reset_canon_table(out: CanonTable&) {
    out.entries.clear();
    out.orig_map.clear();
    out.orig_buckets.clear();
    out.canon_buckets.clear();
    out.orig_mask = 0;
    out.canon_mask = 0;
}

fn pow2_cap(need: i64) -> i64 {
    var c: i64 = 16;
    while c < need * 2 {
        c *= 2;
    }
    return c;
}

fn insert_hash_bucket(buckets: i64[>..]&, mask: u64, h: u64, val: i64) {
    var slot = (h & mask) as i64;
    for _ in buckets.len {
        if slot < 0 || slot >= buckets.len { return; }
        if buckets[slot] < 0 {
            buckets[slot] = val;
            return;
        }
        slot = ((slot as u64 + 1) & mask) as i64;
    }
}

fn find_canon_by_name(ct: const CanonTable&, cname: const u8[:]) -> i64 {
    guard ct.canon_buckets.len > 0 else { return -1; }
    var slot = (fnv1a_64(cname) & ct.canon_mask) as i64;
    for _ in ct.canon_buckets.len {
        if slot < 0 || slot >= ct.canon_buckets.len { break; }
        let idx = ct.canon_buckets[slot];
        if idx < 0 || idx >= ct.entries.len { return -1; }
        if ct.entries[idx].canon_name[..] == cname { return idx; }
        slot = ((slot as u64 + 1) & ct.canon_mask) as i64;
    }
    return -1;
}

// O(1) lookup mapping an original Goose constant identifier (`gs_str0`, `gs_file0`, `gs_loc0`)
// to its deduplicated `CanonTable.entries` index, or `-1` if not a canonicalized constant.
fn lookup_canon(ct: const CanonTable&, src: const u8[:], ident: const u8[:]) -> i64 {
    guard ct.orig_buckets.len > 0 && ident.len >= 4 else { return -1; }
    // Fast prefix reject: all Goose canonicalized constants start with `gs_`.
    guard ident[0] == 'g' && ident[1] == 's' && ident[2] == '_' else { return -1; }
    let h = fnv1a_64(ident);
    var slot = (h & ct.orig_mask) as i64;
    for _ in ct.orig_buckets.len {
        if slot < 0 || slot >= ct.orig_buckets.len { break; }
        let mi = ct.orig_buckets[slot];
        if mi < 0 || mi >= ct.orig_map.len { return -1; }
        let m .= ct.orig_map[mi];
        if m.hash == h && span_slice(src, m.orig_name) == ident {
            return m.canon_idx;
        }
        slot = ((slot as u64 + 1) & ct.orig_mask) as i64;
    }
    return -1;
}

fn upsert_canon_entry(out: CanonTable&, src: const u8[:], orig_sp: Span, cname: const u8[:], entry: CanonEntry) {
    var idx = find_canon_by_name(out, cname);
    if idx < 0 {
        idx = out.entries.len;
        var e = entry;
        set_bounded(e.canon_name, cname);
        out.entries.push(e);
        insert_hash_bucket(out.canon_buckets, out.canon_mask, fnv1a_64(cname), idx);
    }
    let name = span_slice(src, orig_sp);
    if lookup_canon(out, src, name) < 0 {
        let h = fnv1a_64(name);
        let map_idx = out.orig_map.len;
        out.orig_map.push(OrigMapEntry { orig_name: orig_sp, canon_idx: idx, hash: h });
        insert_hash_bucket(out.orig_buckets, out.orig_mask, h, map_idx);
    }
}

// Splits `static const <prefix><name><suffix> = <init>;` around `name` and `=`.
fn find_decl_eq_outside_str(s: const u8[:]) -> i64 {
    var in_s = false;
    var in_c = false;
    var esc = false;
    var brace: i64 = 0;
    for i in s.len {
        let c = s[i];
        if in_s {
            if esc { esc = false; }
            else if c == '\\' { esc = true; }
            else if c == '"' { in_s = false; }
            continue;
        }
        if in_c {
            if esc { esc = false; }
            else if c == '\\' { esc = true; }
            else if c == '\'' { in_c = false; }
            continue;
        }
        if c == '"' { in_s = true; continue; }
        if c == '\'' { in_c = true; continue; }
        if c == '{' { brace++; continue; }
        if c == '}' { if brace > 0 { brace--; } continue; }
        if c == '=' && brace == 0 { return i; }
    }
    return -1;
}

fn build_canon_table(src: const u8[:], parsed: const ParsedC&, out: CanonTable&) {
    reset_canon_table(out);

    var total_const_items: i64 = parsed.pdata.len;
    for &d in parsed.data_items {
        if d.kind == DECL_GS_FILE || d.kind == DECL_GS_LOC {
            total_const_items++;
        }
    }
    if total_const_items == 0 { return; }

    let cap = pow2_cap(total_const_items + 8);
    out.orig_mask = (cap - 1) as u64;
    out.canon_mask = (cap - 1) as u64;
    for _ in cap {
        out.orig_buckets.push(-1);
        out.canon_buckets.push(-1);
    }

    var hash_buf: u8[>..]  = [];
    var hex16:    u8[..16] = [];
    var cname:    u8[..32] = [];

    // Pass 1: pdata (`gs_str*`, `gs_blob*`, `gs_s*`).
    for &item in parsed.pdata {
        let full = span_slice(src, item.span);
        let eq = find_decl_eq_outside_str(full);
        let name_rel_s = item.name.start - item.span.start;
        let name_rel_e = item.name.end - item.span.start;
        guard eq > 0 && eq < full.len && name_rel_s >= 0 && name_rel_s <= name_rel_e && name_rel_e <= eq else {
            continue;
        }
        let lhs_before = trim_ascii(full[..name_rel_s]);
        let lhs_after = trim_ascii(full[name_rel_e..eq]);
        let rhs = trim_ascii(full[eq + 1..]);

        hash_buf.clear();
        hash_buf.append("kc|");
        hash_buf.append(lhs_before);
        hash_buf.push('|');
        hash_buf.append(lhs_after);
        hash_buf.push('|');
        hash_buf.append(rhs);
        hex16.clear();
        sha256_hex16(hash_buf[..], hex16);

        cname.clear();
        cname.append("gs_kc_");
        cname.append(hex16[..]);

        upsert_canon_entry(out, src, item.name, cname[..], CanonEntry {
            orig_name:     item.name,
            kind:          DECL_PDATA,
            decl_span:     item.span,
            packed_struct: index_of(lhs_before, "struct") >= 0 && index_of_byte(lhs_before, '{') >= 0,
            byte_size:     full.len,
            ..
        });
    }

    // Pass 2: DECL_GS_FILE (`static const char gs_fileN[] = "...";`).
    for &item in parsed.data_items {
        if item.kind != DECL_GS_FILE { continue; }
        let full = span_slice(src, item.span);
        let eq = find_decl_eq_outside_str(full);
        guard eq > 0 && eq < full.len else { continue; }
        let rhs = trim_ascii(full[eq + 1..]);

        hash_buf.clear();
        hash_buf.append("kf|");
        hash_buf.append(rhs);
        hex16.clear();
        sha256_hex16(hash_buf[..], hex16);

        cname.clear();
        cname.append("gs_kf_");
        cname.append(hex16[..]);

        upsert_canon_entry(out, src, item.name, cname[..], CanonEntry {
            orig_name: item.name,
            kind:      DECL_GS_FILE,
            decl_span: item.span,
            byte_size: full.len,
            ..
        });
    }

    // Pass 3: DECL_GS_LOC (`static const gs_loc gs_locN = { gs_fileM, L };`).
    for &item in parsed.data_items {
        if item.kind != DECL_GS_LOC { continue; }
        let full = span_slice(src, item.span);
        let lb = index_of_byte(full, '{');
        let rb = last_index_of_byte(full, '}');
        guard lb >= 0 && rb > lb && rb <= full.len else { continue; }
        let inner = trim_ascii(full[lb + 1..rb]);
        let comma = index_of_byte(inner, ',');
        guard comma > 0 && comma < inner.len else { continue; }
        let f_orig = trim_ascii(inner[..comma]);
        let line_n, ok_l = parse_i64(trim_ascii(inner[comma + 1..]));
        guard ok_l else { continue; }

        let f_idx = lookup_canon(out, src, f_orig);
        var f_canon: u8[..32] = [];
        if f_idx >= 0 && f_idx < out.entries.len {
            set_bounded(f_canon, out.entries[f_idx].canon_name[..]);
        } else {
            set_bounded(f_canon, f_orig);
        }

        hash_buf.clear();
        hash_buf.append("kl|");
        hash_buf.append(f_canon[..]);
        hash_buf.push(':');
        append_i64(hash_buf, line_n);
        hex16.clear();
        sha256_hex16(hash_buf[..], hex16);

        cname.clear();
        cname.append("gs_kl_");
        cname.append(hex16[..]);

        var loc_e = CanonEntry {
            orig_name: item.name,
            kind:      DECL_GS_LOC,
            decl_span: item.span,
            line_no:   line_n,
            byte_size: full.len,
            ..
        };
        set_bounded(loc_e.resolved_file_canon, f_canon[..]);
        upsert_canon_entry(out, src, item.name, cname[..], loc_e);
    }
}

fn emit_tagged_type_prefix(prefix: const u8[:], canon_name: const u8[:], is_packed_struct: bool, out: u8[>..]&) {
    var p = trim_ascii(prefix);
    if p.len >= 7 && starts_with(p, "static ") {
        p = trim_ascii(p[7..]);
    }
    if is_packed_struct {
        let st = index_of(p, "struct");
        let after = st + 6;
        if st >= 0 && after >= 0 && after <= p.len {
            out.append(p[..after]);
            out.push(' ');
            out.append(canon_name);
            out.append("_t");
            out.append(p[after..]);
            return;
        }
    }
    out.append(p);
}

// Emits `extern const ...` declaration for a canonicalized constant (tagging packed structs with `struct gs_kc_<hex>_t`).
fn emit_canon_extern_decl(src: const u8[:], e: const CanonEntry&, out: u8[>..]&) {
    if e.kind == DECL_GS_FILE {
        out.append("extern const char ");
        out.append(e.canon_name[..]);
        out.append("[];\n");
        return;
    }
    if e.kind == DECL_GS_LOC {
        out.append("extern const gs_loc ");
        out.append(e.canon_name[..]);
        out.append(";\n");
        return;
    }
    let full = span_slice(src, e.decl_span);
    let eq = find_decl_eq_outside_str(full);
    let ns = e.orig_name.start - e.decl_span.start;
    let ne = e.orig_name.end - e.decl_span.start;
    guard eq > 0 && eq < full.len && ns >= 0 && ns <= ne && ne <= eq else { return; }
    let lhs_before = full[..ns];
    let lhs_after = trim_ascii(full[ne..eq]);
    if e.packed_struct { out.append("#pragma pack(push, 1)\n"); }
    out.append("extern ");
    emit_tagged_type_prefix(lhs_before, e.canon_name[..], e.packed_struct, out);
    out.push(' ');
    out.append(e.canon_name[..]);
    out.append(lhs_after);
    out.append(";\n");
    if e.packed_struct { out.append("#pragma pack(pop)\n"); }
}

// Emits matching non-static definition for `gs_consts_*.c`.
fn emit_canon_def(src: const u8[:], e: const CanonEntry&, out: u8[>..]&) {
    if e.kind == DECL_GS_LOC {
        out.append("const gs_loc ");
        out.append(e.canon_name[..]);
        out.append(" = { ");
        out.append(e.resolved_file_canon[..]);
        out.append(", ");
        append_i64(out, e.line_no);
        out.append(" };\n");
        return;
    }
    let full = span_slice(src, e.decl_span);
    let eq = find_decl_eq_outside_str(full);
    let ns = e.orig_name.start - e.decl_span.start;
    let ne = e.orig_name.end - e.decl_span.start;
    guard eq > 0 && eq < full.len && ns >= 0 && ns <= ne && ne <= eq else { return; }
    let lhs_before = full[..ns];
    let lhs_after = trim_ascii(full[ne..eq]);
    let rhs = trim_ascii(full[eq + 1..]);
    if e.packed_struct { out.append("#pragma pack(push, 1)\n"); }
    emit_tagged_type_prefix(lhs_before, e.canon_name[..], e.packed_struct, out);
    out.push(' ');
    out.append(e.canon_name[..]);
    out.append(lhs_after);
    out.append(" = ");
    out.append(rhs);
    if rhs.len == 0 || rhs[rhs.len - 1] != ';' { out.push(';'); }
    out.push('\n');
    if e.packed_struct { out.append("#pragma pack(pop)\n"); }
}
