// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Injective Goose namespace extraction, sticky byte-budget sub-sharding, and tiny-ns coalescing.
namespace clutch;

import std;
import core.bytes;
import core.hash;
import core.path;
import core.config;
import .scanner;
import .spec_canon;

const SHARD_CODE:    i32 = 1;
const SHARD_DATA:    i32 = 2;
const SHARD_CONSTS:  i32 = 3;
const SHARD_ENTRY:   i32 = 4;
const SHARD_RUNTIME: i32 = 5;

struct ShardPlan {
    name:             u8[..96] = [],
    ns:               PathRef  = PathRef { .. },
    kind:             i32      = SHARD_CODE,
    fn_indices_start: i64      = 0,
    fn_indices_len:   i64      = 0,
    c_bytes:          i64      = 0,
}

struct LayoutEntry {
    ns:      PathRef = PathRef { .. },
    buckets: i64     = 1,
}

root struct PartitionPlan {
    ns_arena:   PathOverflowArena = PathOverflowArena { .. },
    shards:     ShardPlan[>..]    = [],
    fn_indices: i64[>..]          = [],
    layout:     LayoutEntry[>..]  = [],
}

fn reset_partition_plan(out: PartitionPlan&) {
    path_overflow_reset(out.ns_arena);
    out.shards.clear();
    out.fn_indices.clear();
    out.layout.clear();
}

checkfree fn shard_plan_ns(plan: const PartitionPlan&, sp: const ShardPlan&) -> const u8[:] {
    return path_ref_view(sp.ns, plan.ns_arena);
}

// Extracts Goose namespace from a mangled C function name (codegen_types.h:370-381).
// `ns::fn` -> `ns_fn_g<len>` (with optional `_er` early-return and `_<n>` uniqueness suffixes).
fn extract_namespace(cname: const u8[:]) -> const u8[:] {
    if starts_with(cname, "gs_eq_") || starts_with(cname, "gs_size_") ||
        starts_with(cname, "gs_sz_") || starts_with(cname, "gs_render_") {
        return "_gs_helpers";
    }
    // Strip optional trailing `_<digits>` uniqueness suffix.
    var stem = cname;
    let last_us = last_index_of_byte(stem, '_');
    let after_us = last_us + 1;
    if last_us > 0 && last_us < stem.len && after_us > 0 && after_us < stem.len &&
        is_all_ascii_digits(stem[after_us..]) {
        stem = stem[..last_us];
    }
    // Strip optional `_er` early-return suffix (e.g. `ns_fn_g5_er`).
    if stem.len > 3 && ends_with(stem, "_er") {
        stem = stem[..stem.len - 3];
    }
    // Locate trailing `_g<digits>`.
    let g_us = last_index_of_byte(stem, '_');
    let g_pos = g_us + 1;
    let d_pos = g_us + 2;
    if g_us > 0 && g_pos > 0 && g_pos < stem.len && d_pos > 0 && d_pos < stem.len && stem[g_pos] == 'g' {
        let n_u, ok = parse_u64_exact(stem[d_pos..]);
        if ok && n_u > 0 && n_u < (g_us as u64) {
            let n = n_u as i64;
            if n > 0 && n < stem.len && stem[n] == '_' {
                return stem[..n];
            }
        }
    }
    return "_root";
}

// Returns the canonical base function name before Goose's `_<n>` uniqueness suffix (for bloat grouping).
fn base_spec_name(cname: const u8[:]) -> const u8[:] {
    let last_us = last_index_of_byte(cname, '_');
    let after_us = last_us + 1;
    if last_us > 0 && last_us < cname.len && after_us > 0 && after_us < cname.len &&
        is_all_ascii_digits(cname[after_us..]) {
        return cname[..last_us];
    }
    return cname;
}

fn next_pow2(v: i64) -> i64 {
    if v <= 1 { return 1; }
    var p: i64 = 1;
    while p < v && p < 256 {
        p *= 2;
    }
    return p;
}

fn parse_prev_layout(json: const u8[:], arena: PathOverflowArena&, out: LayoutEntry[>..]&) {
    out.clear();
    guard json.len > 0 else { return; }
    var rem = json;
    while rem.len > 0 {
        let line, rest = take_next_line(rem);
        rem = rest;
        let t = trim_ascii(line);
        let q1 = index_of_byte(t, '"');
        let k_start = q1 + 1;
        if q1 < 0 || k_start < 0 || k_start >= t.len { continue; }
        let q2_rel = index_of_byte(t[k_start..], '"');
        let k_end = k_start + q2_rel;
        let after_pos = k_end + 1;
        if q2_rel <= 0 || k_end < k_start || k_end > t.len || after_pos < 0 || after_pos > t.len { continue; }
        let key = t[k_start..k_end];
        let after_key = t[after_pos..];
        let colon = index_of_byte(after_key, ':');
        let v_start = colon + 1;
        if colon < 0 || v_start < 0 || v_start >= after_key.len { continue; }
        var val = trim_ascii(after_key[v_start..]);
        if val.len > 0 && val[val.len - 1] == ',' {
            val = trim_ascii(val[..val.len - 1]);
        }
        let n, ok = parse_i64(val);
        if ok && n >= 1 {
            var e = LayoutEntry { buckets: next_pow2(n), .. };
            if path_ref_set(e.ns, arena, key) {
                out.push(e);
            }
        }
    }
}

fn find_prev_buckets(prev: const LayoutEntry[:], arena: const PathOverflowArena&, ns: const u8[:]) -> i64 {
    for &e in prev {
        if path_ref_view(e.ns, arena) == ns {
            return e.buckets;
        }
    }
    return 0;
}

fn has_explicit_ns_profile_rule(cfg: const ClutchConfig&, profile_name: const u8[:], ns: const u8[:]) -> bool {
    guard profile_name.len > 0 else { return false; }
    for &r in cfg.rules {
        if r.profile[..] != profile_name { continue; }
        if r.ns_glob[..] == "*" { continue; }
        if glob_match(r.ns_glob[..], ns) {
            return true;
        }
    }
    return false;
}

struct NsGroup {
    ns:            PathRef = PathRef { .. },
    total_bytes:   i64     = 0,
    fn_count:      i64     = 0,
    buckets:       i64     = 1,
    coalesce_slot: i64     = -1,
}

fn find_or_add_ns_group(groups: NsGroup[>..]&, arena: PathOverflowArena&, ns: const u8[:]) -> i64 {
    for i in groups.len {
        if path_ref_view(groups[i].ns, arena) == ns {
            return i;
        }
    }
    var g = NsGroup { .. };
    let _ = path_ref_set(g.ns, arena, ns);
    groups.push(g);
    return groups.len - 1;
}

fn format_shard_filename_stem(ns: const u8[:], bucket: i64, multi: bool, out: u8[..96]&) {
    out.clear();
    if ns.len <= 84 {
        out.append(ns);
    } else {
        out.append(ns[..64]);
        out.push('_');
        let h = fnv1a_64(ns);
        var shift: i64 = 60;
        while shift >= 0 {
            out.push(hex_nibble(((h >> (shift as u64)) & 0xF) as! u8));
            shift -= 4;
        }
    }
    if multi {
        out.push('_');
        append_2digit(out, bucket);
    }
}

fn append_2digit(out: u8[..96]&, v: i64) {
    if v < 10 {
        out.push('0');
        out.push(('0' + (v as! u8)));
    } else {
        var tmp: u8[..16] = [];
        append_i64(tmp, v);
        out.append(tmp[..]);
    }
}

fn merge_prev_layout_entries(
    prev:       const LayoutEntry[:],
    prev_arena: const PathOverflowArena&,
    out:        PartitionPlan&,
) {
    for &pe in prev {
        let p_ns = path_ref_view(pe.ns, prev_arena);
        var found: i64 = -1;
        for i in out.layout.len {
            if path_ref_view(out.layout[i].ns, out.ns_arena) == p_ns {
                found = i;
                break;
            }
        }
        if found >= 0 && found < out.layout.len {
            if pe.buckets > out.layout[found].buckets {
                out.layout[found].buckets = pe.buckets;
            }
        } else {
            var le = LayoutEntry { buckets: pe.buckets, .. };
            if path_ref_set(le.ns, out.ns_arena, p_ns) {
                out.layout.push(le);
            }
        }
    }
}

fn bucket_hash_name(src: const u8[:], spec_canon: const SpecCanonTable&, orig_sp: Span) -> const u8[:] {
    let orig = span_slice(src, orig_sp);
    let sci = lookup_spec_canon(spec_canon, src, orig);
    if sci >= 0 {
        return spec_canon_name(spec_canon, sci);
    }
    return orig;
}

fn build_partition_plan_canon(
    src:              const u8[:],
    parsed:           const ParsedC&,
    spec_canon:       const SpecCanonTable&,
    cfg:              const ClutchConfig&,
    profile_name:     const u8[:],
    prev_layout_json: const u8[:],
    out:              PartitionPlan&,
) {
    reset_partition_plan(out);

    let max_shard_bytes = if cfg.max_shard_kb > 0 {
        cfg.max_shard_kb * 1024
    } else {
        (if cfg.max_shard_mb > 0 { cfg.max_shard_mb } else { 4 }) * 1024 * 1024
    };
    let coalesce_bytes = (if cfg.coalesce_kb >= 0 { cfg.coalesce_kb } else { 64 }) * 1024;

    var prev_arena = PathOverflowArena { .. };
    var prev: LayoutEntry[>..] = [];
    parse_prev_layout(prev_layout_json, prev_arena, prev);

    // First pass: group normal DECL_FN functions by untruncated namespace.
    var groups:   NsGroup[>..] = [];
    var fn_group: i64[>..]     = [];
    for i in parsed.fns.len {
        let f .= parsed.fns[i];
        if f.kind != DECL_FN {
            fn_group.push(-1);
            continue;
        }
        let cname = span_slice(src, f.name);
        let ns = extract_namespace(cname);
        let gi = find_or_add_ns_group(groups, out.ns_arena, ns);
        if gi < 0 || gi >= groups.len {
            fn_group.push(-1);
            continue;
        }
        groups[gi].total_bytes += max(0, f.span.end - f.span.start);
        groups[gi].fn_count++;
        fn_group.push(gi);
    }

    // Sort groups by namespace name for deterministic shard order.
    var g_order: i64[>..] = [];
    for i in groups.len { g_order.push(i); }
    let gn = g_order.len;
    var gap: i64 = gn / 2;
    while gap > 0 {
        for i in gap..gn {
            let cur = g_order[i];
            if cur < 0 || cur >= groups.len {
                continue;
            }
            let cur_ns = path_ref_view(groups[cur].ns, out.ns_arena);
            var j: i64 = i;
            let lim = g_order.len;
            while j >= gap && j < lim {
                let jg = j - gap;
                if jg < 0 || jg >= g_order.len { break; }
                let prev_g = g_order[jg];
                if prev_g < 0 || prev_g >= groups.len { break; }
                if !slice_gt(path_ref_view(groups[prev_g].ns, out.ns_arena), cur_ns) { break; }
                g_order[j] = prev_g;
                j = jg;
            }
            if j >= 0 && j < g_order.len { g_order[j] = cur; }
        }
        gap /= 2;
    }

    // Decide bucket counts (sticky) and tiny-namespace coalescing.
    var small_bucket_bytes: i64[>..] = [];
    for oi in g_order.len {
        let gi = g_order[oi];
        if gi < 0 || gi >= groups.len { continue; }
        let total = groups[gi].total_bytes;
        let ns_v = path_ref_view(groups[gi].ns, out.ns_arena);
        // Never coalesce `_root` (entry file / test main) into `_small`: it changes per edit/test
        // and would otherwise invalidate shared small library namespaces across builds and `goose-lit` tests.
        let pinned = ns_v == "_root" || has_explicit_ns_profile_rule(cfg, profile_name, ns_v);

        if !pinned && coalesce_bytes > 0 && total < coalesce_bytes {
            // Pack into a `_small_NN` shard (up to 2 MB each).
            var placed: i64 = -1;
            let small_cap = min(max_shard_bytes, 2 * 1024 * 1024);
            for si in small_bucket_bytes.len {
                if small_bucket_bytes[si] + total <= small_cap {
                    placed = si;
                    small_bucket_bytes[si] += total;
                    break;
                }
            }
            if placed < 0 {
                placed = small_bucket_bytes.len;
                small_bucket_bytes.push(total);
            }
            groups[gi].coalesce_slot = placed;
            groups[gi].buckets = 1;
            continue;
        }

        var k: i64 = 1;
        if total > max_shard_bytes {
            let need = (total + max_shard_bytes - 1) / max_shard_bytes;
            k = next_pow2(need);
        }
        let prev_k = find_prev_buckets(prev[..], prev_arena, ns_v);
        if prev_k > 0 {
            let hi = (prev_k * max_shard_bytes * 3) / 2;
            let lo = if prev_k > 1 { ((prev_k / 2) * max_shard_bytes) / 2 } else { 0 };
            if total <= hi && total >= lo {
                k = prev_k;
            }
        }
        groups[gi].buckets = k;
        var le = LayoutEntry { ns: groups[gi].ns, buckets: k };
        out.layout.push(le);
    }

    // Map each normal function to its concrete code shard index.
    var shard_map_base: i64[>..] = [];
    for _ in groups.len { shard_map_base.push(-1); }

    for oi in g_order.len {
        let gi = g_order[oi];
        if gi < 0 || gi >= groups.len || gi >= shard_map_base.len { continue; }
        if groups[gi].coalesce_slot >= 0 { continue; }
        shard_map_base[gi] = out.shards.len;
        let k = groups[gi].buckets;
        let ns_v = path_ref_view(groups[gi].ns, out.ns_arena);
        for b in k {
            var sp = ShardPlan { ns: groups[gi].ns, kind: SHARD_CODE, .. };
            format_shard_filename_stem(ns_v, b, k > 1, sp.name);
            out.shards.push(sp);
        }
    }

    let small_base_shard = out.shards.len;
    for si in small_bucket_bytes.len {
        var sp = ShardPlan { kind: SHARD_CODE, .. };
        let _ = path_ref_set(sp.ns, out.ns_arena, "_small");
        set_bounded(sp.name, "_small_");
        append_2digit(sp.name, si);
        out.shards.push(sp);
    }

    // Count functions per shard and pack `out.fn_indices` contiguously.
    let n_code_shards = out.shards.len;
    var fn_target_shard: i64[>..] = [];
    var counts:          i64[>..] = [];
    for _ in n_code_shards { counts.push(0); }

    for i in parsed.fns.len {
        if i >= fn_group.len { break; }
        let gi = fn_group[i];
        if gi < 0 || gi >= groups.len || gi >= shard_map_base.len {
            fn_target_shard.push(-1);
            continue;
        }
        var target: i64 = 0;
        if groups[gi].coalesce_slot >= 0 {
            target = small_base_shard + groups[gi].coalesce_slot;
        } else {
            let k = groups[gi].buckets;
            var b: i64 = 0;
            if k > 1 {
                b = (fnv1a_64(bucket_hash_name(src, spec_canon, parsed.fns[i].name)) & ((k - 1) as u64)) as i64;
            }
            target = shard_map_base[gi] + b;
        }
        if target < 0 || target >= counts.len || target >= out.shards.len {
            fn_target_shard.push(-1);
            continue;
        }
        fn_target_shard.push(target);
        counts[target]++;
        out.shards[target].c_bytes += max(0, parsed.fns[i].span.end - parsed.fns[i].span.start);
    }

    var cursor:    i64      = 0;
    var write_pos: i64[>..] = [];
    for s in n_code_shards {
        out.shards[s].fn_indices_start = cursor;
        out.shards[s].fn_indices_len = counts[s];
        write_pos.push(cursor);
        cursor += counts[s];
    }
    for _ in cursor { out.fn_indices.push(0); }
    for i in parsed.fns.len {
        if i >= fn_target_shard.len { break; }
        let target = fn_target_shard[i];
        if target >= 0 && target < write_pos.len {
            let p = write_pos[target];
            if p >= 0 && p < out.fn_indices.len {
                out.fn_indices[p] = i;
                write_pos[target] = p + 1;
            }
        }
    }

    // Drop any empty buckets in-place (can happen when hash misses a power-of-2 bucket on small fn count).
    var w: i64 = 0;
    for r in out.shards.len {
        if out.shards[r].fn_indices_len > 0 {
            if w != r && w < out.shards.len { out.shards[w] = out.shards[r]; }
            w++;
        }
    }
    while out.shards.len > w { out.shards.pop(); }
    merge_prev_layout_entries(prev[..], prev_arena, out);
}

fn build_partition_plan(
    src:              const u8[:],
    parsed:           const ParsedC&,
    cfg:              const ClutchConfig&,
    profile_name:     const u8[:],
    prev_layout_json: const u8[:],
    out:              PartitionPlan&,
) {
    var empty_sc = SpecCanonTable { .. };
    build_partition_plan_canon(src, parsed, empty_sc, cfg, profile_name, prev_layout_json, out);
}

fn serialize_layout_json(plan: const PartitionPlan&, out: u8[>..]&) {
    out.clear();
    out.append("{\n");
    for i in plan.layout.len {
        out.append("  \"");
        append_json_escaped(out, path_ref_view(plan.layout[i].ns, plan.ns_arena));
        out.append("\": ");
        append_i64(out, plan.layout[i].buckets);
        if i + 1 < plan.layout.len {
            out.push(',');
        }
        out.push('\n');
    }
    out.append("}\n");
}
