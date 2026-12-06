// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// shim/fs.c - Portable C11 filesystem, directory walker, and COFF/ELF64/Mach-O 64 reader.
#if !defined(_WIN32)
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#ifdef __APPLE__
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE
#endif
#endif
#endif

#include "common.h"

#include <stdio.h>

#ifdef _WIN32
#include <sys/stat.h>
#else
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#endif

int64_t clutch_fs_buf_read(uint64_t handle, int64_t offset, clutch_bytes_rw dst) {
    return clutch_read_dynbuf_chunk(handle, offset, dst);
}

void clutch_fs_buf_free(uint64_t handle) {
    clutch_free_dynbuf_handle(handle);
}

static int clutch_is_ignored_walk_dir(const char *name) {
    return strcmp(name, ".git") == 0 ||
           strcmp(name, "build") == 0 ||
           strcmp(name, "bin") == 0 ||
           strcmp(name, ".lit") == 0 ||
           strcmp(name, "tests") == 0;
}

int32_t clutch_mkdir_p(clutch_bytes_ro path) {
    if (!path.data || path.len <= 0) return 0;

#ifdef _WIN32
    clutch_wstr w_in;
    if (!clutch_wstr_from_slice(&w_in, path) || w_in.len == 0) {
        clutch_wstr_free(&w_in);
        return 0;
    }
    wchar_t *buf = (wchar_t *)malloc((w_in.len + 1) * sizeof(wchar_t));
    if (!buf) {
        clutch_wstr_free(&w_in);
        return 0;
    }
    for (size_t i = 0; i < w_in.len; i++) {
        buf[i] = (w_in.ptr[i] == L'/') ? L'\\' : w_in.ptr[i];
    }
    buf[w_in.len] = L'\0';
    size_t len = w_in.len;
    clutch_wstr_free(&w_in);

    while (len > 1 && buf[len - 1] == L'\\') {
        if (len == 3 && buf[1] == L':') break;
        buf[--len] = L'\0';
    }

    size_t start = 0;
    if (len >= 4 && buf[0] == L'\\' && buf[1] == L'\\' && buf[2] == L'?' && buf[3] == L'\\') {
        start = 4;
        if (len >= 6 && buf[5] == L':') start = 6;
    } else if (len >= 2 && buf[0] == L'\\' && buf[1] == L'\\') {
        start = 2;
        while (start < len && buf[start] != L'\\') start++;
        if (start < len) start++;
        while (start < len && buf[start] != L'\\') start++;
        if (start < len) start++;
    } else if (len >= 2 && buf[1] == L':') {
        start = (len >= 3 && buf[2] == L'\\') ? 3 : 2;
    } else if (buf[0] == L'\\') {
        start = 1;
    }

    for (size_t i = start; i <= len; i++) {
        if (buf[i] == L'\\' || buf[i] == L'\0') {
            wchar_t saved = buf[i];
            if (i > start) {
                buf[i] = L'\0';
                if (!CreateDirectoryW(buf, NULL)) {
                    DWORD err = GetLastError();
                    if (err == ERROR_ALREADY_EXISTS) {
                        DWORD attrs = GetFileAttributesW(buf);
                        if (attrs == INVALID_FILE_ATTRIBUTES || (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0) {
                            free(buf);
                            return 0;
                        }
                    } else {
                        free(buf);
                        return 0;
                    }
                }
                buf[i] = saved;
            }
            while (i < len && buf[i + 1] == L'\\') i++;
        }
    }

    DWORD final_attrs = GetFileAttributesW(buf);
    free(buf);
    return (final_attrs != INVALID_FILE_ATTRIBUTES &&
            (final_attrs & FILE_ATTRIBUTE_DIRECTORY) != 0)
               ? 1
               : 0;
#else
    clutch_cstr c_in;
    if (!clutch_cstr_init(&c_in, path) || c_in.len == 0) {
        clutch_cstr_free(&c_in);
        return 0;
    }
    char *buf = (char *)malloc(c_in.len + 1);
    if (!buf) {
        clutch_cstr_free(&c_in);
        return 0;
    }
    memcpy(buf, c_in.ptr, c_in.len + 1);
    size_t len = c_in.len;
    clutch_cstr_free(&c_in);

    while (len > 1 && buf[len - 1] == '/') {
        buf[--len] = '\0';
    }

    size_t start = (buf[0] == '/') ? 1 : 0;
    for (size_t i = start; i <= len; i++) {
        if (buf[i] == '/' || buf[i] == '\0') {
            char saved = buf[i];
            if (i > start) {
                buf[i] = '\0';
                if (mkdir(buf, 0755) != 0) {
                    if (errno == EEXIST) {
                        struct stat st;
                        if (stat(buf, &st) != 0 || !S_ISDIR(st.st_mode)) {
                            free(buf);
                            return 0;
                        }
                    } else {
                        free(buf);
                        return 0;
                    }
                }
                buf[i] = saved;
            }
            while (i < len && buf[i + 1] == '/') i++;
        }
    }

    struct stat st;
    int ok = (stat(buf, &st) == 0 && S_ISDIR(st.st_mode)) ? 1 : 0;
    free(buf);
    return ok;
#endif
}

int64_t clutch_file_mtime(clutch_bytes_ro path) {
    if (!path.data || path.len <= 0) return -1;

#ifdef _WIN32
    clutch_wstr w_path;
    if (!clutch_wstr_from_slice(&w_path, path)) return -1;
    WIN32_FILE_ATTRIBUTE_DATA fad;
    BOOL ok = GetFileAttributesExW(w_path.ptr, GetFileExInfoStandard, &fad);
    clutch_wstr_free(&w_path);
    if (!ok) return -1;
    uint64_t ticks = (((uint64_t)fad.ftLastWriteTime.dwHighDateTime) << 32) |
                     (uint64_t)fad.ftLastWriteTime.dwLowDateTime;
    const uint64_t win_tick = 10000000ULL;
    const uint64_t epoch_ticks = 11644473600ULL * win_tick;
    if (ticks < epoch_ticks) return 0;
    return (int64_t)((ticks - epoch_ticks) / win_tick);
#else
    clutch_cstr c_path;
    if (!clutch_cstr_init(&c_path, path)) return -1;
    struct stat st;
    int rc = stat(c_path.ptr, &st);
    clutch_cstr_free(&c_path);
    if (rc != 0) return -1;
    return (int64_t)st.st_mtime;
#endif
}

int64_t clutch_file_size(clutch_bytes_ro path) {
    if (!path.data || path.len <= 0) return -1;

#ifdef _WIN32
    clutch_wstr w_path;
    if (!clutch_wstr_from_slice(&w_path, path)) return -1;
    WIN32_FILE_ATTRIBUTE_DATA fad;
    BOOL ok = GetFileAttributesExW(w_path.ptr, GetFileExInfoStandard, &fad);
    clutch_wstr_free(&w_path);
    if (!ok || (fad.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) return -1;
    uint64_t sz = (((uint64_t)fad.nFileSizeHigh) << 32) | (uint64_t)fad.nFileSizeLow;
    if (sz > (uint64_t)INT64_MAX) return -1;
    return (int64_t)sz;
#else
    clutch_cstr c_path;
    if (!clutch_cstr_init(&c_path, path)) return -1;
    struct stat st;
    int rc = stat(c_path.ptr, &st);
    clutch_cstr_free(&c_path);
    if (rc != 0 || !S_ISREG(st.st_mode)) return -1;
    return (int64_t)st.st_size;
#endif
}

int32_t clutch_touch_mtime(clutch_bytes_ro path) {
    if (!path.data || path.len <= 0) return 0;

#ifdef _WIN32
    clutch_wstr w_path;
    if (!clutch_wstr_from_slice(&w_path, path)) return 0;
    HANDLE h = CreateFileW(w_path.ptr, FILE_WRITE_ATTRIBUTES,
                           FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    clutch_wstr_free(&w_path);
    if (h == INVALID_HANDLE_VALUE) return 0;
    FILETIME ft;
    GetSystemTimeAsFileTime(&ft);
    BOOL ok = SetFileTime(h, NULL, &ft, &ft);
    CloseHandle(h);
    return ok ? 1 : 0;
#else
    clutch_cstr c_path;
    if (!clutch_cstr_init(&c_path, path)) return 0;
    int rc = utimensat(AT_FDCWD, c_path.ptr, NULL, 0);
    clutch_cstr_free(&c_path);
    return rc == 0 ? 1 : 0;
#endif
}

int32_t clutch_atomic_rename(clutch_bytes_ro from, clutch_bytes_ro to) {
    if (!from.data || from.len <= 0 || !to.data || to.len <= 0) return 0;

#ifdef _WIN32
    clutch_wstr w_from, w_to;
    if (!clutch_wstr_from_slice(&w_from, from)) return 0;
    if (!clutch_wstr_from_slice(&w_to, to)) {
        clutch_wstr_free(&w_from);
        return 0;
    }

    int ok = 0;
    for (DWORD wait = 0;;) {
        if (MoveFileExW(w_from.ptr, w_to.ptr, MOVEFILE_REPLACE_EXISTING)) {
            ok = 1;
            break;
        }
        DWORD err = GetLastError();
        DWORD attrs = GetFileAttributesW(w_to.ptr);
        if ((err != ERROR_ACCESS_DENIED && err != ERROR_SHARING_VIOLATION) ||
            wait >= 1024 ||
            (attrs != INVALID_FILE_ATTRIBUTES &&
             (attrs & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_READONLY)) != 0)) {
            ok = 0;
            break;
        }
        wait = wait ? (wait * 2) : 1;
        Sleep(wait);
    }

    clutch_wstr_free(&w_to);
    clutch_wstr_free(&w_from);
    return ok;
#else
    clutch_cstr c_from, c_to;
    if (!clutch_cstr_init(&c_from, from)) return 0;
    if (!clutch_cstr_init(&c_to, to)) {
        clutch_cstr_free(&c_from);
        return 0;
    }
    int rc = rename(c_from.ptr, c_to.ptr);
    clutch_cstr_free(&c_to);
    clutch_cstr_free(&c_from);
    return rc == 0 ? 1 : 0;
#endif
}

int32_t clutch_copy_file(clutch_bytes_ro src, clutch_bytes_ro dst) {
    if (!src.data || src.len <= 0 || !dst.data || dst.len <= 0) return 0;

#ifdef _WIN32
    clutch_wstr w_src, w_dst;
    if (!clutch_wstr_from_slice(&w_src, src)) return 0;
    if (!clutch_wstr_from_slice(&w_dst, dst)) {
        clutch_wstr_free(&w_src);
        return 0;
    }
    DWORD src_attrs = GetFileAttributesW(w_src.ptr);
    if (src_attrs == INVALID_FILE_ATTRIBUTES || (src_attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
        clutch_wstr_free(&w_dst);
        clutch_wstr_free(&w_src);
        return 0;
    }
    BOOL ok = CopyFileW(w_src.ptr, w_dst.ptr, FALSE);
    clutch_wstr_free(&w_dst);
    clutch_wstr_free(&w_src);
    return ok ? 1 : 0;
#else
    clutch_cstr c_src, c_dst;
    if (!clutch_cstr_init(&c_src, src)) return 0;
    if (!clutch_cstr_init(&c_dst, dst)) {
        clutch_cstr_free(&c_src);
        return 0;
    }

    int in_fd = open(c_src.ptr, O_RDONLY);
    if (in_fd < 0) {
        clutch_cstr_free(&c_dst);
        clutch_cstr_free(&c_src);
        return 0;
    }
    struct stat st;
    if (fstat(in_fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        close(in_fd);
        clutch_cstr_free(&c_dst);
        clutch_cstr_free(&c_src);
        return 0;
    }
    mode_t mode = st.st_mode & 0777;
    int out_fd = open(c_dst.ptr, O_WRONLY | O_CREAT, mode);
    if (out_fd < 0) {
        close(in_fd);
        clutch_cstr_free(&c_dst);
        clutch_cstr_free(&c_src);
        return 0;
    }
    struct stat dst_st;
    if (fstat(out_fd, &dst_st) != 0 || S_ISDIR(dst_st.st_mode) ||
        (st.st_dev == dst_st.st_dev && st.st_ino == dst_st.st_ino) ||
        ftruncate(out_fd, 0) != 0) {
        close(out_fd);
        close(in_fd);
        clutch_cstr_free(&c_dst);
        clutch_cstr_free(&c_src);
        return 0;
    }

    uint8_t buf[16384];
    int ok = 1;
    for (;;) {
        ssize_t r = read(in_fd, buf, sizeof(buf));
        if (r == 0) break;
        if (r < 0) {
            if (errno == EINTR) continue;
            ok = 0;
            break;
        }
        ssize_t off = 0;
        while (off < r) {
            ssize_t w = write(out_fd, buf + off, (size_t)(r - off));
            if (w < 0) {
                if (errno == EINTR) continue;
                ok = 0;
                break;
            }
            off += w;
        }
        if (!ok) break;
    }
    if (ok && fchmod(out_fd, mode) != 0) {
        ok = 0;
    }
    if (close(out_fd) != 0) ok = 0;
    close(in_fd);
    clutch_cstr_free(&c_dst);
    clutch_cstr_free(&c_src);
    return ok;
#endif
}

int32_t clutch_hardlink_or_copy(clutch_bytes_ro src, clutch_bytes_ro dst) {
    if (!src.data || src.len <= 0 || !dst.data || dst.len <= 0) return 0;

#ifdef _WIN32
    clutch_wstr w_src, w_dst;
    if (!clutch_wstr_from_slice(&w_src, src)) return 0;
    if (!clutch_wstr_from_slice(&w_dst, dst)) {
        clutch_wstr_free(&w_src);
        return 0;
    }

    DWORD src_attrs = GetFileAttributesW(w_src.ptr);
    if (src_attrs == INVALID_FILE_ATTRIBUTES || (src_attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
        clutch_wstr_free(&w_dst);
        clutch_wstr_free(&w_src);
        return 0;
    }

    DWORD dst_attrs = GetFileAttributesW(w_dst.ptr);
    if (dst_attrs != INVALID_FILE_ATTRIBUTES) {
        if ((dst_attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
            clutch_wstr_free(&w_dst);
            clutch_wstr_free(&w_src);
            return 0;
        }
        HANDLE hSrc = CreateFileW(w_src.ptr, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                  NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
        HANDLE hDst = CreateFileW(w_dst.ptr, 0, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                                  NULL, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
        int same = 0;
        if (hSrc != INVALID_HANDLE_VALUE && hDst != INVALID_HANDLE_VALUE) {
            BY_HANDLE_FILE_INFORMATION info_s, info_d;
            if (GetFileInformationByHandle(hSrc, &info_s) && GetFileInformationByHandle(hDst, &info_d)) {
                if (info_s.dwVolumeSerialNumber == info_d.dwVolumeSerialNumber &&
                    info_s.nFileIndexHigh == info_d.nFileIndexHigh &&
                    info_s.nFileIndexLow == info_d.nFileIndexLow) {
                    same = 1;
                }
            }
        }
        if (hSrc != INVALID_HANDLE_VALUE) CloseHandle(hSrc);
        if (hDst != INVALID_HANDLE_VALUE) CloseHandle(hDst);
        if (same) {
            clutch_wstr_free(&w_dst);
            clutch_wstr_free(&w_src);
            return 1;
        }
        if ((dst_attrs & FILE_ATTRIBUTE_READONLY) != 0) {
            SetFileAttributesW(w_dst.ptr, dst_attrs & ~FILE_ATTRIBUTE_READONLY);
        }
        DeleteFileW(w_dst.ptr);
    }

    BOOL linked = CreateHardLinkW(w_dst.ptr, w_src.ptr, NULL);
    clutch_wstr_free(&w_dst);
    clutch_wstr_free(&w_src);
    if (linked) return 1;
    return clutch_copy_file(src, dst);
#else
    clutch_cstr c_src, c_dst;
    if (!clutch_cstr_init(&c_src, src)) return 0;
    if (!clutch_cstr_init(&c_dst, dst)) {
        clutch_cstr_free(&c_src);
        return 0;
    }

    struct stat src_st;
    if (stat(c_src.ptr, &src_st) != 0 || !S_ISREG(src_st.st_mode)) {
        clutch_cstr_free(&c_dst);
        clutch_cstr_free(&c_src);
        return 0;
    }
    struct stat dst_st;
    if (lstat(c_dst.ptr, &dst_st) == 0) {
        if (S_ISDIR(dst_st.st_mode)) {
            clutch_cstr_free(&c_dst);
            clutch_cstr_free(&c_src);
            return 0;
        }
        if (src_st.st_dev == dst_st.st_dev && src_st.st_ino == dst_st.st_ino) {
            clutch_cstr_free(&c_dst);
            clutch_cstr_free(&c_src);
            return 1;
        }
        unlink(c_dst.ptr);
    }

    int linked = (link(c_src.ptr, c_dst.ptr) == 0);
    clutch_cstr_free(&c_dst);
    clutch_cstr_free(&c_src);
    if (linked) return 1;
    return clutch_copy_file(src, dst);
#endif
}

#ifdef _WIN32

static int clutch_win_remove_tree_w(const wchar_t *wpath) {
    DWORD attrs = GetFileAttributesW(wpath);
    if (attrs == INVALID_FILE_ATTRIBUTES) {
        DWORD err = GetLastError();
        return (err == ERROR_FILE_NOT_FOUND || err == ERROR_PATH_NOT_FOUND) ? 1 : 0;
    }
    if ((attrs & FILE_ATTRIBUTE_READONLY) != 0) {
        SetFileAttributesW(wpath, attrs & ~FILE_ATTRIBUTE_READONLY);
    }
    if ((attrs & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
        if ((attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
            return RemoveDirectoryW(wpath) ? 1 : 0;
        }
        return DeleteFileW(wpath) ? 1 : 0;
    }
    if ((attrs & FILE_ATTRIBUTE_DIRECTORY) == 0) {
        return DeleteFileW(wpath) ? 1 : 0;
    }

    size_t plen = wcslen(wpath);
    wchar_t *pat = (wchar_t *)malloc((plen + 3) * sizeof(wchar_t));
    if (!pat) return 0;
    memcpy(pat, wpath, plen * sizeof(wchar_t));
    size_t pos = plen;
    if (pos > 0 && pat[pos - 1] != L'\\' && pat[pos - 1] != L'/') {
        pat[pos++] = L'\\';
    }
    pat[pos++] = L'*';
    pat[pos] = L'\0';

    WIN32_FIND_DATAW fd;
    HANDLE hFind = FindFirstFileW(pat, &fd);
    free(pat);

    int ok = 1;
    if (hFind != INVALID_HANDLE_VALUE) {
        do {
            if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
            size_t flen = wcslen(fd.cFileName);
            wchar_t *child = (wchar_t *)malloc((plen + 1 + flen + 1) * sizeof(wchar_t));
            if (!child) {
                ok = 0;
                break;
            }
            memcpy(child, wpath, plen * sizeof(wchar_t));
            size_t cpos = plen;
            if (cpos > 0 && child[cpos - 1] != L'\\' && child[cpos - 1] != L'/') {
                child[cpos++] = L'\\';
            }
            memcpy(child + cpos, fd.cFileName, (flen + 1) * sizeof(wchar_t));
            if (!clutch_win_remove_tree_w(child)) ok = 0;
            free(child);
        } while (FindNextFileW(hFind, &fd));
        FindClose(hFind);
    }
    if (!RemoveDirectoryW(wpath)) ok = 0;
    return ok;
}

#else

static int clutch_posix_remove_tree(const char *cpath) {
    struct stat st;
    if (lstat(cpath, &st) != 0) {
        return errno == ENOENT ? 1 : 0;
    }
    if (!S_ISDIR(st.st_mode)) {
        return unlink(cpath) == 0 ? 1 : 0;
    }
    DIR *d = opendir(cpath);
    if (!d) return 0;
    int ok = 1;
    size_t plen = strlen(cpath);
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        size_t flen = strlen(ent->d_name);
        char *child = (char *)malloc(plen + 1 + flen + 1);
        if (!child) {
            ok = 0;
            break;
        }
        memcpy(child, cpath, plen);
        size_t pos = plen;
        if (pos > 0 && child[pos - 1] != '/') child[pos++] = '/';
        memcpy(child + pos, ent->d_name, flen + 1);
        if (!clutch_posix_remove_tree(child)) ok = 0;
        free(child);
    }
    closedir(d);
    if (rmdir(cpath) != 0) ok = 0;
    return ok;
}

#endif

int32_t clutch_remove_tree(clutch_bytes_ro path) {
    if (!path.data || path.len <= 0) return 0;

#ifdef _WIN32
    clutch_wstr w_path;
    if (!clutch_wstr_from_slice(&w_path, path)) return 0;
    int ok = clutch_win_remove_tree_w(w_path.ptr);
    clutch_wstr_free(&w_path);
    return ok;
#else
    clutch_cstr c_path;
    if (!clutch_cstr_init(&c_path, path)) return 0;
    int ok = clutch_posix_remove_tree(c_path.ptr);
    clutch_cstr_free(&c_path);
    return ok;
#endif
}

#ifndef _WIN32

static char *clutch_posix_clean_lexical(const char *abs_in) {
    size_t n = strlen(abs_in);
    char *out = (char *)malloc(n + 2);
    if (!out) return NULL;
    size_t out_len = 0;
    out[out_len++] = '/';

    size_t i = 0;
    while (i < n) {
        while (i < n && abs_in[i] == '/') i++;
        if (i >= n) break;
        size_t start = i;
        while (i < n && abs_in[i] != '/') i++;
        size_t seg_len = i - start;
        if (seg_len == 1 && abs_in[start] == '.') {
            continue;
        }
        if (seg_len == 2 && abs_in[start] == '.' && abs_in[start + 1] == '.') {
            if (out_len > 1) {
                out_len--;
                while (out_len > 1 && out[out_len - 1] != '/') out_len--;
                if (out_len > 1) out_len--;
                if (out_len == 0) out[out_len++] = '/';
            }
            continue;
        }
        if (out_len > 1) out[out_len++] = '/';
        memcpy(out + out_len, abs_in + start, seg_len);
        out_len += seg_len;
    }
    out[out_len] = '\0';
    return out;
}

#endif

int32_t clutch_abs_path(clutch_bytes_ro path, clutch_bytes_rw fast_buf,
                        int64_t *out_len, uint64_t *out_handle) {
    *out_len = 0;
    *out_handle = 0;
    if (!path.data || path.len <= 0) return 0;

#ifdef _WIN32
    clutch_wstr w_in;
    if (!clutch_wstr_from_slice(&w_in, path)) return 0;

    wchar_t stk[CLUTCH_STACK_CAP];
    wchar_t *w_abs = stk;
    DWORD rn = GetFullPathNameW(w_in.ptr, CLUTCH_STACK_CAP, w_abs, NULL);
    if (rn == 0) {
        clutch_wstr_free(&w_in);
        return 0;
    }
    if (rn >= CLUTCH_STACK_CAP) {
        w_abs = (wchar_t *)malloc((size_t)rn * sizeof(wchar_t));
        if (!w_abs) {
            clutch_wstr_free(&w_in);
            return 0;
        }
        DWORD rn2 = GetFullPathNameW(w_in.ptr, rn, w_abs, NULL);
        if (rn2 == 0 || rn2 >= rn) {
            free(w_abs);
            clutch_wstr_free(&w_in);
            return 0;
        }
        rn = rn2;
    }
    clutch_wstr_free(&w_in);

    clutch_dynbuf db;
    clutch_dynbuf_init(&db);
    int ok = clutch_dynbuf_append_wide(&db, w_abs, (int)rn);
    if (w_abs != stk) free(w_abs);
    if (!ok) {
        clutch_dynbuf_free(&db);
        return 0;
    }
    return clutch_deliver_dynbuf(&db, fast_buf, out_len, out_handle);
#else
    clutch_cstr c_in;
    if (!clutch_cstr_init(&c_in, path)) return 0;
    char *resolved = realpath(c_in.ptr, NULL);
    if (!resolved) {
        if (c_in.ptr[0] == '/') {
            resolved = clutch_posix_clean_lexical(c_in.ptr);
        } else {
            size_t cap = CLUTCH_STACK_CAP;
            char *cwd = (char *)malloc(cap);
            while (cwd && getcwd(cwd, cap) == NULL) {
                if (errno != ERANGE || cap >= 65536) {
                    free(cwd);
                    cwd = NULL;
                    break;
                }
                cap *= 2;
                char *next = (char *)realloc(cwd, cap);
                if (!next) {
                    free(cwd);
                    cwd = NULL;
                    break;
                }
                cwd = next;
            }
            if (cwd) {
                size_t clen = strlen(cwd);
                char *joined = (char *)malloc(clen + 1 + c_in.len + 1);
                if (joined) {
                    memcpy(joined, cwd, clen);
                    joined[clen] = '/';
                    memcpy(joined + clen + 1, c_in.ptr, c_in.len + 1);
                    resolved = clutch_posix_clean_lexical(joined);
                    free(joined);
                }
                free(cwd);
            }
        }
    }
    clutch_cstr_free(&c_in);
    if (!resolved) return 0;
    int ok = clutch_deliver_bytes((const uint8_t *)resolved, strlen(resolved),
                                  fast_buf, out_len, out_handle);
    free(resolved);
    return ok;
#endif
}

typedef struct {
    char **items;
    size_t count;
    size_t cap;
} clutch_str_list;

static int clutch_str_list_push(clutch_str_list *list, const char *s, size_t len) {
    if (list->count == list->cap) {
        size_t next = list->cap ? list->cap * 2 : 64;
        char **p = (char **)realloc(list->items, next * sizeof(char *));
        if (!p) return 0;
        list->items = p;
        list->cap = next;
    }
    char *copy = (char *)malloc(len + 1);
    if (!copy) return 0;
    memcpy(copy, s, len);
    copy[len] = '\0';
    list->items[list->count++] = copy;
    return 1;
}

static void clutch_str_list_free(clutch_str_list *list) {
    for (size_t i = 0; i < list->count; i++) {
        free(list->items[i]);
    }
    free(list->items);
    list->items = NULL;
    list->count = 0;
    list->cap = 0;
}

static int clutch_cmp_cstr_bytewise(const void *a, const void *b) {
    const unsigned char *sa = *(const unsigned char *const *)a;
    const unsigned char *sb = *(const unsigned char *const *)b;
    while (*sa && *sa == *sb) {
        sa++;
        sb++;
    }
    if (*sa < *sb) return -1;
    if (*sa > *sb) return 1;
    return 0;
}

#ifdef _WIN32

static int clutch_win_walk_rec(const wchar_t *dir_w, size_t dir_wlen,
                               const char *rel_prefix, size_t rel_len,
                               clutch_str_list *out) {
    wchar_t *pat = (wchar_t *)malloc((dir_wlen + 3) * sizeof(wchar_t));
    if (!pat) return 0;
    memcpy(pat, dir_w, dir_wlen * sizeof(wchar_t));
    size_t ppos = dir_wlen;
    if (ppos > 0 && pat[ppos - 1] != L'\\' && pat[ppos - 1] != L'/') {
        pat[ppos++] = L'\\';
    }
    pat[ppos++] = L'*';
    pat[ppos] = L'\0';

    WIN32_FIND_DATAW fd;
    HANDLE hFind = FindFirstFileW(pat, &fd);
    free(pat);
    if (hFind == INVALID_HANDLE_VALUE) {
        DWORD err = GetLastError();
        return (err == ERROR_NO_MORE_FILES || err == ERROR_FILE_NOT_FOUND) ? 1 : 0;
    }

    int ok = 1;
    do {
        if (wcscmp(fd.cFileName, L".") == 0 || wcscmp(fd.cFileName, L"..") == 0) continue;
        int name_wlen = (int)wcslen(fd.cFileName);
        int name_ulen = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, fd.cFileName, name_wlen,
                                            NULL, 0, NULL, NULL);
        if (name_ulen <= 0) {
            ok = 0;
            break;
        }
        char name_stk[CLUTCH_STACK_CAP];
        char *name_u = ((size_t)name_ulen + 1 <= CLUTCH_STACK_CAP)
                           ? name_stk
                           : (char *)malloc((size_t)name_ulen + 1);
        if (!name_u) {
            ok = 0;
            break;
        }
        WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, fd.cFileName, name_wlen,
                            name_u, name_ulen, NULL, NULL);
        name_u[name_ulen] = '\0';

        int is_dir = (fd.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0;
        int is_reparse = (fd.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0;

        if (is_dir) {
            if (!is_reparse && !clutch_is_ignored_walk_dir(name_u)) {
                size_t next_rel_len = rel_len ? (rel_len + 1 + (size_t)name_ulen) : (size_t)name_ulen;
                char *next_rel = (char *)malloc(next_rel_len + 1);
                wchar_t *next_dir = (wchar_t *)malloc((dir_wlen + 1 + (size_t)name_wlen + 1) * sizeof(wchar_t));
                if (!next_rel || !next_dir) {
                    free(next_rel);
                    free(next_dir);
                    if (name_u != name_stk) free(name_u);
                    ok = 0;
                    break;
                }
                if (rel_len > 0) {
                    memcpy(next_rel, rel_prefix, rel_len);
                    next_rel[rel_len] = '/';
                    memcpy(next_rel + rel_len + 1, name_u, (size_t)name_ulen + 1);
                } else {
                    memcpy(next_rel, name_u, (size_t)name_ulen + 1);
                }
                memcpy(next_dir, dir_w, dir_wlen * sizeof(wchar_t));
                size_t nd_pos = dir_wlen;
                if (nd_pos > 0 && next_dir[nd_pos - 1] != L'\\' && next_dir[nd_pos - 1] != L'/') {
                    next_dir[nd_pos++] = L'\\';
                }
                memcpy(next_dir + nd_pos, fd.cFileName, ((size_t)name_wlen + 1) * sizeof(wchar_t));
                nd_pos += (size_t)name_wlen;

                if (!clutch_win_walk_rec(next_dir, nd_pos, next_rel, next_rel_len, out)) {
                    ok = 0;
                }
                free(next_rel);
                free(next_dir);
            }
        } else {
            size_t next_rel_len = rel_len ? (rel_len + 1 + (size_t)name_ulen) : (size_t)name_ulen;
            char *next_rel = (char *)malloc(next_rel_len + 1);
            if (!next_rel) {
                if (name_u != name_stk) free(name_u);
                ok = 0;
                break;
            }
            if (rel_len > 0) {
                memcpy(next_rel, rel_prefix, rel_len);
                next_rel[rel_len] = '/';
                memcpy(next_rel + rel_len + 1, name_u, (size_t)name_ulen + 1);
            } else {
                memcpy(next_rel, name_u, (size_t)name_ulen + 1);
            }
            if (!clutch_str_list_push(out, next_rel, next_rel_len)) ok = 0;
            free(next_rel);
        }

        if (name_u != name_stk) free(name_u);
        if (!ok) break;
    } while (FindNextFileW(hFind, &fd));

    FindClose(hFind);
    return ok;
}

#else

static int clutch_posix_walk_rec(const char *dir_c, size_t dir_len,
                                 const char *rel_prefix, size_t rel_len,
                                 clutch_str_list *out) {
    DIR *d = opendir(dir_c);
    if (!d) return 0;

    int ok = 1;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0) continue;
        size_t flen = strlen(ent->d_name);
        char *child = (char *)malloc(dir_len + 1 + flen + 1);
        if (!child) {
            ok = 0;
            break;
        }
        memcpy(child, dir_c, dir_len);
        size_t cpos = dir_len;
        if (cpos > 0 && child[cpos - 1] != '/') child[cpos++] = '/';
        memcpy(child + cpos, ent->d_name, flen + 1);
        cpos += flen;

        struct stat st;
        if (lstat(child, &st) != 0) {
            free(child);
            continue;
        }

        if (S_ISDIR(st.st_mode)) {
            if (!clutch_is_ignored_walk_dir(ent->d_name)) {
                size_t next_rel_len = rel_len ? (rel_len + 1 + flen) : flen;
                char *next_rel = (char *)malloc(next_rel_len + 1);
                if (!next_rel) {
                    free(child);
                    ok = 0;
                    break;
                }
                if (rel_len > 0) {
                    memcpy(next_rel, rel_prefix, rel_len);
                    next_rel[rel_len] = '/';
                    memcpy(next_rel + rel_len + 1, ent->d_name, flen + 1);
                } else {
                    memcpy(next_rel, ent->d_name, flen + 1);
                }
                if (!clutch_posix_walk_rec(child, cpos, next_rel, next_rel_len, out)) ok = 0;
                free(next_rel);
            }
        } else if (S_ISREG(st.st_mode) || S_ISLNK(st.st_mode)) {
            struct stat target_st;
            if (S_ISLNK(st.st_mode) && stat(child, &target_st) == 0 && S_ISDIR(target_st.st_mode)) {
                free(child);
                continue;
            }
            size_t next_rel_len = rel_len ? (rel_len + 1 + flen) : flen;
            char *next_rel = (char *)malloc(next_rel_len + 1);
            if (!next_rel) {
                free(child);
                ok = 0;
                break;
            }
            if (rel_len > 0) {
                memcpy(next_rel, rel_prefix, rel_len);
                next_rel[rel_len] = '/';
                memcpy(next_rel + rel_len + 1, ent->d_name, flen + 1);
            } else {
                memcpy(next_rel, ent->d_name, flen + 1);
            }
            if (!clutch_str_list_push(out, next_rel, next_rel_len)) ok = 0;
            free(next_rel);
        }

        free(child);
        if (!ok) break;
    }

    closedir(d);
    return ok;
}

#endif

int32_t clutch_walk_files(clutch_bytes_ro root, clutch_bytes_rw fast_buf,
                          int64_t *out_len, uint64_t *out_handle) {
    *out_len = 0;
    *out_handle = 0;
    if (!root.data || root.len <= 0) return 0;

    clutch_str_list list;
    list.items = NULL;
    list.count = 0;
    list.cap = 0;

#ifdef _WIN32
    clutch_wstr w_root;
    if (!clutch_wstr_from_slice(&w_root, root)) return 0;
    DWORD attrs = GetFileAttributesW(w_root.ptr);
    if (attrs == INVALID_FILE_ATTRIBUTES || (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0) {
        clutch_wstr_free(&w_root);
        return 0;
    }
    int ok = clutch_win_walk_rec(w_root.ptr, w_root.len, "", 0, &list);
    clutch_wstr_free(&w_root);
#else
    clutch_cstr c_root;
    if (!clutch_cstr_init(&c_root, root)) return 0;
    struct stat st;
    if (stat(c_root.ptr, &st) != 0 || !S_ISDIR(st.st_mode)) {
        clutch_cstr_free(&c_root);
        return 0;
    }
    int ok = clutch_posix_walk_rec(c_root.ptr, c_root.len, "", 0, &list);
    clutch_cstr_free(&c_root);
#endif

    if (!ok) {
        clutch_str_list_free(&list);
        return 0;
    }

    if (list.count > 1) {
        qsort(list.items, list.count, sizeof(char *), clutch_cmp_cstr_bytewise);
    }

    clutch_dynbuf db;
    clutch_dynbuf_init(&db);
    for (size_t i = 0; i < list.count; i++) {
        size_t slen = strlen(list.items[i]);
        if (!clutch_dynbuf_append(&db, list.items[i], slen) ||
            !clutch_dynbuf_push(&db, '\n')) {
            clutch_dynbuf_free(&db);
            clutch_str_list_free(&list);
            return 0;
        }
    }
    clutch_str_list_free(&list);
    return clutch_deliver_dynbuf(&db, fast_buf, out_len, out_handle);
}

static uint16_t clutch_u16_le(const uint8_t *p) {
    return (uint16_t)((uint16_t)p[0] | ((uint16_t)p[1] << 8));
}

static uint32_t clutch_u32_le(const uint8_t *p) {
    return (uint32_t)p[0] |
           ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) |
           ((uint32_t)p[3] << 24);
}

static uint64_t clutch_u64_le(const uint8_t *p) {
    return (uint64_t)clutch_u32_le(p) | ((uint64_t)clutch_u32_le(p + 4) << 32);
}

static uint16_t clutch_u16_be(const uint8_t *p) {
    return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

static uint32_t clutch_u32_be(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) |
           ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8) |
           (uint32_t)p[3];
}

static uint64_t clutch_u64_be(const uint8_t *p) {
    return ((uint64_t)clutch_u32_be(p) << 32) | (uint64_t)clutch_u32_be(p + 4);
}

static uint16_t clutch_u16_end(const uint8_t *p, int le) {
    return le ? clutch_u16_le(p) : clutch_u16_be(p);
}

static uint32_t clutch_u32_end(const uint8_t *p, int le) {
    return le ? clutch_u32_le(p) : clutch_u32_be(p);
}

static uint64_t clutch_u64_end(const uint8_t *p, int le) {
    return le ? clutch_u64_le(p) : clutch_u64_be(p);
}

static int clutch_add_i64_checked(int64_t *acc, uint64_t add) {
    if (add > (uint64_t)INT64_MAX) return 0;
    if (*acc > INT64_MAX - (int64_t)add) return 0;
    *acc += (int64_t)add;
    return 1;
}

static int clutch_seek_read(FILE *f, uint64_t off, uint8_t *dst, size_t n) {
    if (n == 0) return 1;
    if (off > (uint64_t)INT64_MAX) return 0;
#ifdef _WIN32
    if (_fseeki64(f, (int64_t)off, SEEK_SET) != 0) return 0;
#else
    off_t pos = (off_t)off;
    if ((uint64_t)pos != off || fseeko(f, pos, SEEK_SET) != 0) return 0;
#endif
    return fread(dst, 1, n, f) == n;
}

static int clutch_parse_elf64(FILE *f, uint64_t fsize, const uint8_t *hdr,
                              int64_t *text_bytes, int64_t *rodata_bytes, int64_t *data_bytes) {
    if (fsize < 64) return 0;
    if (hdr[4] != 2) return 0; /* ELFCLASS64 */
    if (hdr[5] != 1 && hdr[5] != 2) return 0;
    int le = (hdr[5] == 1);

    uint64_t shoff = clutch_u64_end(hdr + 40, le);
    uint16_t shentsize = clutch_u16_end(hdr + 58, le);
    uint64_t shnum = clutch_u16_end(hdr + 60, le);

    if (shoff == 0) {
        return shnum == 0 ? 1 : 0;
    }
    if (shentsize < 64 || shoff > fsize) return 0;

    if (shnum == 0) {
        if (shentsize > fsize - shoff) return 0;
        uint8_t sh0[64];
        if (!clutch_seek_read(f, shoff, sh0, sizeof(sh0))) return 0;
        shnum = clutch_u64_end(sh0 + 32, le);
    }

    if (shnum > (fsize - shoff) / (uint64_t)shentsize) return 0;

    const uint64_t shf_write = 0x1ULL;
    const uint64_t shf_alloc = 0x2ULL;
    const uint64_t shf_exec = 0x4ULL;

    for (uint64_t i = 0; i < shnum; i++) {
        uint8_t sh[64];
        uint64_t off = shoff + i * (uint64_t)shentsize;
        if (!clutch_seek_read(f, off, sh, sizeof(sh))) return 0;

        uint64_t flags = clutch_u64_end(sh + 8, le);
        uint64_t size = clutch_u64_end(sh + 32, le);
        if ((flags & shf_alloc) == 0) continue;

        if ((flags & shf_exec) != 0) {
            if (!clutch_add_i64_checked(text_bytes, size)) return 0;
        } else if ((flags & shf_write) == 0) {
            if (!clutch_add_i64_checked(rodata_bytes, size)) return 0;
        } else {
            if (!clutch_add_i64_checked(data_bytes, size)) return 0;
        }
    }
    return 1;
}

static int clutch_parse_macho64(FILE *f, uint64_t fsize, const uint8_t *hdr, int le,
                                int64_t *text_bytes, int64_t *rodata_bytes, int64_t *data_bytes) {
    if (fsize < 32) return 0;
    uint32_t ncmds = clutch_u32_end(hdr + 16, le);
    uint32_t sizeofcmds = clutch_u32_end(hdr + 20, le);
    if ((uint64_t)sizeofcmds > fsize - 32) return 0;

    uint64_t cmd_off = 32;
    uint64_t cmds_end = 32 + (uint64_t)sizeofcmds;

    for (uint32_t c = 0; c < ncmds; c++) {
        if (cmd_off + 8 > cmds_end) return 0;
        uint8_t lch[8];
        if (!clutch_seek_read(f, cmd_off, lch, sizeof(lch))) return 0;

        uint32_t cmd = clutch_u32_end(lch, le);
        uint32_t cmdsize = clutch_u32_end(lch + 4, le);
        if (cmdsize < 8 || (uint64_t)cmdsize > cmds_end - cmd_off) return 0;

        if (cmd == 0x19u) { /* LC_SEGMENT_64 */
            if (cmdsize < 72) return 0;
            uint8_t seg[72];
            if (!clutch_seek_read(f, cmd_off, seg, sizeof(seg))) return 0;
            uint32_t nsects = clutch_u32_end(seg + 64, le);
            if ((uint64_t)nsects > ((uint64_t)cmdsize - 72) / 80) return 0;

            for (uint32_t s = 0; s < nsects; s++) {
                uint8_t sec[80];
                uint64_t sec_off = cmd_off + 72 + (uint64_t)s * 80;
                if (!clutch_seek_read(f, sec_off, sec, sizeof(sec))) return 0;

                const char *sectname = (const char *)sec;
                const char *segname = (const char *)(sec + 16);
                uint64_t size = clutch_u64_end(sec + 40, le);
                uint32_t flags = clutch_u32_end(sec + 64, le);

                if ((flags & 0x02000000u) != 0) continue; /* S_ATTR_DEBUG */
                if (strncmp(segname, "__DWARF", 16) == 0 ||
                    strncmp(segname, "__LD", 16) == 0) {
                    continue;
                }

                if ((flags & 0x80000400u) != 0 || strncmp(sectname, "__text", 16) == 0) {
                    if (!clutch_add_i64_checked(text_bytes, size)) return 0;
                } else if (strncmp(segname, "__TEXT", 16) == 0 ||
                           strncmp(segname, "__DATA_CONST", 16) == 0) {
                    if (!clutch_add_i64_checked(rodata_bytes, size)) return 0;
                } else if (strncmp(segname, "__DATA", 16) == 0) {
                    if (!clutch_add_i64_checked(data_bytes, size)) return 0;
                }
            }
        }
        cmd_off += (uint64_t)cmdsize;
    }
    return 1;
}

static int clutch_is_known_coff_machine(uint16_t machine) {
    switch (machine) {
        case 0x014Cu: /* I386 */
        case 0x0166u: /* R4000 */
        case 0x01C0u: /* ARM */
        case 0x01C4u: /* ARMNT */
        case 0x01F0u: /* POWERPC */
        case 0x0200u: /* IA64 */
        case 0x5032u: /* RISCV32 */
        case 0x5064u: /* RISCV64 */
        case 0x5128u: /* RISCV128 */
        case 0x8664u: /* AMD64 */
        case 0xAA64u: /* ARM64 */
            return 1;
        default:
            return 0;
    }
}

static int clutch_coff_should_skip_name(const char *name) {
    return strncmp(name, ".debug", 6) == 0 ||
           strncmp(name, ".drectve", 8) == 0 ||
           strncmp(name, ".llvm", 5) == 0;
}

static int clutch_parse_coff(FILE *f, uint64_t fsize, const uint8_t *hdr20,
                             int64_t *text_bytes, int64_t *rodata_bytes, int64_t *data_bytes) {
    static const uint8_t bigobj_uuid[16] = {
        0xC7, 0xA1, 0xBA, 0xD1, 0xEE, 0xBA, 0xA9, 0x4B,
        0xAF, 0x20, 0xFA, 0xF6, 0x6A, 0xA4, 0xDC, 0xB8
    };

    uint16_t sig1 = clutch_u16_le(hdr20);
    uint16_t sig2 = clutch_u16_le(hdr20 + 2);

    uint64_t sect_off = 0;
    uint32_t num_sects = 0;
    uint64_t sym_off = 0;
    uint32_t num_syms = 0;
    uint64_t sym_size = 18;

    if (sig1 == 0x0000u && sig2 == 0xFFFFu) {
        if (fsize < 56) return 0;
        uint8_t bh[56];
        if (!clutch_seek_read(f, 0, bh, sizeof(bh))) return 0;
        uint16_t ver = clutch_u16_le(bh + 4);
        uint16_t machine = clutch_u16_le(bh + 6);
        if (ver < 2 || !clutch_is_known_coff_machine(machine)) return 0;
        if (memcmp(bh + 12, bigobj_uuid, 16) != 0) return 0;
        sect_off = 56;
        num_sects = clutch_u32_le(bh + 44);
        sym_off = (uint64_t)clutch_u32_le(bh + 48);
        num_syms = clutch_u32_le(bh + 52);
        sym_size = 20;
    } else {
        if (!clutch_is_known_coff_machine(sig1)) return 0;
        num_sects = (uint32_t)sig2;
        sym_off = (uint64_t)clutch_u32_le(hdr20 + 8);
        num_syms = clutch_u32_le(hdr20 + 12);
        uint16_t opt_sz = clutch_u16_le(hdr20 + 16);
        if ((uint64_t)opt_sz > fsize - 20) return 0;
        sect_off = 20 + (uint64_t)opt_sz;
        sym_size = 18;
    }

    if ((uint64_t)num_sects > (fsize - sect_off) / 40) return 0;

    uint64_t strtab_off = 0;
    uint64_t strtab_avail = 0;
    if (sym_off != 0) {
        if (sym_off > fsize) return 0;
        if ((uint64_t)num_syms > (fsize - sym_off) / sym_size) return 0;
        uint64_t candidate = sym_off + (uint64_t)num_syms * sym_size;
        if (candidate + 4 <= fsize) {
            uint8_t sz4[4];
            if (clutch_seek_read(f, candidate, sz4, sizeof(sz4))) {
                uint32_t st_sz = clutch_u32_le(sz4);
                if (st_sz >= 4) {
                    uint64_t max_rem = fsize - candidate;
                    strtab_off = candidate;
                    strtab_avail = (uint64_t)st_sz < max_rem ? (uint64_t)st_sz : max_rem;
                }
            }
        }
    }

    const uint32_t scn_cnt_code = 0x00000020u;
    const uint32_t scn_cnt_init = 0x00000040u;
    const uint32_t scn_cnt_uninit = 0x00000080u;
    const uint32_t scn_lnk_info = 0x00000200u;
    const uint32_t scn_lnk_remove = 0x00000800u;
    const uint32_t scn_mem_discard = 0x02000000u;
    const uint32_t scn_mem_exec = 0x20000000u;
    const uint32_t scn_mem_write = 0x80000000u;

    for (uint32_t i = 0; i < num_sects; i++) {
        uint8_t sh[40];
        if (!clutch_seek_read(f, sect_off + (uint64_t)i * 40, sh, sizeof(sh))) return 0;

        char name[64];
        memset(name, 0, sizeof(name));
        if (sh[0] == '/') {
            uint64_t str_off = 0;
            int has_digit = 0;
            int valid_off = 1;
            for (int k = 1; k < 8 && sh[k] != '\0'; k++) {
                if (sh[k] < '0' || sh[k] > '9') {
                    valid_off = 0;
                    break;
                }
                has_digit = 1;
                str_off = str_off * 10 + (uint64_t)(sh[k] - '0');
            }
            if (valid_off && has_digit && strtab_avail >= 4 &&
                str_off >= 4 && str_off < strtab_avail) {
                uint64_t rem = strtab_avail - str_off;
                size_t want = rem < (sizeof(name) - 1) ? (size_t)rem : (sizeof(name) - 1);
                if (!clutch_seek_read(f, strtab_off + str_off, (uint8_t *)name, want)) {
                    memset(name, 0, sizeof(name));
                } else {
                    name[want] = '\0';
                }
            }
        } else {
            memcpy(name, sh, 8);
            name[8] = '\0';
        }

        uint32_t raw_size = clutch_u32_le(sh + 16);
        uint32_t chars = clutch_u32_le(sh + 36);

        if ((chars & (scn_mem_discard | scn_lnk_remove | scn_lnk_info)) != 0) continue;
        if (clutch_coff_should_skip_name(name)) continue;

        if ((chars & (scn_cnt_code | scn_mem_exec)) != 0) {
            if (!clutch_add_i64_checked(text_bytes, (uint64_t)raw_size)) return 0;
        } else if ((chars & scn_cnt_init) != 0 && (chars & scn_mem_write) == 0) {
            if (!clutch_add_i64_checked(rodata_bytes, (uint64_t)raw_size)) return 0;
        } else if ((chars & (scn_cnt_init | scn_cnt_uninit)) != 0 && (chars & scn_mem_write) != 0) {
            if (!clutch_add_i64_checked(data_bytes, (uint64_t)raw_size)) return 0;
        }
    }
    return 1;
}

int32_t clutch_read_obj_sections(clutch_bytes_ro path, int64_t *text_bytes,
                                 int64_t *rodata_bytes, int64_t *data_bytes) {
    *text_bytes = 0;
    *rodata_bytes = 0;
    *data_bytes = 0;
    if (!path.data || path.len <= 0) return 0;

    FILE *f = NULL;
    uint64_t fsize = 0;

#ifdef _WIN32
    clutch_wstr w_path;
    if (!clutch_wstr_from_slice(&w_path, path)) return 0;
    DWORD attrs = GetFileAttributesW(w_path.ptr);
    if (attrs == INVALID_FILE_ATTRIBUTES || (attrs & FILE_ATTRIBUTE_DIRECTORY) != 0) {
        clutch_wstr_free(&w_path);
        return 0;
    }
    f = _wfopen(w_path.ptr, L"rb");
    clutch_wstr_free(&w_path);
    if (!f) return 0;
    if (_fseeki64(f, 0, SEEK_END) != 0) {
        fclose(f);
        return 0;
    }
    int64_t end_pos = _ftelli64(f);
    if (end_pos < 20) {
        fclose(f);
        return 0;
    }
    fsize = (uint64_t)end_pos;
#else
    clutch_cstr c_path;
    if (!clutch_cstr_init(&c_path, path)) return 0;
    f = fopen(c_path.ptr, "rb");
    clutch_cstr_free(&c_path);
    if (!f) return 0;
    struct stat st;
    if (fstat(fileno(f), &st) != 0 || !S_ISREG(st.st_mode) || st.st_size < 20) {
        fclose(f);
        return 0;
    }
    fsize = (uint64_t)st.st_size;
#endif

    uint8_t hdr[64];
    size_t hdr_read = fsize >= 64 ? 64 : (size_t)fsize;
    if (!clutch_seek_read(f, 0, hdr, hdr_read)) {
        fclose(f);
        return 0;
    }

    int ok = 0;
    if (hdr_read >= 64 && hdr[0] == 0x7Fu && hdr[1] == 'E' && hdr[2] == 'L' && hdr[3] == 'F') {
        ok = clutch_parse_elf64(f, fsize, hdr, text_bytes, rodata_bytes, data_bytes);
    } else if (hdr_read >= 32 && clutch_u32_le(hdr) == 0xFEEDFACFu) {
        ok = clutch_parse_macho64(f, fsize, hdr, 1, text_bytes, rodata_bytes, data_bytes);
    } else if (hdr_read >= 32 && clutch_u32_le(hdr) == 0xCFFAEDFEu) {
        ok = clutch_parse_macho64(f, fsize, hdr, 0, text_bytes, rodata_bytes, data_bytes);
    } else if (hdr_read >= 20) {
        ok = clutch_parse_coff(f, fsize, hdr, text_bytes, rodata_bytes, data_bytes);
    }

    fclose(f);
    if (!ok) {
        *text_bytes = 0;
        *rodata_bytes = 0;
        *data_bytes = 0;
    }
    return ok;
}
