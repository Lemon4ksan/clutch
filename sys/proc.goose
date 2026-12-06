// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Goose bindings for C11 subprocess execution, parallel worker pool, and host queries.
namespace clutch_sys;

import std;

extern fn native_proc_buf_read(handle: u64, offset: i64, dst: u8[:]) -> i64 = "clutch_proc_buf_read";
extern fn native_proc_buf_free(handle: u64) = "clutch_proc_buf_free";
extern fn native_exec_argv_passthrough(argv_nul: const u8[:]) -> i32 = "clutch_exec_argv_passthrough";
extern fn native_exec_argv_capture(
    argv_nul:   const u8[:],
    fast_buf:   u8[:],
    out_len:    i64&,
    out_handle: u64&,
) -> i32 = "clutch_exec_argv_capture";
extern fn native_pool_init(max_slots: i32) -> i32 = "clutch_pool_init";
extern fn native_pool_spawn(
    slot:     i32,
    argv_nul: const u8[:],
    out_path: const u8[:],
    cwd:      const u8[:],
) -> i32 = "clutch_pool_spawn";
extern fn native_pool_wait_any(
    out_exit:       i32&,
    out_rss_kb:     i64&,
    out_elapsed_ms: i64&,
) -> i32 = "clutch_pool_wait_any";
extern fn native_cpu_count() -> i32 = "clutch_cpu_count";
extern fn native_avail_mem_mb() -> i64 = "clutch_avail_mem_mb";
extern fn native_host_os() -> i32 = "clutch_host_os";
extern fn native_setenv(key: const u8[:], val: const u8[:]) -> i32 = "clutch_setenv";
extern fn native_pid() -> i64 = "clutch_pid";
extern fn native_self_exe(fast_buf: u8[:], out_len: i64&, out_handle: u64&) -> i32 = "clutch_self_exe";
extern fn native_find_on_path(
    name:       const u8[:],
    skip_dir:   const u8[:],
    fast_buf:   u8[:],
    out_len:    i64&,
    out_handle: u64&,
) -> i32 = "clutch_find_on_path";

fn drain_proc_buf(fast_buf: const u8[:], fast_len: i64, handle: u64, out: u8[>..]&) {
    if handle == 0 {
        if fast_len > 0 && fast_len <= fast_buf.len {
            out.append(fast_buf[..fast_len]);
        }
        return;
    }
    var chunk: u8[4096] = [0; 4096];
    var off:   i64      = 0;
    while off < fast_len {
        let got = native_proc_buf_read(handle, off, chunk[..]);
        if got <= 0 || got > chunk.len { break; }
        out.append(chunk[..got]);
        off += got;
    }
    native_proc_buf_free(handle);
}

// Executes a command directly (inherited stdio) from NUL-delimited argv bytes.
fn exec_argv_passthrough(argv_nul: const u8[:]) -> i32 {
    return native_exec_argv_passthrough(argv_nul);
}

// Executes a command directly and appends combined stdout/stderr into `out`.
fn exec_argv_capture(argv_nul: const u8[:], out: u8[>..]&) -> i32 {
    var fast_buf: u8[1024] = [0; 1024];
    var out_len:  i64      = 0;
    var handle:   u64      = 0;
    let rc = native_exec_argv_capture(argv_nul, fast_buf[..], out_len, handle);
    drain_proc_buf(fast_buf[..], out_len, handle, out);
    return rc;
}

// Initializes (or resets) the parallel worker pool with `max_slots` slots.
fn pool_init(max_slots: i32) -> bool {
    return native_pool_init(max_slots) != 0;
}

// Spawns a worker in `slot`, redirecting combined stdout/stderr to `out_path` and optional `cwd`.
fn pool_spawn(slot: i32, argv_nul: const u8[:], out_path: const u8[:], cwd: const u8[:]) -> bool {
    return native_pool_spawn(slot, argv_nul, out_path, cwd) != 0;
}

// Waits for any active pool worker to exit; returns finished slot or -1 when empty.
fn pool_wait_any(out_exit: i32&, out_rss_kb: i64&, out_elapsed_ms: i64&) -> i32 {
    return native_pool_wait_any(out_exit, out_rss_kb, out_elapsed_ms);
}

fn cpu_count() -> i32 {
    return native_cpu_count();
}

fn avail_mem_mb() -> i64 {
    return native_avail_mem_mb();
}

// Host OS identifier: 1 = windows, 2 = linux, 3 = macos.
fn host_os() -> i32 {
    return native_host_os();
}

fn setenv(key: const u8[:], val: const u8[:]) -> bool {
    guard key.len > 0 else { return false; }
    for b in key {
        guard b != '=' else { return false; }
    }
    return native_setenv(key, val) != 0;
}

fn self_exe(out: u8[>..]&) -> bool {
    var fast_buf: u8[1024] = [0; 1024];
    var out_len:  i64      = 0;
    var handle:   u64      = 0;
    let ok = native_self_exe(fast_buf[..], out_len, handle) != 0;
    drain_proc_buf(fast_buf[..], out_len, handle, out);
    return ok;
}

fn pid() -> i64 {
    return native_pid();
}

// Searches `PATH` for `name`, skipping any entry inside `skip_dir` (or its subdirectories).
fn find_on_path(name: const u8[:], skip_dir: const u8[:], out: u8[>..]&) -> bool {
    var fast_buf: u8[1024] = [0; 1024];
    var out_len:  i64      = 0;
    var handle:   u64      = 0;
    let ok = native_find_on_path(name, skip_dir, fast_buf[..], out_len, handle) != 0;
    drain_proc_buf(fast_buf[..], out_len, handle, out);
    return ok;
}
