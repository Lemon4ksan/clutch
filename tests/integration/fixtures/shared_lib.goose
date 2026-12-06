// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Exported C ABI library fixture for --shared and clutch export --lib tests.
import std;

export fn add_exported(a: i64, b: i64) -> i64 {
    return a + b;
}

export fn mul_exported(a: i64, b: i64) -> i64 {
    return a * b;
}
