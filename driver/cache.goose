// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Content-addressed object (.o/.obj) and metadata (.meta) cache with atomic publish and pruning.
namespace clutch_cli;

import std;
import os;
import core.bytes;
import core.hash;
import core.path;
import sys.proc;
import sys.fs;
import .argv;

const CLUTCH_CACHE_FORMAT_VER: const u8[:] = "clutch-cache-v1";

struct ShardMeta {
    ns:           u8[..64] = [],
    shard:        u8[..96] = [],
    c_bytes:      i64      = 0,
    fn_count:     i64      = 0,
    compile_ms:   i64      = 0,
    peak_rss_kb:  i64      = 0,
    obj_bytes:    i64      = 0,
    text_bytes:   i64      = 0,
    rodata_bytes: i64      = 0,
    data_bytes:   i64      = 0,
    cache_hit: bool = false, }

fn default_cache_root(goose_home: const u8[:], cfg_cache_dir: const u8[:], out: u8[>..]&) {
    out.clear();
    if cfg_cache_dir.len > 0 {
        clutch::normalize_slashes(cfg_cache_dir, out);
    } else {
        out.append(goose_home);
        out.append("/clutch");
    }
    while out.len > 1 && out[out.len - 1] == '/' {
        out.pop();
    }
}

fn obj_ext_for_style(style: i32) -> const u8[:] {
    return if style == STYLE_MSVC { ".obj" } else { ".o" };
}

fn compute_shard_cache_key(
    tc_id:         const u8[:],
    shard_flags:   const u8[:],
    common_rt_sha: const u8[:],
    shard_sha:     const u8[:],
    out_key:       u8[>..]&,
) {
    out_key.clear();
    var buf: u8[>..] = [];
    buf.append(CLUTCH_CACHE_FORMAT_VER);
    buf.push('\n');
    buf.append(tc_id);
    buf.push('\n');
    buf.append(shard_flags);
    buf.push('\n');
    buf.append(common_rt_sha);
    buf.push('\n');
    buf.append(shard_sha);
    clutch::sha256_hex(buf[..], out_key);
}

fn build_cache_entry_paths(
    cache_root: const u8[:],
    key:        const u8[:],
    style:      i32,
    out_dir:    u8[>..]&,
    out_obj:    u8[>..]&,
    out_meta:   u8[>..]&,
) -> bool {
    guard key.len >= 4 else { return false; }
    out_dir.clear();
    out_dir.append(cache_root);
    out_dir.append("/cache/");
    out_dir.append(key[..2]);

    out_obj.clear();
    out_obj.append(out_dir[..]);
    out_obj.push('/');
    out_obj.append(key);
    out_obj.append(obj_ext_for_style(style));

    out_meta.clear();
    out_meta.append(out_dir[..]);
    out_meta.push('/');
    out_meta.append(key);
    out_meta.append(".meta");
    return true;
}

fn serialize_shard_meta(m: const ShardMeta&, out: u8[>..]&) {
    out.clear();
    out.append("ns=");
    out.append(m.ns[..]);
    out.append("\nshard=");
    out.append(m.shard[..]);
    out.append("\nc_bytes=");
    clutch::append_i64(out, m.c_bytes);
    out.append("\nfn_count=");
    clutch::append_i64(out, m.fn_count);
    out.append("\ncompile_ms=");
    clutch::append_i64(out, m.compile_ms);
    out.append("\npeak_rss_kb=");
    clutch::append_i64(out, m.peak_rss_kb);
    out.append("\nobj_bytes=");
    clutch::append_i64(out, m.obj_bytes);
    out.append("\ntext_bytes=");
    clutch::append_i64(out, m.text_bytes);
    out.append("\nrodata_bytes=");
    clutch::append_i64(out, m.rodata_bytes);
    out.append("\ndata_bytes=");
    clutch::append_i64(out, m.data_bytes);
    out.push('\n');
}

fn parse_shard_meta(text: const u8[:], out: ShardMeta&) -> bool {
    out = ShardMeta { .. };
    var rem: const u8[:] = text;
    var saw_any = false;
    while rem.len > 0 {
        let line, rest = clutch::take_next_line(rem);
        rem = rest;
        let eq = clutch::index_of_byte(line, '=');
        if eq <= 0 { continue; }
        let k = line[..eq];
        let v = line[eq + 1..];
        saw_any = true;
        if k == "ns" {
            clutch::set_bounded(out.ns, v);
        } else if k == "shard" {
            clutch::set_bounded(out.shard, v);
        } else if k == "c_bytes" {
            let n, ok = clutch::parse_i64(v);
            if ok { out.c_bytes = n; }
        } else if k == "fn_count" {
            let n, ok = clutch::parse_i64(v);
            if ok { out.fn_count = n; }
        } else if k == "compile_ms" {
            let n, ok = clutch::parse_i64(v);
            if ok { out.compile_ms = n; }
        } else if k == "peak_rss_kb" {
            let n, ok = clutch::parse_i64(v);
            if ok { out.peak_rss_kb = n; }
        } else if k == "obj_bytes" {
            let n, ok = clutch::parse_i64(v);
            if ok { out.obj_bytes = n; }
        } else if k == "text_bytes" {
            let n, ok = clutch::parse_i64(v);
            if ok { out.text_bytes = n; }
        } else if k == "rodata_bytes" {
            let n, ok = clutch::parse_i64(v);
            if ok { out.rodata_bytes = n; }
        } else if k == "data_bytes" {
            let n, ok = clutch::parse_i64(v);
            if ok { out.data_bytes = n; }
        }
    }
    return saw_any;
}

// Looks up a complete cached `.o`/`.obj` (never matches `*.tmp.*`), touching mtime on hit.
fn cache_lookup(
    cache_root:   const u8[:],
    key:          const u8[:],
    style:        i32,
    out_obj_path: u8[>..]&,
    out_meta:     ShardMeta&,
) -> bool {
    out_obj_path.clear();
    out_meta = ShardMeta { .. };
    var dir:  u8[>..] = [];
    var obj:  u8[>..] = [];
    var meta: u8[>..] = [];
    guard build_cache_entry_paths(cache_root, key, style, dir, obj, meta) else { return false; }
    guard file_exists(obj[..]) else { return false; }
    let sz = clutch_sys::file_size(obj[..]);
    guard sz > 0 else { return false; }

    var meta_txt: u8[>..] = [];
    if file_exists(meta[..]) && read_file(meta[..], meta_txt) {
        let _ = parse_shard_meta(meta_txt[..], out_meta);
    }
    out_meta.obj_bytes = sz;
    out_meta.cache_hit = true;
    let _ = clutch_sys::touch_mtime(obj[..]);
    if file_exists(meta[..]) {
        let _ = clutch_sys::touch_mtime(meta[..]);
    }
    out_obj_path.append(obj[..]);
    return true;
}

// Atomically publishes a freshly compiled object file and its `.meta` record into the cache.
fn cache_publish(
    cache_root:   const u8[:],
    key:          const u8[:],
    style:        i32,
    tmp_obj_path: const u8[:],
    meta:         const ShardMeta&,
    out_obj_path: u8[>..]&,
) -> bool {
    out_obj_path.clear();
    var dir:       u8[>..] = [];
    var final_obj: u8[>..] = [];
    var final_m:   u8[>..] = [];
    guard build_cache_entry_paths(cache_root, key, style, dir, final_obj, final_m) else { return false; }
    guard clutch_sys::mkdir_p(dir[..]) else { return false; }

    // Stage into same directory as final_obj so atomic rename stays on one filesystem.
    var staged_obj: u8[>..] = [];
    staged_obj.append(dir[..]);
    staged_obj.push('/');
    staged_obj.append(key);
    staged_obj.append(".tmp.");
    clutch::append_i64(staged_obj, clutch_sys::pid());
    staged_obj.append(obj_ext_for_style(style));

    if !clutch_sys::atomic_rename(tmp_obj_path, staged_obj[..]) {
        guard clutch_sys::copy_file(tmp_obj_path, staged_obj[..]) else { return false; }
        let _ = delete_file(tmp_obj_path);
    }
    if !clutch_sys::atomic_rename(staged_obj[..], final_obj[..]) {
        let _ = delete_file(staged_obj[..]);
        // On Windows, a concurrent build publishing the same SHA-256 object can hold `final_obj`
        // open in the linker (`ERROR_SHARING_VIOLATION`). If the identical content-addressed
        // object is already present and non-empty, treat it as published.
        guard file_exists(final_obj[..]) && clutch_sys::file_size(final_obj[..]) > 0 else {
            return false;
        }
    }

    var meta_txt: u8[>..] = [];
    serialize_shard_meta(meta, meta_txt);
    var staged_m: u8[>..] = [];
    staged_m.append(dir[..]);
    staged_m.push('/');
    staged_m.append(key);
    staged_m.append(".tmp.");
    clutch::append_i64(staged_m, clutch_sys::pid());
    staged_m.append(".meta");
    if write_file(staged_m[..], meta_txt[..]) {
        if !clutch_sys::atomic_rename(staged_m[..], final_m[..]) {
            let _ = delete_file(staged_m[..]);
        }
    }

    out_obj_path.append(final_obj[..]);
    return true;
}

struct PruneItem {
    path_ref: clutch::PathRef = clutch::PathRef { .. },
    mtime:    i64             = 0,
    size:     i64             = 0,
}

fn scan_cache_subdir_stats(
    root:        const u8[:],
    out_entries: i64&,
    out_bytes:   i64&,
) {
    out_entries = 0;
    out_bytes = 0;
    guard is_dir(root) else { return; }
    var files: u8[>..] = [];
    guard clutch_sys::walk_files(root, files) else { return; }
    var rem:  const u8[:] = files[..];
    var full: u8[>..]     = [];
    while rem.len > 0 {
        let rel, rest = clutch::take_next_line(rem);
        rem = rest;
        if rel.len == 0 { continue; }
        if clutch::index_of(rel, ".tmp.") >= 0 { continue; }
        full.clear();
        full.append(root);
        full.push('/');
        full.append(rel);
        let sz = clutch_sys::file_size(full[..]);
        if sz >= 0 {
            out_bytes += sz;
            if !clutch::ends_with(rel, ".meta") {
                out_entries++;
            }
        }
    }
}

fn cache_stats(
    cache_root:      const u8[:],
    out_entries:     i64&,
    out_bytes:       i64&,
    out_dll_entries: i64&,
    out_dll_bytes:   i64&,
) {
    var obj_dir: u8[>..] = [];
    obj_dir.append(cache_root);
    obj_dir.append("/cache");
    scan_cache_subdir_stats(obj_dir[..], out_entries, out_bytes);

    var dll_dir: u8[>..] = [];
    dll_dir.append(cache_root);
    dll_dir.append("/dll");
    scan_cache_subdir_stats(dll_dir[..], out_dll_entries, out_dll_bytes);
}

fn cache_prune(
    cache_root:    const u8[:],
    max_bytes:     i64,
    max_age_sec:   i64,
    removed_count: i64&,
    freed_bytes:   i64&,
) {
    removed_count = 0;
    freed_bytes = 0;
    var obj_dir: u8[>..] = [];
    obj_dir.append(cache_root);
    obj_dir.append("/cache");
    guard is_dir(obj_dir[..]) else { return; }

    var files: u8[>..] = [];
    guard clutch_sys::walk_files(obj_dir[..], files) else { return; }

    var arena = clutch::PathOverflowArena { .. };
    var items:       PruneItem[>..] = [];
    var total_bytes: i64            = 0;
    let now_sec = time_ns() / 1000000000;

    var rem:  const u8[:] = files[..];
    var full: u8[>..]     = [];
    while rem.len > 0 {
        let rel, rest = clutch::take_next_line(rem);
        rem = rest;
        if rel.len == 0 { continue; }
        full.clear();
        full.append(obj_dir[..]);
        full.push('/');
        full.append(rel);
        // Clean stale `.tmp.` files immediately.
        if clutch::index_of(rel, ".tmp.") >= 0 {
            let sz = clutch_sys::file_size(full[..]);
            if delete_file(full[..]) {
                removed_count++;
                if sz > 0 { freed_bytes += sz; }
            }
            continue;
        }
        let sz = clutch_sys::file_size(full[..]);
        let mt = clutch_sys::file_mtime(full[..]);
        if sz < 0 { continue; }
        if max_age_sec > 0 && mt > 0 && (now_sec - mt) > max_age_sec {
            if delete_file(full[..]) {
                removed_count++;
                freed_bytes += sz;
            }
            continue;
        }
        var it = PruneItem { mtime: mt, size: sz, .. };
        if clutch::path_ref_set(it.path_ref, arena, full[..]) {
            items.push(it);
            total_bytes += sz;
        }
    }

    if max_bytes <= 0 || total_bytes <= max_bytes {
        return;
    }

    // Sort oldest mtime first (simple shell sort, O(n log^2 n), no recursion).
    var gap: i64 = items.len / 2;
    while gap > 0 {
        var i: i64 = gap;
        while i < items.len {
            let cur = items[i];
            var j: i64 = i;
            while j >= gap && items[j - gap].mtime > cur.mtime {
                items[j] = items[j - gap];
                j -= gap;
            }
            items[j] = cur;
            i++;
        }
        gap /= 2;
    }

    for i in items.len {
        if total_bytes <= max_bytes { break; }
        let p = clutch::path_ref_view(items[i].path_ref, arena);
        if delete_file(p) {
            removed_count++;
            freed_bytes += items[i].size;
            total_bytes -= items[i].size;
        }
    }
}

fn cache_clear(cache_root: const u8[:]) -> bool {
    var obj_dir: u8[>..] = [];
    obj_dir.append(cache_root);
    obj_dir.append("/cache");
    var dll_dir: u8[>..] = [];
    dll_dir.append(cache_root);
    dll_dir.append("/dll");
    var ok = true;
    if is_dir(obj_dir[..]) {
        if !clutch_sys::remove_tree(obj_dir[..]) { ok = false; }
    }
    if is_dir(dll_dir[..]) {
        if !clutch_sys::remove_tree(dll_dir[..]) { ok = false; }
    }
    return ok;
}
