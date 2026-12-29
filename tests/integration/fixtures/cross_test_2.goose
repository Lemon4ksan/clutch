// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Cross-test fixture 2 sharing pure namespace dep_a.
import std;
import os;
import .dep_a;
import .dep_gl;

var g_ct2_alpha: i64 = 200;
var g_ct2_beta:  i64 = 300;

fn main() {
    var out: u8[>..] = [];
    let c = dep_gl::bump_counter(7);
    format(out, "ct2:", dep_a::sum_range(8), ":", dep_a::tag_label(), ":gl=", c, ":l=", g_ct2_alpha + g_ct2_beta, "\n");
    write_stdout(out[..]);
}
