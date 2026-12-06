// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Shared internal helpers for clutch C11 shims (slice ABI, stack+heap path buffers).
#ifndef CLUTCH_SHIM_COMMON_H
#define CLUTCH_SHIM_COMMON_H

#include <limits.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#ifdef _WIN32
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#ifndef WC_ERR_INVALID_CHARS
#define WC_ERR_INVALID_CHARS 0x80
#endif
#ifndef MB_ERR_INVALID_CHARS
#define MB_ERR_INVALID_CHARS 0x08
#endif
#endif

#define CLUTCH_STACK_CAP 1024

typedef struct {
    const uint8_t *data;
    int64_t len;
} clutch_bytes_ro;

typedef struct {
    uint8_t *data;
    int64_t len;
} clutch_bytes_rw;

typedef struct {
    char *ptr;
    size_t len;
    char stk[CLUTCH_STACK_CAP];
} clutch_cstr;

static inline int clutch_cstr_init(clutch_cstr *b, clutch_bytes_ro s) {
    b->ptr = b->stk;
    b->len = 0;
    b->stk[0] = '\0';
    if (s.len < 0) return 0;
    if (s.len == 0) return 1;
    if (!s.data) return 0;
    size_t n = (size_t)s.len;
    if (memchr(s.data, '\0', n) != NULL) return 0;
    if (n + 1 <= sizeof(b->stk)) {
        memcpy(b->stk, s.data, n);
        b->stk[n] = '\0';
        b->len = n;
        return 1;
    }
    char *heap = (char *)malloc(n + 1);
    if (!heap) return 0;
    memcpy(heap, s.data, n);
    heap[n] = '\0';
    b->ptr = heap;
    b->len = n;
    return 1;
}

static inline void clutch_cstr_free(clutch_cstr *b) {
    if (b->ptr && b->ptr != b->stk) {
        free(b->ptr);
    }
    b->ptr = b->stk;
    b->len = 0;
    b->stk[0] = '\0';
}

typedef struct {
    uint8_t *data;
    size_t len;
    size_t cap;
} clutch_dynbuf;

static inline void clutch_dynbuf_init(clutch_dynbuf *db) {
    db->data = NULL;
    db->len = 0;
    db->cap = 0;
}

static inline void clutch_dynbuf_free(clutch_dynbuf *db) {
    if (db->data) {
        free(db->data);
    }
    db->data = NULL;
    db->len = 0;
    db->cap = 0;
}

static inline int clutch_dynbuf_reserve(clutch_dynbuf *db, size_t extra) {
    if (extra > SIZE_MAX - db->len) return 0;
    size_t need = db->len + extra;
    if (need <= db->cap) return 1;
    size_t next = db->cap ? db->cap : 1024;
    while (next < need) {
        if (next > SIZE_MAX / 2) {
            next = need;
            break;
        }
        next *= 2;
    }
    uint8_t *p = (uint8_t *)realloc(db->data, next);
    if (!p) return 0;
    db->data = p;
    db->cap = next;
    return 1;
}

static inline int clutch_dynbuf_append(clutch_dynbuf *db, const void *src, size_t n) {
    if (n == 0) return 1;
    if (!clutch_dynbuf_reserve(db, n)) return 0;
    memcpy(db->data + db->len, src, n);
    db->len += n;
    return 1;
}

static inline int clutch_dynbuf_push(clutch_dynbuf *db, uint8_t b) {
    return clutch_dynbuf_append(db, &b, 1);
}

static inline int clutch_deliver_bytes(const uint8_t *src, size_t len, clutch_bytes_rw fast_buf,
                                       int64_t *out_len, uint64_t *out_handle) {
    *out_len = 0;
    *out_handle = 0;
    if (len > (size_t)INT64_MAX) return 0;
    if (len == 0) return 1;
    if (fast_buf.data && fast_buf.len >= (int64_t)len) {
        memcpy(fast_buf.data, src, len);
        *out_len = (int64_t)len;
        return 1;
    }
    clutch_dynbuf *db = (clutch_dynbuf *)malloc(sizeof(clutch_dynbuf));
    if (!db) return 0;
    clutch_dynbuf_init(db);
    if (!clutch_dynbuf_append(db, src, len)) {
        clutch_dynbuf_free(db);
        free(db);
        return 0;
    }
    *out_len = (int64_t)len;
    *out_handle = (uint64_t)(uintptr_t)db;
    return 1;
}

static inline int clutch_deliver_dynbuf(clutch_dynbuf *db, clutch_bytes_rw fast_buf,
                                        int64_t *out_len, uint64_t *out_handle) {
    *out_len = 0;
    *out_handle = 0;
    if (db->len > (size_t)INT64_MAX) {
        clutch_dynbuf_free(db);
        return 0;
    }
    if (db->len == 0) {
        clutch_dynbuf_free(db);
        return 1;
    }
    if (fast_buf.data && fast_buf.len >= (int64_t)db->len) {
        memcpy(fast_buf.data, db->data, db->len);
        *out_len = (int64_t)db->len;
        clutch_dynbuf_free(db);
        return 1;
    }
    clutch_dynbuf *heap = (clutch_dynbuf *)malloc(sizeof(clutch_dynbuf));
    if (!heap) {
        clutch_dynbuf_free(db);
        return 0;
    }
    *heap = *db;
    db->data = NULL;
    db->len = 0;
    db->cap = 0;
    *out_len = (int64_t)heap->len;
    *out_handle = (uint64_t)(uintptr_t)heap;
    return 1;
}

static inline int64_t clutch_read_dynbuf_chunk(uint64_t handle, int64_t offset, clutch_bytes_rw dst) {
    if (handle == 0 || offset < 0 || !dst.data || dst.len <= 0) return -1;
    clutch_dynbuf *db = (clutch_dynbuf *)(uintptr_t)handle;
    if ((size_t)offset >= db->len) return 0;
    size_t avail = db->len - (size_t)offset;
    size_t take = avail < (size_t)dst.len ? avail : (size_t)dst.len;
    memcpy(dst.data, db->data + (size_t)offset, take);
    return (int64_t)take;
}

static inline void clutch_free_dynbuf_handle(uint64_t handle) {
    if (handle == 0) return;
    clutch_dynbuf *db = (clutch_dynbuf *)(uintptr_t)handle;
    clutch_dynbuf_free(db);
    free(db);
}

#ifdef _WIN32
typedef struct {
    wchar_t *ptr;
    size_t len;
    wchar_t stk[CLUTCH_STACK_CAP];
} clutch_wstr;

static inline int clutch_wstr_from_slice(clutch_wstr *w, clutch_bytes_ro s) {
    w->ptr = w->stk;
    w->len = 0;
    w->stk[0] = L'\0';
    if (s.len < 0) return 0;
    if (s.len == 0) return 1;
    if (!s.data) return 0;
    size_t n = (size_t)s.len;
    if (memchr(s.data, '\0', n) != NULL) return 0;
    if (n > (size_t)INT_MAX) return 0;
    int needed = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, (const char *)s.data, (int)n, NULL, 0);
    if (needed <= 0) return 0;
    size_t cap = (size_t)needed + 1;
    wchar_t *dst = (cap <= CLUTCH_STACK_CAP) ? w->stk : (wchar_t *)malloc(cap * sizeof(wchar_t));
    if (!dst) return 0;
    int wrote = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, (const char *)s.data, (int)n, dst, needed);
    if (wrote != needed) {
        if (dst != w->stk) free(dst);
        return 0;
    }
    dst[needed] = L'\0';
    w->ptr = dst;
    w->len = (size_t)needed;
    return 1;
}

static inline int clutch_wstr_from_cstr(clutch_wstr *w, const char *s) {
    if (!s) return 0;
    size_t n = strlen(s);
    clutch_bytes_ro ro = { (const uint8_t *)s, (int64_t)n };
    return clutch_wstr_from_slice(w, ro);
}

static inline void clutch_wstr_free(clutch_wstr *w) {
    if (w->ptr && w->ptr != w->stk) {
        free(w->ptr);
    }
    w->ptr = w->stk;
    w->len = 0;
    w->stk[0] = L'\0';
}

static inline int clutch_dynbuf_append_wide(clutch_dynbuf *db, const wchar_t *w, int wlen) {
    if (wlen <= 0) return 1;
    int needed = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, w, wlen, NULL, 0, NULL, NULL);
    if (needed <= 0) return 0;
    if (!clutch_dynbuf_reserve(db, (size_t)needed)) return 0;
    int wrote = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, w, wlen,
                                    (char *)(db->data + db->len), needed, NULL, NULL);
    if (wrote != needed) return 0;
    db->len += (size_t)needed;
    return 1;
}
#endif

#endif
