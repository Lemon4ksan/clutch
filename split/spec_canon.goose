// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Content-hashed specialization function name canonicalizer.
namespace clutch;

import std;
import core.bytes;
import core.hash;
import .scanner;
import .canon;

struct SpecCanonEntry {
    orig_name:  Span     = Span { .. },
    fn_idx:     i64      = -1,
    base_stem:  Span     = Span { .. },
    pass1_hex:  u8[..16] = [],
    canon_name: u8[..80] = [],
    hash:       u64      = 0,
}

root struct SpecCanonTable {
    entries:       SpecCanonEntry[>..] = [],
    orig_buckets:  i64[>..]            = [],
    canon_buckets: i64[>..]            = [],
    orig_mask:     u64                 = 0,
    canon_mask:    u64                 = 0,
}

fn reset_spec_canon_table(out: SpecCanonTable&) {
    out.entries.clear();
    out.orig_buckets.clear();
    out.canon_buckets.clear();
    out.orig_mask = 0;
    out.canon_mask = 0;
}

// Returns true iff `s` ends with `_g` or `_g<digits>` with a non-empty prefix before `_g`.
fn ends_with_g_tag(s: const u8[:]) -> bool {
    var j = s.len;
    while j > 0 && is_ascii_digit(s[j - 1]) {
        j--;
    }
    return j > 2 && s[j - 1] == 'g' && s[j - 2] == '_';
}

// Extracts the specialization base stem length from `name`, or 0 if not eligible.
// Examples:
//   `contains_byte_g_182`       -> `contains_byte_g`
//   `wing_core_fnv1a_32_g9_1067` -> `wing_core_fnv1a_32_g9`
//   `parse_i32_dec_g`           -> `parse_i32_dec_g`
//   `c_helper_12`               -> 0 (not eligible)
fn extract_spec_base_stem_len(name: const u8[:]) -> i64 {
    var d_start = name.len;
    while d_start > 0 && is_ascii_digit(name[d_start - 1]) {
        d_start--;
    }
    if d_start < name.len && d_start >= 1 && name[d_start - 1] == '_' {
        let prefix = name[..d_start - 1];
        if ends_with_g_tag(prefix) {
            return prefix.len;
        }
    }
    if ends_with_g_tag(name) {
        return name.len;
    }
    return 0;
}

fn find_spec_canon_by_name(sc: const SpecCanonTable&, cname: const u8[:]) -> i64 {
    guard sc.canon_buckets.len > 0 else { return -1; }
    var slot = (fnv1a_64(cname) & sc.canon_mask) as i64;
    for _ in sc.canon_buckets.len {
        if slot < 0 || slot >= sc.canon_buckets.len { break; }
        let idx = sc.canon_buckets[slot];
        if idx < 0 || idx >= sc.entries.len { return -1; }
        if sc.entries[idx].canon_name[..] == cname { return idx; }
        slot = ((slot as u64 + 1) & sc.canon_mask) as i64;
    }
    return -1;
}

// O(1) lookup mapping an original static specialization function name to its
// `SpecCanonTable.entries` index, or `-1` if not canonicalized.
fn lookup_spec_canon(sc: const SpecCanonTable&, src: const u8[:], ident: const u8[:]) -> i64 {
    guard sc.orig_buckets.len > 0 && ident.len >= 3 else { return -1; }
    let h = fnv1a_64(ident);
    var slot = (h & sc.orig_mask) as i64;
    for _ in sc.orig_buckets.len {
        if slot < 0 || slot >= sc.orig_buckets.len { break; }
        let idx = sc.orig_buckets[slot];
        if idx < 0 || idx >= sc.entries.len { return -1; }
        let e .= sc.entries[idx];
        if e.hash == h && span_slice(src, e.orig_name) == ident { return idx; }
        slot = ((slot as u64 + 1) & sc.orig_mask) as i64;
    }
    return -1;
}

fn spec_canon_name(sc: const SpecCanonTable&, idx: i64) -> const u8[:] {
    guard idx >= 0 && idx < sc.entries.len else { return ""; }
    return sc.entries[idx].canon_name[..];
}

fn append_bounded_slice(dst: u8[..80]&, s: const u8[:]) {
    for b in s {
        if dst.len < 80 {
            dst.push(b);
        }
    }
}

fn append_bounded_dec(dst: u8[..80]&, val: i64) {
    var v = val;
    var tmp: u8[..24] = [];
    if v == 0 {
        tmp.push('0');
    } else {
        while v > 0 && tmp.len < 24 {
            tmp.push(('0' + (v % 10)) as u8);
            v /= 10;
        }
    }
    var i = tmp.len - 1;
    while i >= 0 {
        if dst.len < 80 {
            dst.push(tmp[i]);
        }
        i--;
    }
}

fn normalize_spec_fn_pass(
    src:    const u8[:],
    sp:     Span,
    canon:  const CanonTable&,
    sc:     const SpecCanonTable&,
    self_i: i64,
    pass2:  bool,
    out:    u8[>..]&,
) {
    guard self_i >= 0 && self_i < sc.entries.len else { return; }
    let stem = span_slice(src, sc.entries[self_i].base_stem);
    out.clear();
    out.append(if pass2 { "sc2|" } else { "sc1|" });
    out.append(stem);
    out.push('|');

    var pos = if sp.start < 0 { 0 } else if sp.start > src.len { src.len } else { sp.start };
    let lim = if sp.end < pos { pos } else if sp.end > src.len { src.len } else { sp.end };
    var last_copy = pos;
    while pos < lim {
        let id_sp = next_c_ident(src, pos, lim);
        if id_sp.end <= id_sp.start { break; }
        if is_member_access_ident(src, sp.start, id_sp.start) { continue; }
        let id = span_slice(src, id_sp);

        let id_s = id_sp.start;
        let ci = lookup_canon(canon, src, id);
        if ci >= 0 && ci < canon.entries.len {
            if last_copy >= 0 && last_copy < id_s && id_s <= src.len {
                out.append(src[last_copy..id_s]);
            }
            out.append(canon.entries[ci].canon_name[..]);
            last_copy = id_sp.end;
            continue;
        }

        let si = lookup_spec_canon(sc, src, id);
        if si >= 0 && si < sc.entries.len {
            if last_copy >= 0 && last_copy < id_s && id_s <= src.len {
                out.append(src[last_copy..id_s]);
            }
            if si == self_i {
                out.append("__SELF__");
            } else if pass2 {
                out.append(sc.entries[si].pass1_hex[..]);
            } else {
                out.append(span_slice(src, sc.entries[si].base_stem));
            }
            last_copy = id_sp.end;
            continue;
        }
    }
    if last_copy >= 0 && last_copy < lim && lim <= src.len {
        out.append(src[last_copy..lim]);
    }
}

// Builds a deterministic content-hashed canonical name table for static Goose
// specialization functions (`DECL_FN` ending in `_g`, `_g<digits>`, or `_g<digits>_<digits>`).
fn build_spec_canon_table(
    src:    const u8[:],
    parsed: const ParsedC&,
    canon:  const CanonTable&,
    out:    SpecCanonTable&,
) {
    reset_spec_canon_table(out);

    // Collect eligible static specialization candidates.
    for fi in parsed.fns.len {
        let f .= parsed.fns[fi];
        if f.kind != DECL_FN { continue; }
        let name = span_slice(src, f.name);
        if name.len == 0 || name == "main" || name == "main_g" || starts_with(name, "gs_") {
            continue;
        }
        let trimmed = trim_ascii(span_slice(src, f.span));
        if !starts_with(trimmed, "static ") { continue; }
        let stem_len = extract_spec_base_stem_len(name);
        if stem_len <= 0 { continue; }
        out.entries.push(SpecCanonEntry {
            orig_name: f.name,
            fn_idx:    fi,
            base_stem: Span { start: f.name.start, end: f.name.start + stem_len },
            hash:      fnv1a_64(name),
            ..
        });
    }

    guard out.entries.len > 0 else { return; }

    // Build O(1) lookup table keyed by original function name.
    let cap = pow2_cap(out.entries.len);
    for _ in cap {
        out.orig_buckets.push(-1);
        out.canon_buckets.push(-1);
    }
    out.orig_mask = (cap - 1) as u64;
    out.canon_mask = (cap - 1) as u64;
    for ei in out.entries.len {
        if lookup_spec_canon(out, src, span_slice(src, out.entries[ei].orig_name)) < 0 {
            insert_hash_bucket(out.orig_buckets, out.orig_mask, out.entries[ei].hash, ei);
        }
    }

    // Pass 1: hash each candidate with canon constants, __SELF__, and callee base stems.
    var norm: u8[>..] = [];
    for ei in out.entries.len {
        let fn_idx = out.entries[ei].fn_idx;
        if fn_idx < 0 || fn_idx >= parsed.fns.len { continue; }
        normalize_spec_fn_pass(src, parsed.fns[fn_idx].span, canon, out, ei, false, norm);
        out.entries[ei].pass1_hex.clear();
        sha256_hex16(norm[..], out.entries[ei].pass1_hex);
    }

    // Pass 2: re-hash using callee pass-1 hashes to disambiguate overloaded callees.
    for ei in out.entries.len {
        let fn_idx = out.entries[ei].fn_idx;
        if fn_idx < 0 || fn_idx >= parsed.fns.len { continue; }
        normalize_spec_fn_pass(src, parsed.fns[fn_idx].span, canon, out, ei, true, norm);
        var h2: u8[..16] = [];
        sha256_hex16(norm[..], h2);

        let stem = span_slice(src, out.entries[ei].base_stem);
        let stem_lim = if stem.len > 48 { 48 } else { stem.len };
        var base_cand: u8[..80] = [];
        append_bounded_slice(base_cand, stem[..stem_lim]);
        append_bounded_slice(base_cand, "_ks_");
        append_bounded_slice(base_cand, h2[..]);

        var cand: u8[..80] = [];
        set_bounded(cand, base_cand[..]);
        if find_spec_canon_by_name(out, cand[..]) >= 0 {
            var disamb: i64 = 1;
            while true {
                cand.clear();
                set_bounded(cand, base_cand[..]);
                append_bounded_slice(cand, "_");
                append_bounded_dec(cand, disamb);
                if find_spec_canon_by_name(out, cand[..]) < 0 { break; }
                disamb++;
            }
        }
        set_bounded(out.entries[ei].canon_name, cand[..]);
        insert_hash_bucket(out.canon_buckets, out.canon_mask, fnv1a_64(cand[..]), ei);
    }
}
