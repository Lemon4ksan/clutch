// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Goose bindings for C11 filesystem primitives, directory walker, and object section reader.
namespace clutch_sys;

import std;
import core.bytes;

extern fn native_fs_buf_read(handle: u64, offset: i64, dst: u8[:]) -> i64 = "clutch_fs_buf_read";
extern fn native_fs_buf_free(handle: u64) = "clutch_fs_buf_free";
extern fn native_mkdir_p(path: const u8[:]) -> i32 = "clutch_mkdir_p";
extern fn native_file_mtime(path: const u8[:]) -> i64 = "clutch_file_mtime";
extern fn native_file_size(path: const u8[:]) -> i64 = "clutch_file_size";
extern fn native_touch_mtime(path: const u8[:]) -> i32 = "clutch_touch_mtime";
extern fn native_atomic_rename(from: const u8[:], to: const u8[:]) -> i32 = "clutch_atomic_rename";
extern fn native_hardlink_or_copy(src: const u8[:], dst: const u8[:]) -> i32 = "clutch_hardlink_or_copy";
extern fn native_copy_file(src: const u8[:], dst: const u8[:]) -> i32 = "clutch_copy_file";
extern fn native_remove_tree(path: const u8[:]) -> i32 = "clutch_remove_tree";
extern fn native_abs_path(
    path:       const u8[:],
    fast_buf:   u8[:],
    out_len:    i64&,
    out_handle: u64&,
) -> i32 = "clutch_abs_path";
extern fn native_walk_files(
    root:       const u8[:],
    fast_buf:   u8[:],
    out_len:    i64&,
    out_handle: u64&,
) -> i32 = "clutch_walk_files";
extern fn native_read_obj_sections(
    path:         const u8[:],
    text_bytes:   i64&,
    rodata_bytes: i64&,
    data_bytes:   i64&,
) -> i32 = "clutch_read_obj_sections";

fn drain_fs_buf(fast_buf: const u8[:], fast_len: i64, handle: u64, out: u8[>..]&) {
    if handle == 0 {
        if fast_len > 0 && fast_len <= fast_buf.len {
            out.append(fast_buf[..fast_len]);
        }
        return;
    }
    var chunk: u8[4096] = [0; 4096];
    var off:   i64      = 0;
    while off < fast_len {
        let got = native_fs_buf_read(handle, off, chunk[..]);
        if got <= 0 { break; }
        out.append(chunk[..got]);
        off += got;
    }
    native_fs_buf_free(handle);
}

fn mkdir_p(path: const u8[:]) -> bool {
    guard path.len > 0 else { return false; }
    return native_mkdir_p(path) != 0;
}

fn file_mtime(path: const u8[:]) -> i64 {
    return native_file_mtime(path);
}

fn file_size(path: const u8[:]) -> i64 {
    return native_file_size(path);
}

fn touch_mtime(path: const u8[:]) -> bool {
    return native_touch_mtime(path) != 0;
}

fn atomic_rename(from: const u8[:], to: const u8[:]) -> bool {
    return native_atomic_rename(from, to) != 0;
}

fn hardlink_or_copy(src: const u8[:], dst: const u8[:]) -> bool {
    return native_hardlink_or_copy(src, dst) != 0;
}

fn copy_file(src: const u8[:], dst: const u8[:]) -> bool {
    return native_copy_file(src, dst) != 0;
}

fn remove_tree(path: const u8[:]) -> bool {
    guard path.len > 0 && !clutch::slice_eq(path, "/") else { return false; }
    return native_remove_tree(path) != 0;
}

fn abs_path(path: const u8[:], out: u8[>..]&) -> bool {
    var fast_buf: u8[1024] = [0; 1024];
    var out_len:  i64      = 0;
    var handle:   u64      = 0;
    let ok = native_abs_path(path, fast_buf[..], out_len, handle) != 0;
    drain_fs_buf(fast_buf[..], out_len, handle, out);
    return ok;
}

// Walks `root` recursively, appending deterministic bytewise-sorted relative paths
// with `/` separators (skipping `.git`, `build`, `bin`, `.lit`, `tests`).
fn walk_files(root: const u8[:], out_lines: u8[>..]&) -> bool {
    var fast_buf: u8[1024] = [0; 1024];
    var out_len:  i64      = 0;
    var handle:   u64      = 0;
    let ok = native_walk_files(root, fast_buf[..], out_len, handle) != 0;
    drain_fs_buf(fast_buf[..], out_len, handle, out_lines);
    return ok;
}

// Inspects COFF, ELF64, or Mach-O 64 object files and reports `.text`, `.rodata`, `.data` sizes.
fn read_obj_sections(
    path:         const u8[:],
    text_bytes:   i64&,
    rodata_bytes: i64&,
    data_bytes:   i64&,
) -> bool {
    return native_read_obj_sections(path, text_bytes, rodata_bytes, data_bytes) != 0;
}
