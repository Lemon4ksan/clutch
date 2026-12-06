// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Stateful namespace with mutable global and thread_fn (exercises GS_GL + GS_TLS).
namespace dep_b;

import std;
import os;

var g_counter: i64 = 10;

fn bump_global(delta: i64) -> i64 {
    g_counter += delta;
    return g_counter;
}

struct WorkerArg {
    base: i64 = 0,
    mul:  i64 = 1,
}

thread_fn compute_worker(arg: WorkerArg) {
    let v = arg.base * arg.mul;
    assert(v == 42);
}

fn run_thread_check() -> i64 {
    let tid = thread_spawn(compute_worker, WorkerArg { base: 6, mul: 7 });
    var why: u8[>..] = [];
    let ok = thread_wait(tid, why);
    assert(ok);
    return 42;
}
