// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Pure helper namespace (no mutable globals -> cross-test cacheable shard).
namespace dep_a;

import std;

recursive fn sum_range(n: i64) -> i64 {
    if n <= 0 {
        return 0;
    }
    return n + sum_range(n - 1);
}

fn check_val(v: i64, threshold: i64) -> i64 {
    if v > threshold {
        return v from find_first_gt;
    }
    return -1;
}

fn find_first_gt(vals: const i64[:], threshold: i64) -> i64 {
    for i in vals.len {
        let _ = check_val(vals[i], threshold);
    }
    return -1;
}

fn tag_label() -> const u8[:] {
    return "dep_a_ok";
}

recursive fn generic_add<T>(a: T, b: T) -> T {
    if a == 0 {
        return b;
    }
    var acc: T = a;
    var rem: T = b;
    while rem > 0 {
        acc += 1;
        rem -= 1;
    }
    if acc == 0 {
        return generic_add<T>(0, b);
    }
    return acc;
}
