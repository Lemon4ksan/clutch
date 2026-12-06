// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// shim/proc.c - Portable C11 subprocess, parallel pool, RSS, and host environment shims.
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
#include <psapi.h>
#include <wctype.h>
#else
#include <errno.h>
#include <fcntl.h>
#include <sys/resource.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#ifdef __APPLE__
#include <mach-o/dyld.h>
#include <mach/mach.h>
#endif
#endif

int64_t clutch_proc_buf_read(uint64_t handle, int64_t offset, clutch_bytes_rw dst) {
    return clutch_read_dynbuf_chunk(handle, offset, dst);
}

void clutch_proc_buf_free(uint64_t handle) {
    clutch_free_dynbuf_handle(handle);
}

typedef struct {
    char *storage;
    char **argv;
    int argc;
} clutch_argv;

static void clutch_argv_free(clutch_argv *a) {
    if (a->storage) free(a->storage);
    if (a->argv) free(a->argv);
    a->storage = NULL;
    a->argv = NULL;
    a->argc = 0;
}

static int clutch_argv_parse(clutch_bytes_ro argv_nul, clutch_argv *out) {
    out->storage = NULL;
    out->argv = NULL;
    out->argc = 0;
    if (!argv_nul.data || argv_nul.len <= 0) return 0;

    size_t len = (size_t)argv_nul.len;
    out->storage = (char *)malloc(len + 1);
    if (!out->storage) return 0;
    memcpy(out->storage, argv_nul.data, len);
    out->storage[len] = '\0';

    size_t max_args = 1;
    for (size_t i = 0; i < len; i++) {
        if (out->storage[i] == '\0') max_args++;
    }
    out->argv = (char **)malloc((max_args + 1) * sizeof(char *));
    if (!out->argv) {
        clutch_argv_free(out);
        return 0;
    }

    size_t pos = 0;
    int argc = 0;
    while (pos < len) {
        out->argv[argc++] = out->storage + pos;
        while (pos < len && out->storage[pos] != '\0') pos++;
        pos++;
    }
    if (argc == 0 || out->argv[0][0] == '\0') {
        clutch_argv_free(out);
        return 0;
    }
    out->argv[argc] = NULL;
    out->argc = argc;
    return 1;
}

#ifdef _WIN32

static int clutch_win_arg_needs_quotes(const char *arg) {
    if (arg[0] == '\0') return 1;
    for (size_t i = 0; arg[i] != '\0'; i++) {
        char c = arg[i];
        if (c == ' ' || c == '\t' || c == '\n' || c == '\v' || c == '"') {
            return 1;
        }
    }
    return 0;
}

static int clutch_win_append_quoted_arg(clutch_dynbuf *cmd, const char *arg, int is_first) {
    if (!is_first) {
        if (!clutch_dynbuf_push(cmd, ' ')) return 0;
    }
    if (!clutch_win_arg_needs_quotes(arg)) {
        return clutch_dynbuf_append(cmd, arg, strlen(arg));
    }
    if (!clutch_dynbuf_push(cmd, '"')) return 0;
    size_t bs = 0;
    for (size_t i = 0; arg[i] != '\0'; i++) {
        char c = arg[i];
        if (c == '\\') {
            bs++;
        } else if (c == '"') {
            for (size_t k = 0; k < bs * 2 + 1; k++) {
                if (!clutch_dynbuf_push(cmd, '\\')) return 0;
            }
            if (!clutch_dynbuf_push(cmd, '"')) return 0;
            bs = 0;
        } else {
            for (size_t k = 0; k < bs; k++) {
                if (!clutch_dynbuf_push(cmd, '\\')) return 0;
            }
            if (!clutch_dynbuf_push(cmd, (uint8_t)c)) return 0;
            bs = 0;
        }
    }
    for (size_t k = 0; k < bs * 2; k++) {
        if (!clutch_dynbuf_push(cmd, '\\')) return 0;
    }
    return clutch_dynbuf_push(cmd, '"');
}

static int clutch_win_build_wcmd(const clutch_argv *av, clutch_wstr *out_wcmd) {
    clutch_dynbuf cmd;
    clutch_dynbuf_init(&cmd);
    for (int i = 0; i < av->argc; i++) {
        if (!clutch_win_append_quoted_arg(&cmd, av->argv[i], i == 0)) {
            clutch_dynbuf_free(&cmd);
            return 0;
        }
    }
    clutch_bytes_ro ro = { cmd.data, (int64_t)cmd.len };
    int ok = clutch_wstr_from_slice(out_wcmd, ro);
    clutch_dynbuf_free(&cmd);
    if (!ok || out_wcmd->len >= 32768) {
        clutch_wstr_free(out_wcmd);
        return 0;
    }
    return 1;
}

#endif

int32_t clutch_exec_argv_passthrough(clutch_bytes_ro argv_nul) {
    clutch_argv av;
    if (!clutch_argv_parse(argv_nul, &av)) return -1;

#ifdef _WIN32
    clutch_wstr w_cmd;
    if (!clutch_win_build_wcmd(&av, &w_cmd)) {
        clutch_argv_free(&av);
        return -1;
    }
    clutch_argv_free(&av);

    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    memset(&si, 0, sizeof(si));
    memset(&pi, 0, sizeof(pi));
    si.cb = (DWORD)sizeof(si);

    if (!CreateProcessW(NULL, w_cmd.ptr, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi)) {
        clutch_wstr_free(&w_cmd);
        return -1;
    }
    clutch_wstr_free(&w_cmd);

    WaitForSingleObject(pi.hProcess, INFINITE);
    DWORD exit_code = 1;
    GetExitCodeProcess(pi.hProcess, &exit_code);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    return (int32_t)exit_code;
#else
    int err_pipe[2];
    if (pipe(err_pipe) != 0) {
        clutch_argv_free(&av);
        return -1;
    }
    if (fcntl(err_pipe[1], F_SETFD, FD_CLOEXEC) != 0) {
        close(err_pipe[0]);
        close(err_pipe[1]);
        clutch_argv_free(&av);
        return -1;
    }

    pid_t pid = fork();
    if (pid < 0) {
        close(err_pipe[0]);
        close(err_pipe[1]);
        clutch_argv_free(&av);
        return -1;
    }
    if (pid == 0) {
        close(err_pipe[0]);
        execvp(av.argv[0], av.argv);
        uint8_t marker = 1;
        ssize_t wr = write(err_pipe[1], &marker, 1);
        (void)wr;
        _exit(127);
    }
    clutch_argv_free(&av);
    close(err_pipe[1]);

    uint8_t err_byte = 0;
    ssize_t er = 0;
    do {
        er = read(err_pipe[0], &err_byte, 1);
    } while (er < 0 && errno == EINTR);
    close(err_pipe[0]);

    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) return -1;
    }
    if (er > 0) return -1;
    if (WIFEXITED(status)) return (int32_t)WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return (int32_t)(128 + WTERMSIG(status));
    return -1;
#endif
}

int32_t clutch_exec_argv_capture(clutch_bytes_ro argv_nul, clutch_bytes_rw fast_buf,
                                 int64_t *out_len, uint64_t *out_handle) {
    *out_len = 0;
    *out_handle = 0;

    clutch_argv av;
    if (!clutch_argv_parse(argv_nul, &av)) return -1;

#ifdef _WIN32
    clutch_wstr w_cmd;
    if (!clutch_win_build_wcmd(&av, &w_cmd)) {
        clutch_argv_free(&av);
        return -1;
    }
    clutch_argv_free(&av);

    SECURITY_ATTRIBUTES sa;
    memset(&sa, 0, sizeof(sa));
    sa.nLength = (DWORD)sizeof(sa);
    sa.bInheritHandle = TRUE;

    HANDLE hRead = NULL;
    HANDLE hWrite = NULL;
    if (!CreatePipe(&hRead, &hWrite, &sa, 0)) {
        clutch_wstr_free(&w_cmd);
        return -1;
    }
    SetHandleInformation(hRead, HANDLE_FLAG_INHERIT, 0);

    HANDLE hNulIn = CreateFileW(L"NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                                &sa, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (hNulIn == INVALID_HANDLE_VALUE) {
        CloseHandle(hRead);
        CloseHandle(hWrite);
        clutch_wstr_free(&w_cmd);
        return -1;
    }

    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    memset(&si, 0, sizeof(si));
    memset(&pi, 0, sizeof(pi));
    si.cb = (DWORD)sizeof(si);
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdInput = hNulIn;
    si.hStdOutput = hWrite;
    si.hStdError = hWrite;

    BOOL ok = CreateProcessW(NULL, w_cmd.ptr, NULL, NULL, TRUE, 0, NULL, NULL, &si, &pi);
    CloseHandle(hWrite);
    CloseHandle(hNulIn);
    clutch_wstr_free(&w_cmd);

    if (!ok) {
        CloseHandle(hRead);
        return -1;
    }

    clutch_dynbuf db;
    clutch_dynbuf_init(&db);
    uint8_t buf[8192];
    DWORD got = 0;
    while (ReadFile(hRead, buf, (DWORD)sizeof(buf), &got, NULL) && got > 0) {
        if (!clutch_dynbuf_append(&db, buf, (size_t)got)) {
            clutch_dynbuf_free(&db);
            CloseHandle(hRead);
            WaitForSingleObject(pi.hProcess, INFINITE);
            CloseHandle(pi.hThread);
            CloseHandle(pi.hProcess);
            return -1;
        }
    }
    CloseHandle(hRead);

    WaitForSingleObject(pi.hProcess, INFINITE);
    DWORD exit_code = 1;
    GetExitCodeProcess(pi.hProcess, &exit_code);
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);

    if (!clutch_deliver_dynbuf(&db, fast_buf, out_len, out_handle)) {
        return -1;
    }
    return (int32_t)exit_code;
#else
    int out_pipe[2];
    int err_pipe[2];
    if (pipe(out_pipe) != 0) {
        clutch_argv_free(&av);
        return -1;
    }
    if (pipe(err_pipe) != 0) {
        close(out_pipe[0]);
        close(out_pipe[1]);
        clutch_argv_free(&av);
        return -1;
    }
    if (fcntl(err_pipe[1], F_SETFD, FD_CLOEXEC) != 0) {
        close(out_pipe[0]);
        close(out_pipe[1]);
        close(err_pipe[0]);
        close(err_pipe[1]);
        clutch_argv_free(&av);
        return -1;
    }

    pid_t pid = fork();
    if (pid < 0) {
        close(out_pipe[0]);
        close(out_pipe[1]);
        close(err_pipe[0]);
        close(err_pipe[1]);
        clutch_argv_free(&av);
        return -1;
    }
    if (pid == 0) {
        close(out_pipe[0]);
        close(err_pipe[0]);
        int devnull = open("/dev/null", O_RDONLY);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            if (devnull > STDERR_FILENO) close(devnull);
        }
        dup2(out_pipe[1], STDOUT_FILENO);
        dup2(out_pipe[1], STDERR_FILENO);
        if (out_pipe[1] > STDERR_FILENO) close(out_pipe[1]);
        execvp(av.argv[0], av.argv);
        uint8_t marker = 1;
        ssize_t wr = write(err_pipe[1], &marker, 1);
        (void)wr;
        _exit(127);
    }

    clutch_argv_free(&av);
    close(out_pipe[1]);
    close(err_pipe[1]);

    clutch_dynbuf db;
    clutch_dynbuf_init(&db);
    uint8_t buf[8192];
    for (;;) {
        ssize_t got = read(out_pipe[0], buf, sizeof(buf));
        if (got > 0) {
            if (!clutch_dynbuf_append(&db, buf, (size_t)got)) {
                clutch_dynbuf_free(&db);
                close(out_pipe[0]);
                close(err_pipe[0]);
                int st = 0;
                waitpid(pid, &st, 0);
                return -1;
            }
        } else if (got == 0) {
            break;
        } else if (errno != EINTR) {
            break;
        }
    }
    close(out_pipe[0]);

    uint8_t err_byte = 0;
    ssize_t er = 0;
    do {
        er = read(err_pipe[0], &err_byte, 1);
    } while (er < 0 && errno == EINTR);
    close(err_pipe[0]);

    int status = 0;
    while (waitpid(pid, &status, 0) < 0) {
        if (errno != EINTR) {
            clutch_dynbuf_free(&db);
            return -1;
        }
    }
    if (er > 0) {
        clutch_dynbuf_free(&db);
        return -1;
    }
    if (!clutch_deliver_dynbuf(&db, fast_buf, out_len, out_handle)) {
        return -1;
    }
    if (WIFEXITED(status)) return (int32_t)WEXITSTATUS(status);
    if (WIFSIGNALED(status)) return (int32_t)(128 + WTERMSIG(status));
    return -1;
#endif
}

typedef struct {
    int32_t active;
#ifdef _WIN32
    HANDLE hProc;
    LARGE_INTEGER start_qpc;
#else
    pid_t pid;
    struct timespec start_ts;
#endif
} clutch_pool_slot;

static clutch_pool_slot *g_pool = NULL;
static int32_t g_pool_cap = 0;
static int32_t g_pool_active = 0;

int32_t clutch_pool_init(int32_t max_slots) {
    if (max_slots <= 0 || max_slots > 1024) return 0;

    if (g_pool) {
        for (int32_t i = 0; i < g_pool_cap; i++) {
            if (g_pool[i].active) {
#ifdef _WIN32
                WaitForSingleObject(g_pool[i].hProc, INFINITE);
                CloseHandle(g_pool[i].hProc);
#else
                int st = 0;
                while (waitpid(g_pool[i].pid, &st, 0) < 0 && errno == EINTR) {}
#endif
                g_pool[i].active = 0;
            }
        }
        free(g_pool);
        g_pool = NULL;
        g_pool_cap = 0;
        g_pool_active = 0;
    }

    g_pool = (clutch_pool_slot *)calloc((size_t)max_slots, sizeof(clutch_pool_slot));
    if (!g_pool) return 0;
    g_pool_cap = max_slots;
    g_pool_active = 0;
    return 1;
}

int32_t clutch_pool_spawn(int32_t slot, clutch_bytes_ro argv_nul,
                          clutch_bytes_ro out_path, clutch_bytes_ro cwd) {
    if (!g_pool || slot < 0 || slot >= g_pool_cap || g_pool[slot].active) return 0;

    clutch_argv av;
    if (!clutch_argv_parse(argv_nul, &av)) return 0;

#ifdef _WIN32
    clutch_wstr w_cmd;
    if (!clutch_win_build_wcmd(&av, &w_cmd)) {
        clutch_argv_free(&av);
        return 0;
    }
    clutch_argv_free(&av);

    clutch_wstr w_out;
    if (!clutch_wstr_from_slice(&w_out, out_path)) {
        clutch_wstr_free(&w_cmd);
        return 0;
    }
    clutch_wstr w_cwd;
    if (!clutch_wstr_from_slice(&w_cwd, cwd)) {
        clutch_wstr_free(&w_out);
        clutch_wstr_free(&w_cmd);
        return 0;
    }

    SECURITY_ATTRIBUTES sa;
    memset(&sa, 0, sizeof(sa));
    sa.nLength = (DWORD)sizeof(sa);
    sa.bInheritHandle = TRUE;

    const wchar_t *out_target = (out_path.len > 0) ? w_out.ptr : L"NUL";
    DWORD disp = (out_path.len > 0) ? CREATE_ALWAYS : OPEN_EXISTING;
    HANDLE hOut = CreateFileW(out_target, GENERIC_WRITE,
                              FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                              &sa, disp, FILE_ATTRIBUTE_NORMAL, NULL);
    if (hOut == INVALID_HANDLE_VALUE) {
        clutch_wstr_free(&w_cwd);
        clutch_wstr_free(&w_out);
        clutch_wstr_free(&w_cmd);
        return 0;
    }

    HANDLE hNulIn = CreateFileW(L"NUL", GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE,
                                &sa, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, NULL);
    if (hNulIn == INVALID_HANDLE_VALUE) {
        CloseHandle(hOut);
        clutch_wstr_free(&w_cwd);
        clutch_wstr_free(&w_out);
        clutch_wstr_free(&w_cmd);
        return 0;
    }

    STARTUPINFOW si;
    PROCESS_INFORMATION pi;
    memset(&si, 0, sizeof(si));
    memset(&pi, 0, sizeof(pi));
    si.cb = (DWORD)sizeof(si);
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdInput = hNulIn;
    si.hStdOutput = hOut;
    si.hStdError = hOut;

    const wchar_t *cwd_ptr = (cwd.len > 0) ? w_cwd.ptr : NULL;
    QueryPerformanceCounter(&g_pool[slot].start_qpc);
    BOOL ok = CreateProcessW(NULL, w_cmd.ptr, NULL, NULL, TRUE, 0, NULL, cwd_ptr, &si, &pi);

    CloseHandle(hNulIn);
    CloseHandle(hOut);
    clutch_wstr_free(&w_cwd);
    clutch_wstr_free(&w_out);
    clutch_wstr_free(&w_cmd);

    if (!ok) return 0;

    CloseHandle(pi.hThread);
    g_pool[slot].hProc = pi.hProcess;
    g_pool[slot].active = 1;
    g_pool_active++;
    return 1;
#else
    clutch_cstr c_out;
    if (!clutch_cstr_init(&c_out, out_path)) {
        clutch_argv_free(&av);
        return 0;
    }
    clutch_cstr c_cwd;
    if (!clutch_cstr_init(&c_cwd, cwd)) {
        clutch_cstr_free(&c_out);
        clutch_argv_free(&av);
        return 0;
    }

    const char *target = (out_path.len > 0) ? c_out.ptr : "/dev/null";
    int out_flags = (out_path.len > 0) ? (O_WRONLY | O_CREAT | O_TRUNC) : O_WRONLY;
    int out_fd = open(target, out_flags, 0644);
    clutch_cstr_free(&c_out);
    if (out_fd < 0) {
        clutch_cstr_free(&c_cwd);
        clutch_argv_free(&av);
        return 0;
    }

    int err_pipe[2];
    if (pipe(err_pipe) != 0) {
        close(out_fd);
        clutch_cstr_free(&c_cwd);
        clutch_argv_free(&av);
        return 0;
    }
    if (fcntl(err_pipe[1], F_SETFD, FD_CLOEXEC) != 0) {
        close(err_pipe[0]);
        close(err_pipe[1]);
        close(out_fd);
        clutch_cstr_free(&c_cwd);
        clutch_argv_free(&av);
        return 0;
    }

    struct timespec start_ts;
    clock_gettime(CLOCK_MONOTONIC, &start_ts);

    pid_t pid = fork();
    if (pid < 0) {
        close(err_pipe[0]);
        close(err_pipe[1]);
        close(out_fd);
        clutch_cstr_free(&c_cwd);
        clutch_argv_free(&av);
        return 0;
    }
    if (pid == 0) {
        close(err_pipe[0]);
        if (cwd.len > 0) {
            if (chdir(c_cwd.ptr) != 0) {
                uint8_t marker = 1;
                ssize_t wr = write(err_pipe[1], &marker, 1);
                (void)wr;
                _exit(127);
            }
        }
        int devnull = open("/dev/null", O_RDONLY);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            if (devnull > STDERR_FILENO) close(devnull);
        }
        dup2(out_fd, STDOUT_FILENO);
        dup2(out_fd, STDERR_FILENO);
        if (out_fd > STDERR_FILENO) close(out_fd);
        execvp(av.argv[0], av.argv);
        uint8_t marker = 1;
        ssize_t wr = write(err_pipe[1], &marker, 1);
        (void)wr;
        _exit(127);
    }

    close(out_fd);
    clutch_cstr_free(&c_cwd);
    clutch_argv_free(&av);
    close(err_pipe[1]);

    uint8_t err_byte = 0;
    ssize_t er = 0;
    do {
        er = read(err_pipe[0], &err_byte, 1);
    } while (er < 0 && errno == EINTR);
    close(err_pipe[0]);

    if (er > 0) {
        int st = 0;
        while (waitpid(pid, &st, 0) < 0 && errno == EINTR) {}
        return 0;
    }

    g_pool[slot].pid = pid;
    g_pool[slot].start_ts = start_ts;
    g_pool[slot].active = 1;
    g_pool_active++;
    return 1;
#endif
}

int32_t clutch_pool_wait_any(int32_t *out_exit, int64_t *out_rss_kb, int64_t *out_elapsed_ms) {
    *out_exit = 0;
    *out_rss_kb = 0;
    *out_elapsed_ms = 0;
    if (!g_pool || g_pool_active <= 0) return -1;

#ifdef _WIN32
    HANDLE stk_handles[MAXIMUM_WAIT_OBJECTS];
    int32_t stk_slots[MAXIMUM_WAIT_OBJECTS];
    HANDLE *handles = stk_handles;
    int32_t *slots = stk_slots;
    if (g_pool_active > MAXIMUM_WAIT_OBJECTS) {
        handles = (HANDLE *)malloc((size_t)g_pool_active * sizeof(HANDLE));
        slots = (int32_t *)malloc((size_t)g_pool_active * sizeof(int32_t));
        if (!handles || !slots) {
            if (handles != stk_handles) free(handles);
            if (slots != stk_slots) free(slots);
            return -1;
        }
    }

    int32_t n = 0;
    for (int32_t i = 0; i < g_pool_cap && n < g_pool_active; i++) {
        if (g_pool[i].active) {
            handles[n] = g_pool[i].hProc;
            slots[n] = i;
            n++;
        }
    }
    if (n == 0) {
        if (handles != stk_handles) free(handles);
        if (slots != stk_slots) free(slots);
        return -1;
    }

    int32_t finished_slot = -1;
    if (n <= MAXIMUM_WAIT_OBJECTS) {
        DWORD res = WaitForMultipleObjects((DWORD)n, handles, FALSE, INFINITE);
        if ((res - WAIT_OBJECT_0) < (DWORD)n) {
            finished_slot = slots[res - WAIT_OBJECT_0];
        }
    } else {
        while (finished_slot < 0) {
            for (int32_t off = 0; off < n; off += MAXIMUM_WAIT_OBJECTS) {
                int32_t chunk = n - off;
                if (chunk > MAXIMUM_WAIT_OBJECTS) chunk = MAXIMUM_WAIT_OBJECTS;
                DWORD res = WaitForMultipleObjects((DWORD)chunk, handles + off, FALSE, 10);
                if ((res - WAIT_OBJECT_0) < (DWORD)chunk) {
                    finished_slot = slots[off + (int32_t)(res - WAIT_OBJECT_0)];
                    break;
                }
                if (res == WAIT_FAILED) {
                    if (handles != stk_handles) free(handles);
                    if (slots != stk_slots) free(slots);
                    return -1;
                }
            }
        }
    }

    if (handles != stk_handles) free(handles);
    if (slots != stk_slots) free(slots);
    if (finished_slot < 0) return -1;

    LARGE_INTEGER now_qpc, freq;
    QueryPerformanceCounter(&now_qpc);
    QueryPerformanceFrequency(&freq);
    int64_t elapsed_ms = 0;
    if (freq.QuadPart > 0 && now_qpc.QuadPart >= g_pool[finished_slot].start_qpc.QuadPart) {
        int64_t diff = now_qpc.QuadPart - g_pool[finished_slot].start_qpc.QuadPart;
        elapsed_ms = (diff / freq.QuadPart) * 1000LL +
                     ((diff % freq.QuadPart) * 1000LL) / freq.QuadPart;
    }

    HANDLE hProc = g_pool[finished_slot].hProc;
    DWORD exit_code = 1;
    GetExitCodeProcess(hProc, &exit_code);

    PROCESS_MEMORY_COUNTERS pmc;
    memset(&pmc, 0, sizeof(pmc));
    pmc.cb = (DWORD)sizeof(pmc);
    int64_t rss_kb = 0;
    if (GetProcessMemoryInfo(hProc, &pmc, (DWORD)sizeof(pmc))) {
        rss_kb = (int64_t)(pmc.PeakWorkingSetSize / 1024);
    }

    CloseHandle(hProc);
    g_pool[finished_slot].hProc = NULL;
    g_pool[finished_slot].active = 0;
    g_pool_active--;

    *out_exit = (int32_t)exit_code;
    *out_rss_kb = rss_kb;
    *out_elapsed_ms = elapsed_ms;
    return finished_slot;
#else
    while (g_pool_active > 0) {
        int status = 0;
        struct rusage ru;
        memset(&ru, 0, sizeof(ru));
        pid_t pid = wait4(-1, &status, 0, &ru);
        if (pid < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        int32_t found = -1;
        for (int32_t i = 0; i < g_pool_cap; i++) {
            if (g_pool[i].active && g_pool[i].pid == pid) {
                found = i;
                break;
            }
        }
        if (found < 0) continue;

        struct timespec now_ts;
        clock_gettime(CLOCK_MONOTONIC, &now_ts);
        int64_t elapsed_ms = (int64_t)(now_ts.tv_sec - g_pool[found].start_ts.tv_sec) * 1000LL +
                             (int64_t)(now_ts.tv_nsec - g_pool[found].start_ts.tv_nsec) / 1000000LL;
        if (elapsed_ms < 0) elapsed_ms = 0;

        int32_t rc = -1;
        if (WIFEXITED(status)) rc = (int32_t)WEXITSTATUS(status);
        else if (WIFSIGNALED(status)) rc = (int32_t)(128 + WTERMSIG(status));

#ifdef __APPLE__
        int64_t rss_kb = (int64_t)(ru.ru_maxrss / 1024);
#else
        int64_t rss_kb = (int64_t)ru.ru_maxrss;
#endif
        if (rss_kb < 0) rss_kb = 0;

        g_pool[found].pid = 0;
        g_pool[found].active = 0;
        g_pool_active--;

        *out_exit = rc;
        *out_rss_kb = rss_kb;
        *out_elapsed_ms = elapsed_ms;
        return found;
    }
    return -1;
#endif
}

int32_t clutch_cpu_count(void) {
#ifdef _WIN32
    SYSTEM_INFO si;
    GetSystemInfo(&si);
    return (int32_t)(si.dwNumberOfProcessors > 0 ? si.dwNumberOfProcessors : 1);
#else
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    return (int32_t)(n > 0 ? n : 1);
#endif
}

int64_t clutch_avail_mem_mb(void) {
#ifdef _WIN32
    MEMORYSTATUSEX st;
    memset(&st, 0, sizeof(st));
    st.dwLength = (DWORD)sizeof(st);
    if (!GlobalMemoryStatusEx(&st)) return 0;
    return (int64_t)(st.ullAvailPhys / (1024ULL * 1024ULL));
#elif defined(__linux__)
    FILE *f = fopen("/proc/meminfo", "r");
    if (!f) return 0;
    char line[256];
    int64_t mb = 0;
    while (fgets(line, sizeof(line), f) != NULL) {
        if (strncmp(line, "MemAvailable:", 13) == 0) {
            unsigned long long kb = 0;
            if (sscanf(line + 13, "%llu", &kb) == 1) {
                mb = (int64_t)(kb / 1024ULL);
            }
            break;
        }
    }
    fclose(f);
    return mb;
#elif defined(__APPLE__)
    vm_size_t page_sz = 0;
    mach_port_t host = mach_host_self();
    vm_statistics64_data_t vm;
    mach_msg_type_number_t cnt = HOST_VM_INFO64_COUNT;
    if (host_page_size(host, &page_sz) == KERN_SUCCESS &&
        host_statistics64(host, HOST_VM_INFO64, (host_info64_t)&vm, &cnt) == KERN_SUCCESS) {
        uint64_t avail_pages = (uint64_t)vm.free_count + (uint64_t)vm.inactive_count;
        return (int64_t)((avail_pages * (uint64_t)page_sz) / (1024ULL * 1024ULL));
    }
    long pages = sysconf(_SC_PHYS_PAGES);
    long ps = sysconf(_SC_PAGESIZE);
    if (pages <= 0 || ps <= 0) return 0;
    return (int64_t)(((uint64_t)pages * (uint64_t)ps) / (1024ULL * 1024ULL));
#else
    return 0;
#endif
}

int32_t clutch_host_os(void) {
#if defined(_WIN32)
    return 1;
#elif defined(__linux__)
    return 2;
#elif defined(__APPLE__)
    return 3;
#else
    return 0;
#endif
}

int32_t clutch_setenv(clutch_bytes_ro key, clutch_bytes_ro val) {
    if (!key.data || key.len <= 0) return 0;
    if (memchr(key.data, '=', (size_t)key.len) != NULL) return 0;

#ifdef _WIN32
    clutch_wstr w_key, w_val;
    if (!clutch_wstr_from_slice(&w_key, key)) return 0;
    if (!clutch_wstr_from_slice(&w_val, val)) {
        clutch_wstr_free(&w_key);
        return 0;
    }
    BOOL ok = SetEnvironmentVariableW(w_key.ptr, w_val.ptr);
    if (ok) {
        size_t eq_len = w_key.len + 1 + w_val.len + 1;
        wchar_t eq_stk[CLUTCH_STACK_CAP];
        wchar_t *eq_buf = (eq_len <= CLUTCH_STACK_CAP) ? eq_stk : (wchar_t *)malloc(eq_len * sizeof(wchar_t));
        if (eq_buf) {
            memcpy(eq_buf, w_key.ptr, w_key.len * sizeof(wchar_t));
            eq_buf[w_key.len] = L'=';
            memcpy(eq_buf + w_key.len + 1, w_val.ptr, (w_val.len + 1) * sizeof(wchar_t));
            _wputenv(eq_buf);
            if (eq_buf != eq_stk) free(eq_buf);
        }
    }
    clutch_wstr_free(&w_val);
    clutch_wstr_free(&w_key);
    return ok ? 1 : 0;
#else
    clutch_cstr c_key, c_val;
    if (!clutch_cstr_init(&c_key, key)) return 0;
    if (!clutch_cstr_init(&c_val, val)) {
        clutch_cstr_free(&c_key);
        return 0;
    }
    int rc = setenv(c_key.ptr, c_val.ptr, 1);
    clutch_cstr_free(&c_val);
    clutch_cstr_free(&c_key);
    return rc == 0 ? 1 : 0;
#endif
}

int64_t clutch_pid(void) {
#ifdef _WIN32
    return (int64_t)GetCurrentProcessId();
#else
    return (int64_t)getpid();
#endif
}

int32_t clutch_self_exe(clutch_bytes_rw fast_buf, int64_t *out_len, uint64_t *out_handle) {
    *out_len = 0;
    *out_handle = 0;

#ifdef _WIN32
    DWORD cap = CLUTCH_STACK_CAP;
    wchar_t stk[CLUTCH_STACK_CAP];
    wchar_t *wbuf = stk;
    DWORD len = 0;
    for (;;) {
        len = GetModuleFileNameW(NULL, wbuf, cap);
        if (len == 0) {
            if (wbuf != stk) free(wbuf);
            return 0;
        }
        if (len < cap - 1) break;
        if (cap >= 65536) {
            if (wbuf != stk) free(wbuf);
            return 0;
        }
        DWORD next_cap = cap * 2;
        wchar_t *next = (wchar_t *)malloc((size_t)next_cap * sizeof(wchar_t));
        if (!next) {
            if (wbuf != stk) free(wbuf);
            return 0;
        }
        if (wbuf != stk) free(wbuf);
        wbuf = next;
        cap = next_cap;
    }
    clutch_dynbuf db;
    clutch_dynbuf_init(&db);
    int ok = clutch_dynbuf_append_wide(&db, wbuf, (int)len);
    if (wbuf != stk) free(wbuf);
    if (!ok) {
        clutch_dynbuf_free(&db);
        return 0;
    }
    return clutch_deliver_dynbuf(&db, fast_buf, out_len, out_handle);
#elif defined(__linux__)
    size_t cap = CLUTCH_STACK_CAP;
    char stk[CLUTCH_STACK_CAP];
    char *buf = stk;
    ssize_t len = 0;
    for (;;) {
        len = readlink("/proc/self/exe", buf, cap);
        if (len < 0) {
            if (buf != stk) free(buf);
            return 0;
        }
        if ((size_t)len < cap) break;
        if (cap >= 65536) {
            if (buf != stk) free(buf);
            return 0;
        }
        size_t next_cap = cap * 2;
        char *next = (char *)malloc(next_cap);
        if (!next) {
            if (buf != stk) free(buf);
            return 0;
        }
        if (buf != stk) free(buf);
        buf = next;
        cap = next_cap;
    }
    int ok = clutch_deliver_bytes((const uint8_t *)buf, (size_t)len, fast_buf, out_len, out_handle);
    if (buf != stk) free(buf);
    return ok;
#elif defined(__APPLE__)
    uint32_t sz = CLUTCH_STACK_CAP;
    char stk[CLUTCH_STACK_CAP];
    char *buf = stk;
    if (_NSGetExecutablePath(buf, &sz) != 0) {
        if (sz > 65536) return 0;
        buf = (char *)malloc(sz);
        if (!buf) return 0;
        if (_NSGetExecutablePath(buf, &sz) != 0) {
            free(buf);
            return 0;
        }
    }
    char *resolved = realpath(buf, NULL);
    if (buf != stk) free(buf);
    if (!resolved) return 0;
    int ok = clutch_deliver_bytes((const uint8_t *)resolved, strlen(resolved),
                                  fast_buf, out_len, out_handle);
    free(resolved);
    return ok;
#else
    (void)fast_buf;
    return 0;
#endif
}

#ifdef _WIN32

static wchar_t *clutch_win_fullpath_alloc(const wchar_t *in_path, size_t *out_len) {
    wchar_t tmp[CLUTCH_STACK_CAP];
    DWORD rn = GetFullPathNameW(in_path, CLUTCH_STACK_CAP, tmp, NULL);
    if (rn == 0) return NULL;
    if (rn < CLUTCH_STACK_CAP) {
        wchar_t *res = (wchar_t *)malloc(((size_t)rn + 1) * sizeof(wchar_t));
        if (!res) return NULL;
        memcpy(res, tmp, ((size_t)rn + 1) * sizeof(wchar_t));
        *out_len = (size_t)rn;
        return res;
    }
    wchar_t *res = (wchar_t *)malloc((size_t)rn * sizeof(wchar_t));
    if (!res) return NULL;
    DWORD rn2 = GetFullPathNameW(in_path, rn, res, NULL);
    if (rn2 == 0 || rn2 >= rn) {
        free(res);
        return NULL;
    }
    *out_len = (size_t)rn2;
    return res;
}

static wchar_t *clutch_win_norm_dir_alloc(const wchar_t *dir, size_t *out_len) {
    size_t len = 0;
    wchar_t *p = clutch_win_fullpath_alloc(dir, &len);
    if (!p) return NULL;
    for (size_t i = 0; i < len; i++) {
        if (p[i] == L'\\') p[i] = L'/';
    }
    while (len > 1 && p[len - 1] == L'/') {
        if (len == 3 && p[1] == L':') break;
        p[--len] = L'\0';
    }
    *out_len = len;
    return p;
}

static int clutch_win_is_under_skip(const wchar_t *dir, const wchar_t *norm_skip, size_t skip_len) {
    if (!norm_skip || skip_len == 0) return 0;
    size_t dlen = 0;
    wchar_t *ndir = clutch_win_norm_dir_alloc(dir, &dlen);
    if (!ndir) return 0;
    int match = 0;
    if (dlen >= skip_len) {
        int eq = 1;
        for (size_t i = 0; i < skip_len; i++) {
            if (towlower((wint_t)ndir[i]) != towlower((wint_t)norm_skip[i])) {
                eq = 0;
                break;
            }
        }
        if (eq) {
            if (dlen == skip_len) match = 1;
            else if (norm_skip[skip_len - 1] == L'/' || ndir[skip_len] == L'/') match = 1;
        }
    }
    free(ndir);
    return match;
}

static int clutch_win_is_regular_file(const wchar_t *path) {
    DWORD a = GetFileAttributesW(path);
    return a != INVALID_FILE_ATTRIBUTES && (a & FILE_ATTRIBUTE_DIRECTORY) == 0;
}

static int clutch_win_has_exec_ext(const wchar_t *name, size_t len) {
    static const wchar_t *const exts[4] = { L".exe", L".cmd", L".bat", L".com" };
    for (int e = 0; e < 4; e++) {
        if (len >= 4) {
            int eq = 1;
            for (size_t i = 0; i < 4; i++) {
                if (towlower((wint_t)name[len - 4 + i]) != (wint_t)exts[e][i]) {
                    eq = 0;
                    break;
                }
            }
            if (eq) return 1;
        }
    }
    return 0;
}

static int clutch_win_try_dir_file(const wchar_t *dir, size_t dlen, const wchar_t *name, size_t nlen,
                                   const wchar_t *ext, size_t elen, wchar_t **out_full, size_t *out_len) {
    int need_sep = (dlen > 0 && dir[dlen - 1] != L'\\' && dir[dlen - 1] != L'/') ? 1 : 0;
    size_t total = dlen + (size_t)need_sep + nlen + elen;
    wchar_t *cand = (wchar_t *)malloc((total + 1) * sizeof(wchar_t));
    if (!cand) return 0;
    memcpy(cand, dir, dlen * sizeof(wchar_t));
    size_t pos = dlen;
    if (need_sep) cand[pos++] = L'\\';
    memcpy(cand + pos, name, nlen * sizeof(wchar_t));
    pos += nlen;
    if (elen > 0) {
        memcpy(cand + pos, ext, elen * sizeof(wchar_t));
        pos += elen;
    }
    cand[pos] = L'\0';
    if (clutch_win_is_regular_file(cand)) {
        wchar_t *full = clutch_win_fullpath_alloc(cand, out_len);
        free(cand);
        if (full) {
            *out_full = full;
            return 1;
        }
        return 0;
    }
    free(cand);
    return 0;
}

#else

static char *clutch_posix_norm_path_alloc(const char *path, size_t *out_len) {
    char *res = realpath(path, NULL);
    if (!res) {
        size_t n = strlen(path);
        if (path[0] == '/') {
            res = (char *)malloc(n + 1);
            if (!res) return NULL;
            memcpy(res, path, n + 1);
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
            if (!cwd) return NULL;
            size_t clen = strlen(cwd);
            res = (char *)malloc(clen + 1 + n + 1);
            if (!res) {
                free(cwd);
                return NULL;
            }
            memcpy(res, cwd, clen);
            res[clen] = '/';
            memcpy(res + clen + 1, path, n + 1);
            free(cwd);
        }
    }
    size_t len = strlen(res);
    while (len > 1 && res[len - 1] == '/') {
        res[--len] = '\0';
    }
    *out_len = len;
    return res;
}

static int clutch_posix_is_under_skip(const char *dir, const char *norm_skip, size_t skip_len) {
    if (!norm_skip || skip_len == 0) return 0;
    size_t dlen = 0;
    char *ndir = clutch_posix_norm_path_alloc(dir, &dlen);
    if (!ndir) return 0;
    int match = 0;
    if (dlen >= skip_len && memcmp(ndir, norm_skip, skip_len) == 0) {
        if (dlen == skip_len) match = 1;
        else if (norm_skip[skip_len - 1] == '/' || ndir[skip_len] == '/') match = 1;
    }
    free(ndir);
    return match;
}

static int clutch_posix_is_exec_file(const char *path) {
    struct stat st;
    if (stat(path, &st) != 0) return 0;
    if (!S_ISREG(st.st_mode)) return 0;
    return access(path, X_OK) == 0;
}

#endif

int32_t clutch_find_on_path(clutch_bytes_ro name, clutch_bytes_ro skip_dir,
                            clutch_bytes_rw fast_buf, int64_t *out_len, uint64_t *out_handle) {
    *out_len = 0;
    *out_handle = 0;
    if (!name.data || name.len <= 0) return 0;

#ifdef _WIN32
    clutch_wstr w_name;
    if (!clutch_wstr_from_slice(&w_name, name)) return 0;

    wchar_t *norm_skip = NULL;
    size_t skip_len = 0;
    if (skip_dir.len > 0) {
        clutch_wstr w_skip;
        if (!clutch_wstr_from_slice(&w_skip, skip_dir)) {
            clutch_wstr_free(&w_name);
            return 0;
        }
        norm_skip = clutch_win_norm_dir_alloc(w_skip.ptr, &skip_len);
        clutch_wstr_free(&w_skip);
        if (!norm_skip) {
            clutch_wstr_free(&w_name);
            return 0;
        }
    }

    int has_sep = (wcschr(w_name.ptr, L'/') != NULL || wcschr(w_name.ptr, L'\\') != NULL);
    wchar_t *found = NULL;
    size_t found_len = 0;

    if (has_sep) {
        wchar_t *cand_full = clutch_win_fullpath_alloc(w_name.ptr, &found_len);
        if (cand_full && clutch_win_is_regular_file(cand_full)) {
            found = cand_full;
        } else {
            if (cand_full) free(cand_full);
            if (!clutch_win_has_exec_ext(w_name.ptr, w_name.len)) {
                static const wchar_t *const exts[4] = { L".exe", L".cmd", L".bat", L".com" };
                for (int e = 0; e < 4; e++) {
                    if (clutch_win_try_dir_file(L"", 0, w_name.ptr, w_name.len, exts[e], 4, &found, &found_len)) {
                        break;
                    }
                }
            }
        }
        if (found && norm_skip) {
            wchar_t *parent = (wchar_t *)malloc((found_len + 1) * sizeof(wchar_t));
            if (parent) {
                memcpy(parent, found, (found_len + 1) * sizeof(wchar_t));
                wchar_t *sl = wcsrchr(parent, L'\\');
                wchar_t *fsl = wcsrchr(parent, L'/');
                if (fsl && (!sl || fsl > sl)) sl = fsl;
                if (sl) *sl = L'\0';
                if (clutch_win_is_under_skip(parent, norm_skip, skip_len)) {
                    free(found);
                    found = NULL;
                }
                free(parent);
            }
        }
    } else {
        DWORD path_cap = CLUTCH_STACK_CAP;
        wchar_t path_stk[CLUTCH_STACK_CAP];
        wchar_t *path_buf = path_stk;
        DWORD pn = GetEnvironmentVariableW(L"PATH", path_buf, path_cap);
        if (pn >= path_cap) {
            path_buf = (wchar_t *)malloc((size_t)pn * sizeof(wchar_t));
            if (!path_buf) pn = 0;
            else pn = GetEnvironmentVariableW(L"PATH", path_buf, pn);
        }
        if (pn > 0) {
            wchar_t *cur = path_buf;
            while (*cur && !found) {
                wchar_t *semi = wcschr(cur, L';');
                size_t seg_len = semi ? (size_t)(semi - cur) : wcslen(cur);
                while (seg_len > 0 && (cur[0] == L' ' || cur[0] == L'\t')) {
                    cur++;
                    seg_len--;
                }
                while (seg_len > 0 && (cur[seg_len - 1] == L' ' || cur[seg_len - 1] == L'\t')) seg_len--;
                if (seg_len >= 2 && cur[0] == L'"' && cur[seg_len - 1] == L'"') {
                    cur++;
                    seg_len -= 2;
                }
                if (seg_len > 0) {
                    wchar_t dir_stk[CLUTCH_STACK_CAP];
                    wchar_t *dir = (seg_len + 1 <= CLUTCH_STACK_CAP)
                                       ? dir_stk
                                       : (wchar_t *)malloc((seg_len + 1) * sizeof(wchar_t));
                    if (dir) {
                        memcpy(dir, cur, seg_len * sizeof(wchar_t));
                        dir[seg_len] = L'\0';
                        if (!clutch_win_is_under_skip(dir, norm_skip, skip_len)) {
                            if (clutch_win_has_exec_ext(w_name.ptr, w_name.len)) {
                                clutch_win_try_dir_file(dir, seg_len, w_name.ptr, w_name.len, L"", 0, &found, &found_len);
                            } else {
                                static const wchar_t *const exts[4] = { L".exe", L".cmd", L".bat", L".com" };
                                for (int e = 0; e < 4; e++) {
                                    if (clutch_win_try_dir_file(dir, seg_len, w_name.ptr, w_name.len, exts[e], 4, &found, &found_len)) {
                                        break;
                                    }
                                }
                                if (!found && wcschr(w_name.ptr, L'.') != NULL) {
                                    clutch_win_try_dir_file(dir, seg_len, w_name.ptr, w_name.len, L"", 0, &found, &found_len);
                                }
                            }
                        }
                        if (dir != dir_stk) free(dir);
                    }
                }
                if (!semi) break;
                cur = semi + 1;
            }
        }
        if (path_buf != path_stk) free(path_buf);
    }

    if (norm_skip) free(norm_skip);
    clutch_wstr_free(&w_name);

    if (!found) return 0;
    clutch_dynbuf db;
    clutch_dynbuf_init(&db);
    int ok = clutch_dynbuf_append_wide(&db, found, (int)found_len);
    free(found);
    if (!ok) {
        clutch_dynbuf_free(&db);
        return 0;
    }
    return clutch_deliver_dynbuf(&db, fast_buf, out_len, out_handle);
#else
    clutch_cstr c_name;
    if (!clutch_cstr_init(&c_name, name)) return 0;

    char *norm_skip = NULL;
    size_t skip_len = 0;
    if (skip_dir.len > 0) {
        clutch_cstr c_skip;
        if (!clutch_cstr_init(&c_skip, skip_dir)) {
            clutch_cstr_free(&c_name);
            return 0;
        }
        norm_skip = clutch_posix_norm_path_alloc(c_skip.ptr, &skip_len);
        clutch_cstr_free(&c_skip);
        if (!norm_skip) {
            clutch_cstr_free(&c_name);
            return 0;
        }
    }

    char *found = NULL;
    if (strchr(c_name.ptr, '/') != NULL) {
        if (clutch_posix_is_exec_file(c_name.ptr)) {
            size_t dummy = 0;
            found = clutch_posix_norm_path_alloc(c_name.ptr, &dummy);
            if (found && norm_skip) {
                char *parent = strdup(found);
                if (parent) {
                    char *sl = strrchr(parent, '/');
                    if (sl) {
                        if (sl == parent) parent[1] = '\0';
                        else *sl = '\0';
                        if (clutch_posix_is_under_skip(parent, norm_skip, skip_len)) {
                            free(found);
                            found = NULL;
                        }
                    }
                    free(parent);
                }
            }
        }
    } else {
        const char *path_env = getenv("PATH");
        if (path_env) {
            const char *cur = path_env;
            while (*cur && !found) {
                const char *colon = strchr(cur, ':');
                size_t seg_len = colon ? (size_t)(colon - cur) : strlen(cur);
                if (seg_len > 0) {
                    char dir_stk[CLUTCH_STACK_CAP];
                    char *dir = (seg_len + 1 <= CLUTCH_STACK_CAP)
                                    ? dir_stk
                                    : (char *)malloc(seg_len + 1);
                    if (dir) {
                        memcpy(dir, cur, seg_len);
                        dir[seg_len] = '\0';
                        if (!clutch_posix_is_under_skip(dir, norm_skip, skip_len)) {
                            int need_sep = (dir[seg_len - 1] != '/') ? 1 : 0;
                            size_t clen = seg_len + (size_t)need_sep + c_name.len + 1;
                            char *cand = (char *)malloc(clen);
                            if (cand) {
                                memcpy(cand, dir, seg_len);
                                size_t pos = seg_len;
                                if (need_sep) cand[pos++] = '/';
                                memcpy(cand + pos, c_name.ptr, c_name.len + 1);
                                if (clutch_posix_is_exec_file(cand)) {
                                    size_t dummy = 0;
                                    found = clutch_posix_norm_path_alloc(cand, &dummy);
                                }
                                free(cand);
                            }
                        }
                        if (dir != dir_stk) free(dir);
                    }
                }
                if (!colon) break;
                cur = colon + 1;
            }
        }
    }

    if (norm_skip) free(norm_skip);
    clutch_cstr_free(&c_name);

    if (!found) return 0;
    int ok = clutch_deliver_bytes((const uint8_t *)found, strlen(found),
                                  fast_buf, out_len, out_handle);
    free(found);
    return ok;
#endif
}
