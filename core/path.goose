// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Hybrid inline-plus-arena path storage (<=256 inline, 257..65536 spilled).
namespace clutch;

import std;
import .bytes;

const PATH_SRC_INLINE:         u8  = 0;
const PATH_SRC_OVERFLOW:       u8  = 1;
const PATH_INLINE_CAP:         i64 = 256;
const MAX_OVERFLOW_PATH_BYTES: i64 = 65536;

struct PathRef {
    inline_buf: u8[..256] = [],
    spill_off:  i64       = 0,
    spill_len:  i64       = 0,
    src_kind:   u8        = PATH_SRC_INLINE,
}

// Single-field owner so `root struct ClutchConfig` can embed `PathOverflowArena` by value.
struct PathOverflowArena {
    spill_bytes: u8[>..] = [],
}

fn path_overflow_reset(arena: PathOverflowArena&) {
    arena.spill_bytes.clear();
}

fn path_overflow_copy(dst: PathOverflowArena&, src: const PathOverflowArena&) {
    if dst .== src { return; }
    dst.spill_bytes.clear();
    if src.spill_bytes.len > 0 {
        dst.spill_bytes.append(src.spill_bytes[..]);
    }
}

fn path_ref_clear(p: PathRef&) {
    p.inline_buf.clear();
    p.spill_off = 0;
    p.spill_len = 0;
    p.src_kind = PATH_SRC_INLINE;
}

checkfree fn path_ref_len(p: const PathRef&) -> i64 {
    if p.src_kind == PATH_SRC_INLINE {
        return p.inline_buf.len;
    }
    if p.src_kind == PATH_SRC_OVERFLOW && p.spill_off >= 0 && p.spill_len >= 0 {
        return p.spill_len;
    }
    return 0;
}

fn path_ref_set(dst: PathRef&, arena: PathOverflowArena&, value: const u8[:]) -> bool {
    guard value.len <= MAX_OVERFLOW_PATH_BYTES else { return false; }
    guard index_of_byte(value, 0) < 0 else { return false; }

    if value.len <= PATH_INLINE_CAP {
        // Stage through a stack temp so self-aliasing slices (e.g. `dst.inline_buf`) stay intact.
        var tmp: u8[..256] = [];
        tmp.append(value);
        dst.inline_buf.clear();
        dst.inline_buf.append(tmp[..]);
        dst.spill_off = 0;
        dst.spill_len = 0;
        dst.src_kind = PATH_SRC_INLINE;
        return true;
    }

    let off = arena.spill_bytes.len;
    arena.spill_bytes.append(value);
    dst.inline_buf.clear();
    dst.spill_off = off;
    dst.spill_len = value.len;
    dst.src_kind = PATH_SRC_OVERFLOW;
    return true;
}

checkfree inline fn resolve_path_buf(
    inline_buf:  const u8[:],
    spill_bytes: const u8[:],
    p:           const PathRef&,
) -> const u8[:] {
    if p.src_kind == PATH_SRC_OVERFLOW {
        let b = p.spill_off;
        let n = p.spill_len;
        guard b >= 0 && n >= 0 && b <= spill_bytes.len && n <= spill_bytes.len - b else {
            return "";
        }
        let e = b + n;
        guard b <= e && e <= spill_bytes.len else { return ""; }
        return spill_bytes[b..e];
    }
    guard p.src_kind == PATH_SRC_INLINE else { return ""; }
    return inline_buf;
}

checkfree fn path_ref_view(p: const PathRef&, arena: const PathOverflowArena&) -> const u8[:] {
    return resolve_path_buf(p.inline_buf[..], arena.spill_bytes[..], p);
}

fn path_ref_copy(
    dst:       PathRef&,
    dst_arena: PathOverflowArena&,
    src:       const PathRef&,
    src_arena: const PathOverflowArena&,
) -> bool {
    if dst .== src && dst_arena .== src_arena {
        return true;
    }
    if src.src_kind == PATH_SRC_INLINE {
        return path_ref_set(dst, dst_arena, src.inline_buf[..]);
    }
    guard src.src_kind == PATH_SRC_OVERFLOW else { return false; }

    let b = src.spill_off;
    let n = src.spill_len;
    guard b >= 0 && n >= 0 && b <= src_arena.spill_bytes.len && n <= src_arena.spill_bytes.len - b else {
        return false;
    }
    let e = b + n;
    guard b <= e && e <= src_arena.spill_bytes.len else { return false; }
    let s = src_arena.spill_bytes[b..e];
    guard n <= MAX_OVERFLOW_PATH_BYTES && index_of_byte(s, 0) < 0 else { return false; }

    if dst_arena .== src_arena {
        if n <= PATH_INLINE_CAP {
            return path_ref_set(dst, dst_arena, s);
        }
        dst.inline_buf.clear();
        dst.spill_off = b;
        dst.spill_len = n;
        dst.src_kind = PATH_SRC_OVERFLOW;
        return true;
    }

    return path_ref_set(dst, dst_arena, s);
}
