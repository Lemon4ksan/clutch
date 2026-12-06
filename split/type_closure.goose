// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Transitive `tdecls` type-dependency graph for minimal per-shard type emission.
namespace clutch;

import std;
import core.bytes;
import core.hash;
import .scanner;

struct TypeDefNode {
    name:      Span = Span { .. },
    hash:      u64  = 0,
    tdecl_idx: i64  = 0,
    next_same: i64  = -1,
}

struct TypeEdgeRange {
    edge_start: i64 = 0,
    edge_len: i64 = 0, }

root struct TypeGraph {
    tdecl_count:  i64                = 0,
    defs:         TypeDefNode[>..]   = [],
    name_buckets: i64[>..]           = [],
    name_mask:    u64                = 0,
    edge_ranges:  TypeEdgeRange[>..] = [],
    edges: i64[>..] = [], }

fn reset_type_graph(out: TypeGraph&) {
    out.tdecl_count = 0;
    out.defs.clear();
    out.name_buckets.clear();
    out.name_mask = 0;
    out.edge_ranges.clear();
    out.edges.clear();
}

fn is_c_type_keyword(id: const u8[:]) -> bool {
    return id == "typedef" || id == "struct" || id == "union" || id == "enum" ||
        id == "const" || id == "volatile" || id == "unsigned" || id == "signed" ||
        id == "void" || id == "char" || id == "short" || id == "int" || id == "long" ||
        id == "float" || id == "double" || id == "uint8_t" || id == "uint16_t" ||
        id == "uint32_t" || id == "uint64_t" || id == "int8_t" || id == "int16_t" ||
        id == "int32_t" || id == "int64_t" || id == "size_t" || id == "uintptr_t" ||
        id == "gs_i16" || id == "gs_i32" || id == "gs_i64" || id == "gs_u16" ||
        id == "gs_u32" || id == "gs_u64" || id == "gs_f32" || id == "gs_f64" ||
        id == "gs_stack";
}

fn tg_pow2(need: i64) -> i64 {
    var c: i64 = 32;
    while c < need * 2 {
        c *= 2;
    }
    return c;
}

fn tg_lookup_head(tg: const TypeGraph&, src: const u8[:], name: const u8[:]) -> i64 {
    guard tg.name_buckets.len > 0 && name.len > 0 else { return -1; }
    let h = fnv1a_64(name);
    var slot = (h & tg.name_mask) as i64;
    for _ in tg.name_buckets.len {
        let head = tg.name_buckets[slot];
        if head < 0 { return -1; }
        if tg.defs[head].hash == h && span_slice(src, tg.defs[head].name) == name {
            return head;
        }
        slot = ((slot as u64 + 1) & tg.name_mask) as i64;
    }
    return -1;
}

fn tg_rehash_buckets(tg: TypeGraph&, src: const u8[:], new_cap: i64) {
    tg.name_buckets.clear();
    for _ in new_cap { tg.name_buckets.push(-1); }
    tg.name_mask = (new_cap - 1) as u64;
    // Rebuild chains: insert all existing defs into fresh buckets.
    for i in tg.defs.len { tg.defs[i].next_same = -1; }
    for i in tg.defs.len {
        let h = tg.defs[i].hash;
        let nm = span_slice(src, tg.defs[i].name);
        var slot = (h & tg.name_mask) as i64;
        for _ in tg.name_buckets.len {
            let head = tg.name_buckets[slot];
            if head < 0 {
                tg.name_buckets[slot] = i;
                break;
            }
            if tg.defs[head].hash == h && span_slice(src, tg.defs[head].name) == nm {
                tg.defs[i].next_same = head;
                tg.name_buckets[slot] = i;
                break;
            }
            slot = ((slot as u64 + 1) & tg.name_mask) as i64;
        }
    }
}

fn tg_register_def(tg: TypeGraph&, src: const u8[:], name_sp: Span, tdecl_idx: i64) {
    let name = span_slice(src, name_sp);
    guard name.len > 0 && !is_c_type_keyword(name) else { return; }
    if tg.defs.len * 2 + 2 >= tg.name_buckets.len {
        let nc = max(64, tg.name_buckets.len * 2);
        tg_rehash_buckets(tg, src, nc);
    }
    let h = fnv1a_64(name);
    var slot = (h & tg.name_mask) as i64;
    for _ in tg.name_buckets.len {
        let head = tg.name_buckets[slot];
        if head < 0 {
            let ni = tg.defs.len;
            tg.defs.push(TypeDefNode { name: name_sp, hash: h, tdecl_idx: tdecl_idx, next_same: -1 });
            tg.name_buckets[slot] = ni;
            return;
        }
        if tg.defs[head].hash == h && span_slice(src, tg.defs[head].name) == name {
            // Avoid duplicate (name, tdecl_idx) registration.
            var cur = head;
            while cur >= 0 {
                if tg.defs[cur].tdecl_idx == tdecl_idx { return; }
                cur = tg.defs[cur].next_same;
            }
            let ni = tg.defs.len;
            tg.defs.push(TypeDefNode { name: name_sp, hash: h, tdecl_idx: tdecl_idx, next_same: head });
            tg.name_buckets[slot] = ni;
            return;
        }
        slot = ((slot as u64 + 1) & tg.name_mask) as i64;
    }
}

// Extracts defined type names from a top-level `tdecls` declaration (struct/union/enum tags,
// anonymous/named enum enumerator constants, and trailing typedef alias).
fn register_tdecl_names(tg: TypeGraph&, src: const u8[:], decl: const DeclItem&, tdecl_idx: i64) {
    if decl.name.end > decl.name.start {
        tg_register_def(tg, src, decl.name, tdecl_idx);
    }
    var pos: i64 = decl.span.start;
    let lim: i64 = decl.span.end;
    var brace: i64 = 0;
    var expect_tag = false;
    var is_enum = false;
    var want_enumerator = false;
    var last_top_id = Span { .. };
    while pos < lim {
        let c = src[pos];
        if c == '{' {
            brace++;
            expect_tag = false;
            if is_enum && brace == 1 {
                want_enumerator = true;
            }
            pos++;
            continue;
        }
        if c == '}' {
            if brace > 0 { brace--; }
            if brace == 0 {
                is_enum = false;
                want_enumerator = false;
            }
            expect_tag = false;
            pos++;
            continue;
        }
        if brace > 0 {
            if is_enum && brace == 1 {
                if c == ',' {
                    want_enumerator = true;
                    pos++;
                    continue;
                }
                if want_enumerator && is_c_ident_start(c) {
                    let id_sp = next_c_ident(src, pos, lim);
                    tg_register_def(tg, src, id_sp, tdecl_idx);
                    want_enumerator = false;
                    continue;
                }
            }
            pos++;
            continue;
        }
        if is_c_ident_start(c) {
            let id_sp = next_c_ident(src, pos, lim);
            let id = span_slice(src, id_sp);
            if expect_tag {
                tg_register_def(tg, src, id_sp, tdecl_idx);
                expect_tag = false;
            } else if id == "enum" {
                expect_tag = true;
                is_enum = true;
            } else if id == "struct" || id == "union" {
                expect_tag = true;
            } else if !is_c_type_keyword(id) {
                last_top_id = id_sp;
            }
            continue;
        }
        if c == ';' {
            if last_top_id.end > last_top_id.start {
                tg_register_def(tg, src, last_top_id, tdecl_idx);
            }
            break;
        }
        pos++;
    }
}

fn build_type_graph(src: const u8[:], parsed: const ParsedC&, out: TypeGraph&) {
    reset_type_graph(out);
    let n = parsed.tdecls.len;
    out.tdecl_count = n;
    if n == 0 { return; }

    let bcap = tg_pow2(n * 2 + 16);
    out.name_mask = (bcap - 1) as u64;
    for _ in bcap { out.name_buckets.push(-1); }

    // Pass 1: index all defined type names -> tdecl indices.
    for i in n {
        register_tdecl_names(out, src, parsed.tdecls[i], i);
    }

    // Pass 2: build directed edges from each tdecl to every referenced tdecl.
    var seen_stamp: i64[>..] = [];
    for _ in n { seen_stamp.push(-1); }

    for i in n {
        let estart = out.edges.len;
        var pos = parsed.tdecls[i].span.start;
        let lim = parsed.tdecls[i].span.end;
        while pos < lim {
            let id_sp = next_c_ident(src, pos, lim);
            if id_sp.end <= id_sp.start { break; }
            let id = span_slice(src, id_sp);
            if is_c_type_keyword(id) { continue; }
            var cur = tg_lookup_head(out, src, id);
            while cur >= 0 {
                let target = out.defs[cur].tdecl_idx;
                if target != i && seen_stamp[target] != i {
                    seen_stamp[target] = i;
                    out.edges.push(target);
                }
                cur = out.defs[cur].next_same;
            }
        }
        out.edge_ranges.push(TypeEdgeRange { edge_start: estart, edge_len: out.edges.len - estart });
    }
}

fn seed_type_name(
    tg:      const TypeGraph&,
    src:     const u8[:],
    name:    const u8[:],
    visited: u8[>..]&,
    queue:   i64[>..]&,
) {
    var cur = tg_lookup_head(tg, src, name);
    while cur >= 0 {
        let ti = tg.defs[cur].tdecl_idx;
        if ti >= 0 && ti < visited.len && visited[ti] == 0 {
            visited[ti] = 1;
            queue.push(ti);
        }
        cur = tg.defs[cur].next_same;
    }
}

// Computes the minimal transitive closure of `tdecls` indices required by `seed_ids`
// (always pinning `gs_rhdr`, `gs_rref`, `sl_u8` when present), returned sorted in
// original `tdecls` declaration order.
fn compute_type_closure(
    tg:          const TypeGraph&,
    src:         const u8[:],
    seed_ids:    const u8[:][:],
    out_indices: i64[>..]&,
) {
    out_indices.clear();
    let n = tg.tdecl_count;
    if n <= 0 { return; }

    var visited: u8[>..] = [];
    for _ in n { visited.push(0); }
    var queue: i64[>..] = [];

    // Always pin core runtime-ext types when present.
    seed_type_name(tg, src, "gs_rhdr", visited, queue);
    seed_type_name(tg, src, "gs_rref", visited, queue);
    seed_type_name(tg, src, "sl_u8", visited, queue);

    for i in seed_ids.len {
        seed_type_name(tg, src, seed_ids[i], visited, queue);
    }

    // BFS over `TypeGraph` using an `i64` cursor (Goose slice-provenance safe).
    var q_head: i64 = 0;
    while q_head < queue.len {
        let u = queue[q_head];
        q_head++;
        let rng .= tg.edge_ranges[u];
        for ei in rng.edge_start..rng.edge_start + rng.edge_len {
            let v = tg.edges[ei];
            if v >= 0 && v < n && visited[v] == 0 {
                visited[v] = 1;
                queue.push(v);
            }
        }
    }

    // Emit in original `tdecls` topological order.
    for i in n {
        if visited[i] != 0 {
            out_indices.push(i);
        }
    }
}

// Overload taking an index-based seed list (`u8[>..]` newline-separated identifiers) for zero-alloc streaming emitters.
fn compute_type_closure_blob(
    tg:          const TypeGraph&,
    src:         const u8[:],
    seed_blob:   const u8[:],
    out_indices: i64[>..]&,
) {
    out_indices.clear();
    let n = tg.tdecl_count;
    if n <= 0 { return; }

    var visited: u8[>..] = [];
    for _ in n { visited.push(0); }
    var queue: i64[>..] = [];

    seed_type_name(tg, src, "gs_rhdr", visited, queue);
    seed_type_name(tg, src, "gs_rref", visited, queue);
    seed_type_name(tg, src, "sl_u8", visited, queue);

    var rem = seed_blob;
    while rem.len > 0 {
        let id, rest = take_next_line(rem);
        rem = rest;
        if id.len > 0 {
            seed_type_name(tg, src, id, visited, queue);
        }
    }

    var q_head: i64 = 0;
    while q_head < queue.len {
        let u = queue[q_head];
        q_head++;
        let rng .= tg.edge_ranges[u];
        for ei in rng.edge_start..rng.edge_start + rng.edge_len {
            let v = tg.edges[ei];
            if v >= 0 && v < n && visited[v] == 0 {
                visited[v] = 1;
                queue.push(v);
            }
        }
    }

    for i in n {
        if visited[i] != 0 {
            out_indices.push(i);
        }
    }
}
