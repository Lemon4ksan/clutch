// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Injective Goose namespace extraction, sticky byte-budget sub-sharding, and tiny-ns coalescing.
namespace clutch;

import std;
import core.bytes;
import core.hash;
import core.config;
import .scanner;

const SHARD_CODE:    i32 = 1;
const SHARD_DATA:    i32 = 2;
const SHARD_CONSTS:  i32 = 3;
const SHARD_ENTRY:   i32 = 4;
const SHARD_RUNTIME: i32 = 5;

struct ShardPlan {
    name:             u8[..96] = [],
    ns:               u8[..64] = [],
    kind:             i32      = SHARD_CODE,
    fn_indices_start: i64      = 0,
    fn_indices_len:   i64      = 0,
    c_bytes: i64 = 0, }

struct LayoutEntry {
    ns: u8[..64] = [],
    buckets: i64 = 1, }

root struct PartitionPlan {
    shards:     ShardPlan[>..] = [],
    fn_indices: i64[>..]       = [],
    layout: LayoutEntry[>..] = [], }

fn reset_partition_plan(out: PartitionPlan&) {
    out.shards.clear();
    out.fn_indices.clear();
    out.layout.clear();
}

// Extracts Goose namespace from a mangled C function name (codegen_types.h:370-381).
// `ns::fn` -> `ns_fn_g<len>` (with optional `_<n>` uniqueness suffix).
fn extract_namespace(cname: const u8[:]) -> const u8[:] {
    if starts_with(cname, "gs_eq_") || starts_with(cname, "gs_sz_") || starts_with(cname, "gs_render_") {
        return "_gs_helpers";
    }
    // Strip optional trailing `_<digits>` uniqueness suffix.
    var stem = cname;
    let last_us = last_index_of_byte(stem, '_');
    if last_us > 0 && last_us + 1 < stem.len {
        var all_d = true;
        for i in last_us + 1..stem.len {
            if !is_ascii_digit(stem[i]) {
                all_d = false;
                break;
            }
        }
        if all_d {
            stem = stem[..last_us];
        }
    }
    // Locate trailing `_g<digits>`.
    let g_us = last_index_of_byte(stem, '_');
    if g_us > 0 && g_us + 2 < stem.len && stem[g_us + 1] == 'g' {
        let num_slice = stem[g_us + 2..];
        let n_u, ok = parse_u64_exact(num_slice);
        if ok && n_u > 0 && n_u < (g_us as u64) {
            let n = n_u as i64;
            if stem[n] == '_' {
                return stem[..n];
            }
        }
    }
    return "_root";
}

// Returns the canonical base function name before Goose's `_<n>` uniqueness suffix (for bloat grouping).
fn base_spec_name(cname: const u8[:]) -> const u8[:] {
    let last_us = last_index_of_byte(cname, '_');
    if last_us > 0 && last_us + 1 < cname.len {
        var all_d = true;
        for i in last_us + 1..cname.len {
            if !is_ascii_digit(cname[i]) {
                all_d = false;
                break;
            }
        }
        if all_d {
            return cname[..last_us];
        }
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

fn parse_prev_layout(json: const u8[:], out: LayoutEntry[>..]&) {
    out.clear();
    guard json.len > 0 else { return; }
    var rem = json;
    while rem.len > 0 {
        let line, rest = take_next_line(rem);
        rem = rest;
        let t = trim_ascii(line);
        let q1 = index_of_byte(t, '"');
        if q1 < 0 || q1 + 1 >= t.len { continue; }
        let q2_rel = index_of_byte(t[q1 + 1..], '"');
        if q2_rel <= 0 { continue; }
        let key = t[q1 + 1..q1 + 1 + q2_rel];
        let after_key = t[q1 + 2 + q2_rel..];
        let colon = index_of_byte(after_key, ':');
        if colon < 0 || colon + 1 >= after_key.len { continue; }
        var val = trim_ascii(after_key[colon + 1..]);
        if val.len > 0 && val[val.len - 1] == ',' {
            val = trim_ascii(val[..val.len - 1]);
        }
        let n, ok = parse_i64(val);
        if ok && n >= 1 {
            var e = LayoutEntry { buckets: next_pow2(n), .. };
            if set_bounded(e.ns, key) {
                out.push(e);
            }
        }
    }
}

fn find_prev_buckets(prev: const LayoutEntry[:], ns: const u8[:]) -> i64 {
    for &e in prev {
        if e.ns[..] == ns {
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
    ns:          u8[..64] = [],
    total_bytes: i64      = 0,
    fn_count:    i64      = 0,
    buckets:     i64      = 1,
    coalesce_slot: i64 = -1, }

fn find_or_add_ns_group(groups: NsGroup[>..]&, ns: const u8[:]) -> i64 {
    for i in groups.len {
        if groups[i].ns[..] == ns {
            return i;
        }
    }
    var g = NsGroup { .. };
    let lim = min(ns.len, g.ns.cap);
    g.ns.append(ns[..lim]);
    groups.push(g);
    return groups.len - 1;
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

fn build_partition_plan(
    src:              const u8[:],
    parsed:           const ParsedC&,
    cfg:              const ClutchConfig&,
    profile_name:     const u8[:],
    prev_layout_json: const u8[:],
    out:              PartitionPlan&,
) {
    reset_partition_plan(out);

    let max_shard_bytes = (if cfg.max_shard_mb > 0 { cfg.max_shard_mb } else { 4 }) * 1024 * 1024;
    let coalesce_bytes = (if cfg.coalesce_kb >= 0 { cfg.coalesce_kb } else { 64 }) * 1024;

    var prev: LayoutEntry[>..] = [];
    parse_prev_layout(prev_layout_json, prev);

    // First pass: group normal DECL_FN functions by namespace.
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
        let gi = find_or_add_ns_group(groups, ns);
        let sz = max(0, f.span.end - f.span.start);
        groups[gi].total_bytes += sz;
        groups[gi].fn_count++;
        fn_group.push(gi);
    }

    // Sort groups by namespace name for deterministic shard order.
    var g_order: i64[>..] = [];
    for i in groups.len { g_order.push(i); }
    var gap: i64 = g_order.len / 2;
    while gap > 0 {
        var i: i64 = gap;
        while i < g_order.len {
            let cur = g_order[i];
            var j: i64 = i;
            while j >= gap && slice_gt(groups[g_order[j - gap]].ns[..], groups[cur].ns[..]) {
                g_order[j] = g_order[j - gap];
                j -= gap;
            }
            g_order[j] = cur;
            i++;
        }
        gap /= 2;
    }

    // Decide bucket counts (sticky) and tiny-namespace coalescing.
    var small_bucket_bytes: i64[>..] = [];
    for oi in g_order.len {
        let gi = g_order[oi];
        let total = groups[gi].total_bytes;
        let pinned = has_explicit_ns_profile_rule(cfg, profile_name, groups[gi].ns[..]);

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
        let prev_k = find_prev_buckets(prev[..], groups[gi].ns[..]);
        if prev_k > 0 {
            let hi = (prev_k * max_shard_bytes * 3) / 2;
            let lo = if prev_k > 1 { ((prev_k / 2) * max_shard_bytes) / 2 } else { 0 };
            if total <= hi && total >= lo {
                k = prev_k;
            }
        }
        groups[gi].buckets = k;
        var le = LayoutEntry { buckets: k, .. };
        set_bounded(le.ns, groups[gi].ns[..]);
        out.layout.push(le);
    }

    // Map each normal function to its concrete code shard index.
    var shard_map_base: i64[>..] = [];
    for _ in groups.len { shard_map_base.push(-1); }

    for oi in g_order.len {
        let gi = g_order[oi];
        if groups[gi].coalesce_slot >= 0 { continue; }
        shard_map_base[gi] = out.shards.len;
        let k = groups[gi].buckets;
        for b in k {
            var sp = ShardPlan { kind: SHARD_CODE, .. };
            set_bounded(sp.ns, groups[gi].ns[..]);
            set_bounded(sp.name, groups[gi].ns[..]);
            if k > 1 {
                if sp.name.len + 3 <= sp.name.cap {
                    sp.name.push('_');
                    append_2digit(sp.name, b);
                }
            }
            out.shards.push(sp);
        }
    }

    let small_base_shard = out.shards.len;
    for si in small_bucket_bytes.len {
        var sp = ShardPlan { kind: SHARD_CODE, .. };
        set_bounded(sp.ns, "_small");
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
        let gi = fn_group[i];
        if gi < 0 {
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
                let cname = span_slice(src, parsed.fns[i].name);
                let h = fnv1a_64(cname);
                b = (h & ((k - 1) as u64)) as i64;
            }
            target = shard_map_base[gi] + b;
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
        let target = fn_target_shard[i];
        if target >= 0 {
            let p = write_pos[target];
            out.fn_indices[p] = i;
            write_pos[target] = p + 1;
        }
    }

    // Drop any empty buckets (can happen when hash misses a power-of-2 bucket on small fn count).
    var kept: ShardPlan[>..] = [];
    for &sp in out.shards {
        if sp.fn_indices_len > 0 {
            kept.push(sp);
        }
    }
    out.shards.clear();
    for &sp in kept { out.shards.push(sp); }
}

fn serialize_layout_json(plan: const PartitionPlan&, out: u8[>..]&) {
    out.clear();
    out.append("{\n");
    for i in plan.layout.len {
        out.append("  \"");
        append_json_escaped(out, plan.layout[i].ns[..]);
        out.append("\": ");
        append_i64(out, plan.layout[i].buckets);
        if i + 1 < plan.layout.len {
            out.push(',');
        }
        out.push('\n');
    }
    out.append("}\n");
}
