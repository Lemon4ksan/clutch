// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Cross-test fixture 1 sharing pure namespace dep_a.
import std;
import os;
import .dep_a;
import .dep_gl;

var g_ct1_only: i64 = 100;

fn main() {
    var out: u8[>..] = [];
    let c = dep_gl::bump_counter(3);
    format(out, "ct1:", dep_a::sum_range(5), ":", dep_a::tag_label(), ":gl=", c, ":l=", g_ct1_only, "\n");
    write_stdout(out[..]);
}
