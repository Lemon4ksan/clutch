// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Multi-namespace integration fixture testing globals, threads, generics, labeled return, and strings.
import std;
import os;
import .dep_a;
import .dep_b;

fn main() {
    let s = dep_a::sum_range(10);
    let arr: i64[4] = [3, 9, 21, 5];
    let f = dep_a::find_first_gt(arr[..], 10);
    let gi = dep_a::generic_add<i64>(11, 22);
    let gu = dep_a::generic_add<u32>(4, 5);
    let g1 = dep_b::bump_global(5);
    let g2 = dep_b::bump_global(7);
    let tw = dep_b::run_thread_check();

    var out: u8[>..] = [];
    format(out, dep_a::tag_label(), " sum=", s, " found=", f, " gi=", gi, " gu=", gu, " g1=", g1, " g2=", g2, " tw=", tw, "\n");
    write_stdout(out[..]);
}
