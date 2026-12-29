// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Global-using helper namespace to verify cross-test GS_GL accessor caching.
namespace dep_gl;

import std;

var g_counter: i64 = 0;

fn bump_counter(delta: i64) -> i64 {
    g_counter += delta;
    return g_counter;
}
