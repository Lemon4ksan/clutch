// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

#include <stdio.h>
#include <stdint.h>

extern void goose_init(int argc, char **argv);
extern void goose_exit(void);
extern int64_t add_exported(int64_t a, int64_t b);
extern int64_t mul_exported(int64_t a, int64_t b);

int main(int argc, char **argv) {
    goose_init(argc, argv);
    int64_t s = add_exported(17, 25);
    int64_t p = mul_exported(6, 7);
    printf("host: add=%lld mul=%lld\n", (long long)s, (long long)p);
    goose_exit();
    return (s == 42 && p == 42) ? 0 : 1;
}
