// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Goose `.build` sidecar parser (backed by goose-toml) and `goosew --wasm-deps` JSON scanner.
namespace clutch;

import std;
import goose_core from "github.com/Lemon4ksan/goose-core@v0.1.0";
import toml from "github.com/Lemon4ksan/goose-toml@v0.1.0";
import .bytes;
import .path;
import .config;

root struct BuildSidecarSpec {
    path_arena:   PathOverflowArena = PathOverflowArena { .. },
    c_sources:    PathRef[>..]      = [],
    c_libs:       PathRef[>..]      = [],
    c_flags_cc:   PathRef[>..]      = [],
    c_flags_msvc: PathRef[>..]      = [],
    c_defines:    PathRef[>..]      = [],
    c_includes:   PathRef[>..]      = [],
}

fn sidecar_list_contains(list: const PathRef[:], arena: const PathOverflowArena&, val: const u8[:]) -> bool {
    for &item in list {
        if path_ref_view(item, arena) == val {
            return true;
        }
    }
    return false;
}

fn sidecar_push_unique(list: PathRef[>..]&, arena: PathOverflowArena&, val: const u8[:]) -> bool {
    let t = trim_ascii(val);
    guard t.len > 0 else { return true; }
    if sidecar_list_contains(list[..], arena, t) {
        return true;
    }
    var r = PathRef { .. };
    guard path_ref_set(r, arena, t) else { return false; }
    list.push(r);
    return true;
}

fn is_abs_fs_path(p: const u8[:]) -> bool {
    if p.len == 0 { return false; }
    if p[0] == '/' || p[0] == '\\' { return true; }
    if p.len >= 3 && p[1] == ':' && (p[2] == '/' || p[2] == '\\') { return true; }
    return false;
}

fn trim_base_trailing_slashes(nb: u8[>..]&) {
    while nb.len > 1 {
        let last_idx = nb.len - 1;
        guard last_idx >= 0 && last_idx < nb.len && nb[last_idx] == '/' else { break; }
        if nb.len == 3 && nb[1] == ':' { break; }
        nb.pop();
    }
}

fn strip_leading_dot_slash(s: const u8[:]) -> const u8[:] {
    var rel = s;
    let max_iter = s.len;
    for _ in max_iter {
        if rel.len >= 2 && starts_with(rel, "./") {
            rel = rel[2..];
        } else {
            break;
        }
    }
    return rel;
}

fn resolve_sidecar_rel_path(base_dir: const u8[:], raw_path: const u8[:], out: u8[>..]&) {
    out.clear();
    var np: u8[>..] = [];
    normalize_slashes(trim_ascii(raw_path), np);
    if np.len == 0 { return; }
    if is_abs_fs_path(np[..]) || base_dir.len == 0 {
        out.append(np[..]);
        return;
    }
    var nb: u8[>..] = [];
    normalize_slashes(trim_ascii(base_dir), nb);
    trim_base_trailing_slashes(nb);
    out.append(nb[..]);
    if out.len > 0 {
        let last_i = out.len - 1;
        if last_i >= 0 && last_i < out.len && out[last_i] != '/' {
            out.push('/');
        }
    }
    out.append(strip_leading_dot_slash(np[..]));
}

struct SidecarSanState {
    in_dq:   bool = false,
    in_sq:   bool = false,
    escaped: bool = false,
    in_sl:   bool = false,
    in_hash: bool = false,
}

fn san_step_quoted(st: SidecarSanState&, c: u8, out: u8[>..]&) {
    out.push(c);
    if st.in_dq {
        if st.escaped { st.escaped = false; }
        else if c == '\\' { st.escaped = true; }
        else if c == '"' { st.in_dq = false; }
        return;
    }
    if c == '\'' { st.in_sq = false; }
}

fn san_step_code(st: SidecarSanState&, src: const u8[:], i: i64&, out: u8[>..]&) {
    let idx = i;
    let n = src.len;
    guard idx >= 0 && idx < n else { return; }
    let c = src[idx];
    let nxt = idx + 1;
    if c == '/' && nxt > idx && nxt < n && src[nxt] == '/' {
        st.in_sl = true;
        i = nxt;
        return;
    }
    if c == '#' { st.in_hash = true; return; }
    if c == ';' { return; }
    if c == '"' { st.in_dq = true; }
    else if c == '\'' { st.in_sq = true; }
    out.push(c);
}

fn sanitize_sidecar_step(st: SidecarSanState&, src: const u8[:], i: i64&, out: u8[>..]&) {
    let idx = i;
    guard idx >= 0 && idx < src.len else { return; }
    let c = src[idx];
    if st.in_sl || st.in_hash {
        if c == '\n' {
            st.in_sl = false;
            st.in_hash = false;
            out.push('\n');
        }
        return;
    }
    if st.in_dq || st.in_sq {
        san_step_quoted(st, c, out);
        return;
    }
    san_step_code(st, src, i, out);
}

// Strips BOM, normalizes CRLF -> LF, and removes `//` comments and `;` terminators outside quotes.
fn sanitize_build_sidecar(text: const u8[:], out: u8[>..]&) {
    out.clear();
    let src = strip_utf8_bom(text);
    let n = src.len;
    var st = SidecarSanState { .. };
    var i: i64 = 0;
    while i >= 0 && i < n {
        let nxt = i + 1;
        if src[i] == '\r' && nxt > i && nxt < n && src[nxt] == '\n' {
            i = nxt;
            continue;
        }
        sanitize_sidecar_step(st, src, i, out);
        i++;
    }
}

fn sidecar_os_suffix(host_os: i32) -> const u8[:] {
    if host_os == 1 { return "_windows"; }
    if host_os == 3 { return "_macos"; }
    return "_linux";
}

fn sidecar_match_os_key(key: const u8[:], base: const u8[:], host_os: i32) -> bool {
    if key == base { return true; }
    let suf = sidecar_os_suffix(host_os);
    guard key.len == base.len + suf.len else { return false; }
    return starts_with(key, base) && ends_with(key, suf);
}

fn sidecar_push_item(
    item:     const u8[:],
    base_dir: const u8[:],
    rel_path: bool,
    list:     PathRef[>..]&,
    arena:    PathOverflowArena&,
    tmp:      u8[>..]&,
) -> bool {
    if rel_path {
        resolve_sidecar_rel_path(base_dir, item, tmp);
        return sidecar_push_unique(list, arena, tmp[..]);
    }
    return sidecar_push_unique(list, arena, item);
}

fn sidecar_collect_node(
    doc:      const toml::Doc&,
    nid:      u32,
    base_dir: const u8[:],
    rel_path: bool,
    list:     PathRef[>..]&,
    arena:    PathOverflowArena&,
    tmp:      u8[>..]&,
) -> bool {
    if node_is_kind(doc, nid, toml::ValKind.String) {
        let s, ok = toml::node_str(doc, nid);
        guard ok else { return false; }
        return sidecar_push_item(s, base_dir, rel_path, list, arena, tmp);
    }
    guard node_is_kind(doc, nid, toml::ValKind.Array) else { return false; }
    var elems: u32[>..] = [];
    toml::iter_children(doc, nid, elems);
    for eid in elems {
        let s, ok = toml::node_str(doc, eid);
        guard ok else { return false; }
        guard sidecar_push_item(s, base_dir, rel_path, list, arena, tmp) else { return false; }
    }
    return true;
}

fn apply_sidecar_node(
    doc:      const toml::Doc&,
    key:      const u8[:],
    nid:      u32,
    base_dir: const u8[:],
    host_os:  i32,
    out:      BuildSidecarSpec&,
    tmp:      u8[>..]&,
) -> bool {
    if sidecar_match_os_key(key, "c_sources", host_os) {
        return sidecar_collect_node(doc, nid, base_dir, true, out.c_sources, out.path_arena, tmp);
    }
    if sidecar_match_os_key(key, "c_libs", host_os) {
        return sidecar_collect_node(doc, nid, base_dir, false, out.c_libs, out.path_arena, tmp);
    }
    if sidecar_match_os_key(key, "c_flags_cc", host_os) {
        return sidecar_collect_node(doc, nid, base_dir, false, out.c_flags_cc, out.path_arena, tmp);
    }
    if sidecar_match_os_key(key, "c_flags_msvc", host_os) {
        return sidecar_collect_node(doc, nid, base_dir, false, out.c_flags_msvc, out.path_arena, tmp);
    }
    if sidecar_match_os_key(key, "c_defines", host_os) {
        return sidecar_collect_node(doc, nid, base_dir, false, out.c_defines, out.path_arena, tmp);
    }
    if sidecar_match_os_key(key, "c_include", host_os) {
        return sidecar_collect_node(doc, nid, base_dir, true, out.c_includes, out.path_arena, tmp);
    }
    return true;
}

fn parse_build_sidecar(
    text:     const u8[:],
    base_dir: const u8[:],
    host_os:  i32,
    out:      BuildSidecarSpec&,
) -> bool {
    var clean: u8[>..] = [];
    sanitize_build_sidecar(text, clean);
    var doc = toml::Doc { .. };
    guard toml::parse(doc, clean[..], toml::Limits { .. }) == toml::Error.Ok else {
        return false;
    }
    var children: u32[>..] = [];
    var tmp:      u8[>..]  = [];
    toml::iter_children(doc, 0, children);
    for nid in children {
        guard apply_sidecar_node(doc, toml::node_key(doc, nid), nid, base_dir, host_os, out, tmp) else {
            return false;
        }
    }
    return true;
}

checkfree fn json_skip_ws(s: const u8[:], pos: i64&) {
    let n = s.len;
    var i = pos;
    while i >= 0 && i < n {
        if !is_ascii_space(s[i]) { break; }
        i++;
    }
    pos = i;
}

checkfree fn json_skip_string(s: const u8[:], start: i64) -> i64 {
    let n = s.len;
    var i = start + 1;
    var esc = false;
    while i >= 0 && i < n {
        let c = s[i];
        if esc {
            esc = false;
        } else if c == '\\' {
            esc = true;
        } else if c == '"' {
            return i + 1;
        }
        i++;
    }
    return n;
}

checkfree fn json_skip_compound(s: const u8[:], start: i64) -> i64 {
    let n = s.len;
    var depth: i64 = 0;
    var i = start;
    while i >= 0 && i < n {
        let ch = s[i];
        if ch == '"' {
            i = json_skip_string(s, i);
            continue;
        }
        if ch == '{' || ch == '[' { depth++; }
        else if ch == '}' || ch == ']' {
            depth--;
            if depth == 0 { return i + 1; }
        }
        i++;
    }
    return n;
}

checkfree fn json_skip_atom(s: const u8[:], start: i64) -> i64 {
    let n = s.len;
    var i = start;
    while i >= 0 && i < n {
        let ch = s[i];
        if ch == ',' || ch == '}' || ch == ']' || is_ascii_space(ch) { break; }
        i++;
    }
    return i;
}

checkfree fn json_skip_value(s: const u8[:], start: i64) -> i64 {
    let n = s.len;
    guard start >= 0 && start < n else { return n; }
    let c = s[start];
    if c == '"' { return json_skip_string(s, start); }
    if c == '{' || c == '[' { return json_skip_compound(s, start); }
    return json_skip_atom(s, start);
}

checkfree fn json_skip_object(s: const u8[:], start: i64) -> i64 {
    return json_skip_value(s, start);
}

checkfree fn json_read_key_at(obj: const u8[:], i: i64&) -> const u8[:], bool {
    let n = obj.len;
    let st = i;
    guard st >= 0 && st < n && obj[st] == '"' else { return "", false; }
    let k_end = json_skip_string(obj, st);
    let ks = st + 1;
    let ke = k_end - 1;
    guard ks >= 0 && ke >= ks && ke <= n else { return "", false; }
    i = k_end;
    return obj[ks..ke], true;
}

checkfree fn json_expect_colon(obj: const u8[:], i: i64&) -> bool {
    json_skip_ws(obj, i);
    let ci = i;
    guard ci >= 0 && ci < obj.len && obj[ci] == ':' else { return false; }
    i = ci + 1;
    json_skip_ws(obj, i);
    return true;
}

// Scans top-level members of a JSON object literal `obj` for `want_key`, returning value bounds.
checkfree fn json_find_top_member(
    obj:      const u8[:],
    want_key: const u8[:],
    val_s:    i64&,
    val_e:    i64&,
) -> bool {
    let n = obj.len;
    var i: i64 = 0;
    json_skip_ws(obj, i);
    guard i >= 0 && i < n && obj[i] == '{' else { return false; }
    i++;
    while i >= 0 && i < n {
        json_skip_ws(obj, i);
        let p = i;
        guard p >= 0 && p < n && obj[p] != '}' else { return false; }
        let key_raw, ok_k = json_read_key_at(obj, i);
        guard ok_k && json_expect_colon(obj, i) else { return false; }
        let v_start = i;
        let v_end = json_skip_value(obj, v_start);
        if key_raw == want_key {
            val_s = v_start;
            val_e = v_end;
            return true;
        }
        i = v_end;
        json_skip_ws(obj, i);
        let cp = i;
        if cp >= 0 && cp < n && obj[cp] == ',' { i = cp + 1; }
    }
    return false;
}

fn json_read_top_str(obj: const u8[:], want_key: const u8[:], out: u8[>..]&) -> bool {
    out.clear();
    var vs: i64 = 0;
    var ve: i64 = 0;
    guard json_find_top_member(obj, want_key, vs, ve) else { return false; }
    let n = obj.len;
    guard vs >= 0 && ve <= n && ve - vs >= 2 else { return false; }
    let last_i = ve - 1;
    guard last_i >= vs && last_i < n else { return false; }
    guard obj[vs] == '"' && obj[last_i] == '"' else { return false; }
    return goose_core::decode_json_string_into(obj, vs + 1, last_i, out);
}

checkfree fn json_top_bool_true(obj: const u8[:], want_key: const u8[:]) -> bool {
    var vs: i64 = 0;
    var ve: i64 = 0;
    guard json_find_top_member(obj, want_key, vs, ve) else { return false; }
    guard vs >= 0 && ve >= vs && ve <= obj.len else { return false; }
    return obj[vs..ve] == "true";
}

// Extracts existing `.build` sidecar paths from a `goosew --wasm-deps` JSON document.
// Skips oversized source objects and parses top-level JSON members safely so embedded
// `"kind":"build"` text inside a `.goose` file cannot spoof a sidecar path.
fn extract_goosew_deps_build_paths(
    deps_json:  const u8[:],
    out_builds: PathRef[>..]&,
    out_arena:  PathOverflowArena&,
) {
    var path_buf: u8[>..] = [];
    var kind_buf: u8[>..] = [];
    var norm:     u8[>..] = [];
    let n = deps_json.len;
    var i: i64 = 0;
    while i >= 0 && i < n {
        let rel = index_of_byte(deps_json[i..], '{');
        if rel < 0 { break; }
        let ob = i + rel;
        let oe = json_skip_object(deps_json, ob);
        guard oe > ob && oe <= n && ob >= 0 else { break; }
        i = oe;
        if oe - ob > 4096 { continue; }
        let obj = deps_json[ob..oe];
        if json_read_top_str(obj, "kind", kind_buf) &&
            kind_buf[..] == "build" &&
            json_top_bool_true(obj, "exists") &&
            json_read_top_str(obj, "path", path_buf) &&
            path_buf.len > 0 {
            norm.clear();
            normalize_slashes(path_buf[..], norm);
            let _ = sidecar_push_unique(out_builds, out_arena, norm[..]);
        }
    }
}

// Extracts `.goose` source file paths recorded in a `goosew --wasm-deps` JSON document.
fn extract_goosew_deps_source_paths(
    deps_json: const u8[:],
    out_srcs:  PathRef[>..]&,
    out_arena: PathOverflowArena&,
) {
    var path_buf: u8[>..] = [];
    var kind_buf: u8[>..] = [];
    var norm:     u8[>..] = [];
    let n = deps_json.len;
    var i: i64 = 0;
    while i >= 0 && i < n {
        let rel = index_of_byte(deps_json[i..], '{');
        if rel < 0 { break; }
        let ob = i + rel;
        let oe = json_skip_object(deps_json, ob);
        guard oe > ob && oe <= n else { break; }
        i = oe;
        let obj = deps_json[ob..oe];
        if json_read_top_str(obj, "kind", kind_buf) && kind_buf.len > 0 { continue; }
        if json_read_top_str(obj, "path", path_buf) && ends_with(path_buf[..], ".goose") {
            norm.clear();
            normalize_slashes(path_buf[..], norm);
            let _ = sidecar_push_unique(out_srcs, out_arena, norm[..]);
        }
    }
}
