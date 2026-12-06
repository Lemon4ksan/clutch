// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Cross-test fixture 2 sharing pure namespace dep_a.
import std;
import os;
import .dep_a;

fn main() {
    var out: u8[>..] = [];
    format(out, "ct2:", dep_a::sum_range(8), ":", dep_a::tag_label(), "\n");
    write_stdout(out[..]);
}
