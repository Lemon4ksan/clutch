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
    tdecl_spans:  Span[>..]          = [],
    defs:         TypeDefNode[>..]   = [],
    name_buckets: i64[>..]           = [],
    name_mask:    u64                = 0,
    edge_ranges:  TypeEdgeRange[>..] = [],
    edges: i64[>..] = [], }

fn reset_type_graph(out: TypeGraph&) {
    out.tdecl_count = 0;
    out.tdecl_spans.clear();
    out.defs.clear();
    out.name_buckets.clear();
    out.name_mask = 0;
    out.edge_ranges.clear();
    out.edges.clear();
}

fn is_c_type_keyword(id: const u8[:]) -> bool {
    return id == "typedef" || id == "struct" || id == "union" || id == "enum" ||
        id == "const" || id == "volatile" || id == "unsigned" || id == "signed" ||
        id == "restrict" || id == "__restrict" || id == "inline" || id == "static" || id == "extern" ||
        id == "void" || id == "char" || id == "short" || id == "int" || id == "long" ||
        id == "float" || id == "double" || id == "bool" || id == "_Bool" ||
        id == "uint8_t" || id == "uint16_t" || id == "uint32_t" || id == "uint64_t" ||
        id == "int8_t" || id == "int16_t" || id == "int32_t" || id == "int64_t" ||
        id == "size_t" || id == "uintptr_t" || id == "intptr_t" || id == "ptrdiff_t" ||
        id == "gs_i16" || id == "gs_i32" || id == "gs_i64" || id == "gs_u16" ||
        id == "gs_u32" || id == "gs_u64" || id == "gs_f32" || id == "gs_f64" ||
        id == "gs_stack" ||
        id == "GS_ALIGN1" || id == "GS_PACKED" || id == "GS_INLINE" ||
        id == "GS_NOINLINE" || id == "GS_TLS" || id == "GS_NORETURN";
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
        if slot < 0 || slot >= tg.name_buckets.len { return -1; }
        let head = tg.name_buckets[slot];
        if head < 0 || head >= tg.defs.len { return -1; }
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
            if slot < 0 || slot >= tg.name_buckets.len { break; }
            let head = tg.name_buckets[slot];
            if head < 0 {
                tg.name_buckets[slot] = i;
                break;
            }
            if head >= tg.defs.len { break; }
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
        if slot < 0 || slot >= tg.name_buckets.len { return; }
        let head = tg.name_buckets[slot];
        if head < 0 {
            let ni = tg.defs.len;
            tg.defs.push(TypeDefNode { name: name_sp, hash: h, tdecl_idx: tdecl_idx, next_same: -1 });
            tg.name_buckets[slot] = ni;
            return;
        }
        if head >= tg.defs.len { return; }
        if tg.defs[head].hash == h && span_slice(src, tg.defs[head].name) == name {
            // Avoid duplicate (name, tdecl_idx) registration.
            var cur = head;
            while cur >= 0 && cur < tg.defs.len {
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
    var pos: i64 = max(0, decl.span.start);
    let lim: i64 = min(decl.span.end, src.len);
    var brace: i64 = 0;
    var expect_tag = false;
    var is_enum = false;
    var want_enumerator = false;
    var last_top_id = Span { .. };
    while pos >= 0 && pos < lim && pos < src.len {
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
    var ti: i64 = 0;
    for &d in parsed.tdecls {
        out.tdecl_spans.push(d.span);
        register_tdecl_names(out, src, d, ti);
        ti++;
    }

    // Pass 2: build directed edges from each tdecl to every referenced tdecl.
    var seen_stamp: i64[>..] = [];
    for _ in n { seen_stamp.push(-1); }

    for i in parsed.tdecls.len {
        let estart = out.edges.len;
        var pos = parsed.tdecls[i].span.start;
        let lim = parsed.tdecls[i].span.end;
        while pos < lim {
            let id_sp = next_c_ident(src, pos, lim);
            if id_sp.end <= id_sp.start { break; }
            let id = span_slice(src, id_sp);
            if is_c_type_keyword(id) { continue; }
            var cur = tg_lookup_head(out, src, id);
            while cur >= 0 && cur < out.defs.len {
                let target = out.defs[cur].tdecl_idx;
                if target >= 0 && target < seen_stamp.len && target != i && seen_stamp[target] != i {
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
    while cur >= 0 && cur < tg.defs.len {
        let ti = tg.defs[cur].tdecl_idx;
        if ti >= 0 && ti < visited.len && visited[ti] == 0 {
            visited[ti] = 1;
            queue.push(ti);
        }
        cur = tg.defs[cur].next_same;
    }
}

fn heap_node_lt(orig_id: const i64[:], tg: const TypeGraph&, src: const u8[:], a: i64, b: i64) -> bool {
    guard a >= 0 && a < orig_id.len && b >= 0 && b < orig_id.len else { return a < b; }
    let ia = orig_id[a];
    let ib = orig_id[b];
    guard ia >= 0 && ia < tg.tdecl_spans.len && ib >= 0 && ib < tg.tdecl_spans.len else { return ia < ib; }
    let sa = span_slice(src, tg.tdecl_spans[ia]);
    let sb = span_slice(src, tg.tdecl_spans[ib]);
    if slice_gt(sb, sa) { return true; }
    if slice_gt(sa, sb) { return false; }
    return ia < ib;
}

fn heap_push_tdecl(
    heap:    i64[>..]&,
    orig_id: const i64[:],
    tg:      const TypeGraph&,
    src:     const u8[:],
    node:    i64,
) {
    heap.push(node);
    var cur = heap.len - 1;
    while cur > 0 && cur < heap.len {
        let par = (cur - 1) / 2;
        if par < 0 || par >= heap.len { break; }
        if heap_node_lt(orig_id, tg, src, heap[cur], heap[par]) {
            let tmp = heap[cur];
            heap[cur] = heap[par];
            heap[par] = tmp;
            cur = par;
        } else {
            break;
        }
    }
}

fn heap_pop_tdecl(
    heap:    i64[>..]&,
    orig_id: const i64[:],
    tg:      const TypeGraph&,
    src:     const u8[:],
) -> i64 {
    guard heap.len > 0 else { return -1; }
    let top = heap[0];
    let last = heap[heap.len - 1];
    heap.pop();
    if heap.len > 0 {
        heap[0] = last;
        var cur: i64 = 0;
        while cur >= 0 && cur < heap.len {
            let l = cur * 2 + 1;
            if l < 0 || l >= heap.len { break; }
            let r = l + 1;
            var best = l;
            if r < heap.len && heap_node_lt(orig_id, tg, src, heap[r], heap[l]) {
                best = r;
            }
            if heap_node_lt(orig_id, tg, src, heap[best], heap[cur]) {
                let tmp = heap[cur];
                heap[cur] = heap[best];
                heap[best] = tmp;
                cur = best;
            } else {
                break;
            }
        }
    }
    return top;
}

// Emits visited tdecls in deterministic lexicographical topological order so
// independent types hash identically regardless of Goose's per-target discovery order.
fn topo_sort_visited_tdecls_lex(
    tg:          const TypeGraph&,
    src:         const u8[:],
    visited:     const u8[:],
    out_indices: i64[>..]&,
) {
    let n = min(tg.tdecl_count, visited.len);
    var local_id: i64[>..] = [];
    var orig_id:  i64[>..] = [];
    for i in n {
        if visited[i] != 0 {
            local_id.push(orig_id.len);
            orig_id.push(i);
        } else {
            local_id.push(-1);
        }
    }
    let m = orig_id.len;
    if m == 0 { return; }

    var in_deg:  i64[>..] = [];
    var rev_off: i64[>..] = [];
    for _ in m { in_deg.push(0); }
    for _ in m + 2 { rev_off.push(0); }

    // Strict DAG edges: u -> v whenever u < v and v references a name defined by u.
    var total_edges: i64 = 0;
    for kv in orig_id.len {
        let v = orig_id[kv];
        if v < 0 || v >= tg.edge_ranges.len { continue; }
        let rng .= tg.edge_ranges[v];
        let e_start = max(0, rng.edge_start);
        let e_end = min(e_start + rng.edge_len, tg.edges.len);
        for ei in e_start..e_end {
            let u = tg.edges[ei];
            if u >= 0 && u < v && u < local_id.len {
                let ku = local_id[u];
                let k2 = ku + 2;
                if ku >= 0 && k2 >= 0 && k2 < rev_off.len && kv < in_deg.len {
                    in_deg[kv]++;
                    rev_off[k2]++;
                    total_edges++;
                }
            }
        }
    }

    for k in 1..rev_off.len {
        rev_off[k] += rev_off[k - 1];
    }

    var rev_dst: i64[>..] = [];
    for _ in total_edges { rev_dst.push(0); }
    for kv in orig_id.len {
        let v = orig_id[kv];
        if v < 0 || v >= tg.edge_ranges.len { continue; }
        let rng .= tg.edge_ranges[v];
        let e_start = max(0, rng.edge_start);
        let e_end = min(e_start + rng.edge_len, tg.edges.len);
        for ei in e_start..e_end {
            let u = tg.edges[ei];
            if u >= 0 && u < v && u < local_id.len {
                let ku = local_id[u];
                let k1 = ku + 1;
                if ku >= 0 && k1 >= 0 && k1 < rev_off.len {
                    let pos = rev_off[k1];
                    if pos >= 0 && pos < rev_dst.len {
                        rev_dst[pos] = kv;
                        rev_off[k1] = pos + 1;
                    }
                }
            }
        }
    }

    var heap: i64[>..] = [];
    for k in in_deg.len {
        if in_deg[k] == 0 {
            heap_push_tdecl(heap, orig_id[..], tg, src, k);
        }
    }

    while heap.len > 0 {
        let ku = heap_pop_tdecl(heap, orig_id[..], tg, src);
        if ku < 0 || ku >= orig_id.len { continue; }
        out_indices.push(orig_id[ku]);
        if ku + 1 >= rev_off.len { continue; }
        let r_start = max(0, rev_off[ku]);
        let r_end = min(rev_off[ku + 1], rev_dst.len);
        for ei in r_start..r_end {
            let kv = rev_dst[ei];
            if kv >= 0 && kv < in_deg.len {
                in_deg[kv]--;
                if in_deg[kv] == 0 {
                    heap_push_tdecl(heap, orig_id[..], tg, src, kv);
                }
            }
        }
    }
}

fn finish_type_closure_bfs(
    tg:          const TypeGraph&,
    src:         const u8[:],
    visited:     u8[>..]&,
    queue:       i64[>..]&,
    out_indices: i64[>..]&,
) {
    // Always pin core runtime-ext types when present.
    seed_type_name(tg, src, "gs_rhdr", visited, queue);
    seed_type_name(tg, src, "gs_rref", visited, queue);
    seed_type_name(tg, src, "sl_u8", visited, queue);

    // BFS over `TypeGraph` using an `i64` cursor (Goose slice-provenance safe).
    var q_head: i64 = 0;
    while q_head < queue.len {
        let u = queue[q_head];
        q_head++;
        if u < 0 || u >= tg.edge_ranges.len { continue; }
        let rng .= tg.edge_ranges[u];
        let e_start = max(0, rng.edge_start);
        let e_end = min(e_start + rng.edge_len, tg.edges.len);
        for ei in e_start..e_end {
            let v = tg.edges[ei];
            if v >= 0 && v < visited.len && visited[v] == 0 {
                visited[v] = 1;
                queue.push(v);
            }
        }
    }

    topo_sort_visited_tdecls_lex(tg, src, visited[..], out_indices);
}

// Computes the minimal transitive closure of `tdecls` indices required by `seed_ids`
// (always pinning `gs_rhdr`, `gs_rref`, `sl_u8` when present), returned in
// deterministic lexicographical topological order.
fn compute_type_closure(tg: const TypeGraph&, src: const u8[:], seed_ids: const u8[:][:], out_indices: i64[>..]&) {
    out_indices.clear();
    if tg.tdecl_count <= 0 { return; }
    var visited: u8[>..] = [];
    for _ in tg.tdecl_count { visited.push(0); }
    var queue: i64[>..] = [];
    for i in seed_ids.len { seed_type_name(tg, src, seed_ids[i], visited, queue); }
    finish_type_closure_bfs(tg, src, visited, queue, out_indices);
}

// Overload taking an index-based seed list (`u8[>..]` newline-separated identifiers) for zero-alloc streaming emitters.
fn compute_type_closure_blob(tg: const TypeGraph&, src: const u8[:], seed_blob: const u8[:], out_indices: i64[>..]&) {
    out_indices.clear();
    if tg.tdecl_count <= 0 { return; }
    var visited: u8[>..] = [];
    for _ in tg.tdecl_count { visited.push(0); }
    var queue: i64[>..] = [];
    var rem = seed_blob;
    while rem.len > 0 {
        let id, rest = take_next_line(rem);
        rem = rest;
        if id.len > 0 { seed_type_name(tg, src, id, visited, queue); }
    }
    finish_type_closure_bfs(tg, src, visited, queue, out_indices);
}
