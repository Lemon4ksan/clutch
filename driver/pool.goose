// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Parallel C shard compiler pool with per-namespace profiles, sanitizers, ThinLTO, and caching.
namespace clutch_cli;

import std;
import os;
import core.bytes;
import core.config;
import core.path;
import split.partition;
import split.emit;
import sys.proc;
import sys.fs;
import .argv;
import .toolchain;
import .cache;
import .linker;

struct ActiveSlot {
    shard_idx: i64             = -1,
    cache_key: u8[..64]        = [],
    tmp_obj:   clutch::PathRef = clutch::PathRef { .. },
    log_path:  clutch::PathRef = clutch::PathRef { .. },
}

root struct CompileRunResult {
    path_arena:        clutch::PathOverflowArena = clutch::PathOverflowArena { .. },
    obj_paths:         clutch::PathRef[>..]      = [],
    metas:             ShardMeta[>..]            = [],
    active_sanitizers: u8[..128]                 = [],
    hits:              i64                       = 0,
    misses:            i64                       = 0,
    wall_ms:           i64                       = 0,
    peak_rss_kb:       i64                       = 0,
}

fn reset_compile_run_result(out: CompileRunResult&) {
    clutch::path_overflow_reset(out.path_arena);
    out.obj_paths.clear();
    out.metas.clear();
    out.active_sanitizers.clear();
    out.hits = 0;
    out.misses = 0;
    out.wall_ms = 0;
    out.peak_rss_kb = 0;
}

fn validate_sanitizers_for_toolchain(
    tc:      const ResolvedToolchain&,
    san_csv: const u8[:],
    err_out: u8[>..]&,
) -> bool {
    guard san_csv.len > 0 else { return true; }
    let hos = clutch_sys::host_os();
    var rem: const u8[:] = san_csv;
    while rem.len > 0 {
        let tok, rest = clutch::take_next_delim(rem, ',');
        rem = rest;
        let t = clutch::trim_ascii(tok);
        if t.len == 0 { continue; }
        if t != "address" && t != "undefined" && t != "thread" {
            err_out.append("unsupported sanitizer: ");
            err_out.append(t);
            return false;
        }
        if hos == 1 {
            if tc.abi_key[..] == "clang-cl" {
                if t == "thread" {
                    err_out.append("thread sanitizer is not supported on Windows clang-cl (requires Linux or macOS)");
                    return false;
                }
            } else if tc.abi_key[..] == "msvc" {
                if t != "address" {
                    err_out.append("only address sanitizer is supported on Windows msvc (use --cc clang-cl for UBSan, or Linux/macOS for TSan)");
                    return false;
                }
            } else {
                // MinGW gcc / mingw-clang: UBSan only unless ASan/TSan runtime exists.
                if t == "address" || t == "thread" {
                    err_out.append("sanitizer '");
                    err_out.append(t);
                    err_out.append("' is not supported on Windows MinGW/GCC (use --cc clang-cl or --cc msvc for ASan, or Linux/macOS for TSan)");
                    return false;
                }
            }
        }
    }
    return true;
}

fn set_truncated<B>(dst: B&, src: const u8[:]) {
    dst.clear();
    var lim = src.len;
    if lim > dst.cap { lim = dst.cap; }
    dst.append(src[..lim]);
}

fn format_tmp_obj_path(work_dir: const u8[:], shard_name: const u8[:], style: i32, out: u8[>..]&) {
    out.clear();
    out.append(work_dir);
    out.push('/');
    out.append(shard_name);
    out.append(".tmp.");
    clutch::append_i64(out, clutch_sys::pid());
    out.append(obj_ext_for_style(style));
}

fn merge_sanitizer_csv(dst: u8[..128]&, add_csv: const u8[:]) {
    var rem: const u8[:] = add_csv;
    while rem.len > 0 {
        let tok, rest = clutch::take_next_delim(rem, ',');
        rem = rest;
        let t = clutch::trim_ascii(tok);
        if t.len == 0 { continue; }
        if clutch::index_of(dst[..], t) >= 0 { continue; }
        if dst.len > 0 && dst.len + 1 + t.len <= dst.cap {
            dst.push(',');
            dst.append(t);
        } else if dst.len == 0 && t.len <= dst.cap {
            dst.append(t);
        }
    }
}

fn effective_opt_flag(opt_s: const u8[:], style: i32, out: u8[..16]&) {
    out.clear();
    if style == STYLE_MSVC {
        if opt_s == "O0" || opt_s == "Od" { clutch::set_bounded(out, "/Od"); }
        else if opt_s == "O1" { clutch::set_bounded(out, "/O1"); }
        else { clutch::set_bounded(out, "/O2"); }
        return;
    }
    if opt_s == "O0" || opt_s == "O1" || opt_s == "O2" || opt_s == "O3" || opt_s == "Os" || opt_s == "Oz" || opt_s == "Og" {
        out.push('-');
        out.append(opt_s);
    } else {
        clutch::set_bounded(out, "-O2");
    }
}

inline fn push_sig_arg(argv_nul: u8[>..]&, flags_sig: u8[>..]&, arg: const u8[:]) {
    push_nul_arg(argv_nul, arg);
    flags_sig.append(arg);
    flags_sig.push(' ');
}

fn build_shard_compile_argv_and_sig(
    tc:            const ResolvedToolchain&,
    cfg:           const clutch::ClutchConfig&,
    parsed_args:   const ParsedCCArgs&,
    shard:         const clutch::EmittedShard&,
    shard_c_path:  const u8[:],
    common_rt_dir: const u8[:],
    orig_c_dir:    const u8[:],
    tmp_obj_path:  const u8[:],
    eff_opt:       const u8[:],
    eff_debug:     bool,
    eff_san:       const u8[:],
    use_thin_lto:  bool,
    argv_nul:      u8[>..]&,
    flags_sig:     u8[>..]&,
) {
    argv_nul.clear();
    flags_sig.clear();

    let cc_p = clutch::path_ref_view(tc.cc_path, tc.path_arena);
    if cfg.launcher.len > 0 {
        push_nul_arg(argv_nul, cfg.launcher[..]);
    }
    push_nul_arg(argv_nul, cc_p);

    for i in tc.abi_flags.len {
        push_sig_arg(argv_nul, flags_sig, clutch::path_ref_view(tc.abi_flags[i], tc.path_arena));
    }

    var opt_flag: u8[..16] = [];
    effective_opt_flag(eff_opt, tc.style, opt_flag);
    push_sig_arg(argv_nul, flags_sig, opt_flag[..]);

    if eff_debug {
        if tc.style == STYLE_MSVC {
            push_sig_arg(argv_nul, flags_sig, "/DGS_DEBUG=1");
            push_sig_arg(argv_nul, flags_sig, "/Zi");
        } else {
            push_sig_arg(argv_nul, flags_sig, "-DGS_DEBUG=1");
            push_sig_arg(argv_nul, flags_sig, "-g");
        }
    }

    if use_thin_lto && shard.kind != clutch::SHARD_CONSTS {
        push_sig_arg(argv_nul, flags_sig, "-flto=thin");
    }

    if eff_san.len > 0 && shard.kind != clutch::SHARD_CONSTS {
        if tc.style == STYLE_MSVC {
            var rem: const u8[:] = eff_san;
            while rem.len > 0 {
                let tok, rest = clutch::take_next_delim(rem, ',');
                rem = rest;
                let t = clutch::trim_ascii(tok);
                if t == "address" {
                    push_sig_arg(argv_nul, flags_sig, "/fsanitize=address");
                } else if t == "undefined" {
                    push_sig_arg(argv_nul, flags_sig, "-fsanitize=undefined");
                }
            }
        } else {
            push_prefixed_nul_arg(argv_nul, "-fsanitize=", eff_san);
            flags_sig.append("-fsanitize=");
            flags_sig.append(eff_san);
            flags_sig.push(' ');
        }
    }

    if parsed_args.is_shared && tc.style != STYLE_MSVC && clutch_sys::host_os() != 1 {
        push_sig_arg(argv_nul, flags_sig, "-fPIC");
    }

    // Forward original non-opt/non-debug compile flags from goose.
    for i in parsed_args.compile_flags.len {
        let cf = clutch::path_ref_view(parsed_args.compile_flags[i], parsed_args.path_arena);
        if cf.len > 0 { push_sig_arg(argv_nul, flags_sig, cf); }
    }

    // Append user [toolchain].cc_flags (newline-delimited blob).
    var cc_rem: const u8[:] = cfg.cc_flags[..];
    while cc_rem.len > 0 {
        let f, rest = clutch::take_next_line(cc_rem);
        cc_rem = rest;
        if f.len > 0 { push_sig_arg(argv_nul, flags_sig, f); }
    }

    // Ensure `#include "common_rt.h"` resolves from shard dir / common_rt_dir,
    // and `#include "../../../pkg/..."` resolves from the original generated C dir
    // without polluting `flags_sig` (so shard `.o` cache stays shared across hash dirs).
    let inc_pref = if tc.style == STYLE_MSVC { "/I" } else { "-I" };
    if common_rt_dir.len > 0 {
        push_prefixed_nul_arg(argv_nul, inc_pref, common_rt_dir);
    }
    if orig_c_dir.len > 0 && orig_c_dir != common_rt_dir {
        push_prefixed_nul_arg(argv_nul, inc_pref, orig_c_dir);
    }

    if tc.style == STYLE_MSVC {
        push_nul_arg(argv_nul, "/nologo");
        push_nul_arg(argv_nul, "/c");
        push_nul_arg(argv_nul, shard_c_path);
        push_prefixed_nul_arg(argv_nul, "/Fo:", tmp_obj_path);
        if eff_debug {
            argv_nul.append("/Fd:");
            argv_nul.append(tmp_obj_path);
            argv_nul.append(".pdb");
            argv_nul.push(0);
        }
    } else {
        push_nul_arg(argv_nul, "-c");
        push_nul_arg(argv_nul, shard_c_path);
        push_nul_arg(argv_nul, "-o");
        push_nul_arg(argv_nul, tmp_obj_path);
    }
}

fn compute_worker_jobs(cfg_jobs: i64) -> i32 {
    if cfg_jobs > 0 {
        return min(cfg_jobs, 32) as i32;
    }
    let cpus = max(clutch_sys::cpu_count() as i64, 1);
    let avail = clutch_sys::avail_mem_mb();
    var cap = cpus;
    if avail > 0 {
        let ram_cap = max(1, (avail - 1024) / 512);
        cap = min(cap, ram_cap);
    }
    return min(max(cap, 1), 32) as i32;
}

fn compile_shards_parallel(
    emit:         const clutch::EmitResult&,
    tc:           const ResolvedToolchain&,
    cfg:          const clutch::ClutchConfig&,
    parsed_args:  const ParsedCCArgs&,
    profile_name: const u8[:],
    cache_root:   const u8[:],
    work_dir:     const u8[:],
    out:          CompileRunResult&,
    err_out:      u8[>..]&,
) -> bool {
    reset_compile_run_result(out);
    err_out.clear();

    let n = emit.shards.len;
    if n == 0 { return true; }

    let use_thin_lto = cfg.lto[..] == "thin";
    if use_thin_lto {
        if tc.abi_key[..] != "clang" && tc.abi_key[..] != "mingw-clang" && tc.abi_key[..] != "clang-cl" {
            err_out.append("lto = \"thin\" requires clang, mingw-clang, or clang-cl");
            return false;
        }
    }

    // Pass 1: discover union of active sanitizers across code shards (for support shards & link step).
    var union_san: u8[..128] = [];
    for &s in emit.shards {
        if s.kind != clutch::SHARD_CODE { continue; }
        let s_ns = clutch::path_ref_view(s.ns, emit.path_arena);
        var rule = clutch::ProfileRule { .. };
        if profile_name.len > 0 && clutch::resolve_ns_rule(cfg, profile_name, s_ns, rule) {
            if rule.sanitizers.len > 0 {
                guard validate_sanitizers_for_toolchain(tc, rule.sanitizers[..], err_out) else {
                    return false;
                }
                merge_sanitizer_csv(union_san, rule.sanitizers[..]);
            }
        }
    }
    clutch::set_bounded(out.active_sanitizers, union_san[..]);

    // Pre-allocate result slots so object link order is deterministic.
    for _ in n {
        out.obj_paths.push(clutch::PathRef { .. });
        out.metas.push(ShardMeta { .. });
    }

    var common_rt_dir: u8[>..] = [];
    dir_of_path(clutch::path_ref_view(emit.common_rt_path, emit.path_arena), common_rt_dir);

    var orig_c_dir: u8[>..] = [];
    if parsed_args.c_inputs.len > 0 {
        dir_of_path(clutch::path_ref_view(parsed_args.c_inputs[0], parsed_args.path_arena), orig_c_dir);
        if orig_c_dir.len == 0 { orig_c_dir.append("."); }
    }

    var miss_indices:  i64[>..]      = [];
    var miss_keys:     u8[..64][>..] = [];
    var miss_argv_off: i64[>..]      = [];
    var miss_argv_all: u8[>..]       = [];

    var key_buf:   u8[>..] = [];
    var obj_buf:   u8[>..] = [];
    var argv_buf:  u8[>..] = [];
    var flags_sig: u8[>..] = [];
    var tmp_obj:   u8[>..] = [];

    let default_opt: const u8[:] = if cfg.opt_override.len > 0 {
        cfg.opt_override[..]
    } else if parsed_args.opt_level.len > 0 {
        parsed_args.opt_level[..]
    } else {
        "O2"
    };

    // Pass 2: resolve flags per shard, check cache, queue misses.
    var i: i64 = 0;
    for &s in emit.shards {
        var eff_opt:   u8[..16]  = [];
        var eff_debug: bool      = parsed_args.debug_flag;
        var eff_san:   u8[..128] = [];
        clutch::set_bounded(eff_opt, default_opt);

        if s.kind == clutch::SHARD_CONSTS {
            eff_debug = false;
            eff_san.clear();
        } else if s.kind == clutch::SHARD_CODE {
            let s_ns = clutch::path_ref_view(s.ns, emit.path_arena);
            var rule = clutch::ProfileRule { .. };
            if profile_name.len > 0 && clutch::resolve_ns_rule(cfg, profile_name, s_ns, rule) {
                if cfg.opt_override.len == 0 && rule.opt.len > 0 {
                    clutch::set_bounded(eff_opt, rule.opt[..]);
                }
                if rule.has_debug { eff_debug = rule.debug; }
                if rule.sanitizers.len > 0 { clutch::set_bounded(eff_san, rule.sanitizers[..]); }
            }
        } else {
            // Support shards (`gs_runtime`, `gs_data`, `gs_entry`) inherit union sanitizers.
            clutch::set_bounded(eff_san, union_san[..]);
        }

        let shard_c = clutch::path_ref_view(s.c_path, emit.path_arena);
        format_tmp_obj_path(work_dir, s.name[..], tc.style, tmp_obj);

        build_shard_compile_argv_and_sig(
            tc, cfg, parsed_args, s, shard_c, common_rt_dir[..], orig_c_dir[..], tmp_obj[..],
            eff_opt[..], eff_debug, eff_san[..], use_thin_lto,
            argv_buf, flags_sig,
        );

        compute_shard_cache_key(tc.cc_id[..], flags_sig[..], emit.common_rt_sha256[..], s.content_sha256[..], key_buf);

        var cached_meta = ShardMeta { .. };
        if cache_root.len > 0 && cache_lookup(cache_root, key_buf[..], tc.style, obj_buf, cached_meta) {
            let s_ns = clutch::path_ref_view(s.ns, emit.path_arena);
            set_truncated(cached_meta.ns, s_ns);
            clutch::set_bounded(cached_meta.shard, s.name[..]);
            cached_meta.c_bytes = s.c_bytes;
            cached_meta.fn_count = s.fn_count;
            cached_meta.cache_hit = true;
            if i >= 0 && i < out.metas.len { out.metas[i] = cached_meta; }
            guard i >= 0 && i < out.obj_paths.len && clutch::path_ref_set(out.obj_paths[i], out.path_arena, obj_buf[..]) else {
                err_out.append("path overflow storing cached obj path");
                return false;
            }
            out.hits++;
        } else {
            miss_indices.push(i);
            var k64: u8[..64] = [];
            clutch::set_bounded(k64, key_buf[..]);
            miss_keys.push(k64);
            miss_argv_off.push(miss_argv_all.len);
            miss_argv_all.append(argv_buf[..]);
            out.misses++;
        }
        i++;
    }

    if miss_indices.len == 0 {
        return true;
    }
    miss_argv_off.push(miss_argv_all.len);

    guard clutch_sys::mkdir_p(work_dir) else {
        err_out.append("cannot create compile work dir: ");
        err_out.append(work_dir);
        return false;
    }

    let max_workers = min(compute_worker_jobs(cfg.jobs) as i64, miss_indices.len) as i32;
    guard clutch_sys::pool_init(max_workers) else {
        err_out.append("failed to initialize compiler worker pool");
        return false;
    }

    var slot_arena = clutch::PathOverflowArena { .. };
    var slots: ActiveSlot[>..] = [];
    for _ in max_workers {
        slots.push(ActiveSlot { .. });
    }

    let t0 = clock_ns();
    let n_miss = miss_indices.len;
    var next_miss: i64 = 0;
    var active:    i64 = 0;
    var failed = false;

    while next_miss < n_miss || active > 0 {
        while !failed && active < max_workers && next_miss < n_miss {
            // Find free slot.
            var free_slot: i64 = -1;
            for sl in slots.len {
                if slots[sl].shard_idx < 0 {
                    free_slot = sl;
                    break;
                }
            }
            if free_slot < 0 || free_slot >= slots.len { break; }

            let mi = next_miss;
            next_miss++;
            if mi + 1 >= miss_argv_off.len || mi >= miss_keys.len { break; }
            let si = miss_indices[mi];
            if si < 0 || si >= emit.shards.len { continue; }
            let s .= emit.shards[si];

            format_tmp_obj_path(work_dir, s.name[..], tc.style, tmp_obj);

            flags_sig.clear();
            flags_sig.append(work_dir);
            flags_sig.push('/');
            flags_sig.append(s.name[..]);
            flags_sig.append(".log");

            let a_off = miss_argv_off[mi];
            let a_end = miss_argv_off[mi + 1];
            if a_off < 0 || a_end < a_off || a_end > miss_argv_all.len { break; }
            let argv_slice = miss_argv_all[a_off..a_end];

            if !clutch_sys::pool_spawn(free_slot as i32, argv_slice, flags_sig[..], "") {
                failed = true;
                err_out.append("failed to spawn C compiler for shard ");
                err_out.append(s.name[..]);
                err_out.push('\n');
                break;
            }
            let slot .= slots[free_slot];
            slot.shard_idx = si;
            slot.cache_key = miss_keys[mi];
            clutch::path_ref_set(slot.tmp_obj, slot_arena, tmp_obj[..]);
            clutch::path_ref_set(slot.log_path, slot_arena, flags_sig[..]);
            active++;
        }

        if active == 0 { break; }

        var rc:     i32 = 0;
        var rss_kb: i64 = 0;
        var el_ms:  i64 = 0;
        let done_slot = clutch_sys::pool_wait_any(rc, rss_kb, el_ms);
        if done_slot < 0 || done_slot >= slots.len { break; }
        active--;

        let dslot .= slots[done_slot];
        let si = dslot.shard_idx;
        dslot.shard_idx = -1;
        if rss_kb > out.peak_rss_kb { out.peak_rss_kb = rss_kb; }
        if si < 0 || si >= emit.shards.len { continue; }

        let s .= emit.shards[si];
        let tmp_o_v = clutch::path_ref_view(dslot.tmp_obj, slot_arena);
        let log_p_v = clutch::path_ref_view(dslot.log_path, slot_arena);

        if rc != 0 {
            failed = true;
            err_out.append("compile failed for shard ");
            err_out.append(s.name[..]);
            err_out.append(" (exit ");
            clutch::append_i64(err_out, rc);
            err_out.append("):\n");
            obj_buf.clear();
            if read_file(log_p_v, obj_buf) {
                err_out.append(obj_buf[..]);
            }
            let _ = delete_file(tmp_o_v);
            let _ = delete_file(log_p_v);
            continue;
        }
        let _ = delete_file(log_p_v);

        var m = ShardMeta {
            c_bytes:     s.c_bytes,
            fn_count:    s.fn_count,
            compile_ms:  el_ms,
            peak_rss_kb: rss_kb,
            obj_bytes:   clutch_sys::file_size(tmp_o_v),
            cache_hit:   false,
            ..
        };
        let s_ns_m = clutch::path_ref_view(s.ns, emit.path_arena);
        set_truncated(m.ns, s_ns_m);
        clutch::set_bounded(m.shard, s.name[..]);
        var tb: i64 = 0;
        var rb: i64 = 0;
        var db: i64 = 0;
        if clutch_sys::read_obj_sections(tmp_o_v, tb, rb, db) {
            m.text_bytes = tb;
            m.rodata_bytes = rb;
            m.data_bytes = db;
        }

        obj_buf.clear();
        if cache_root.len == 0 {
            obj_buf.append(tmp_o_v);
        } else if !cache_publish(cache_root, dslot.cache_key[..], tc.style, tmp_o_v, m, obj_buf) {
            failed = true;
            err_out.append("failed to publish cached object for shard ");
            err_out.append(s.name[..]);
            err_out.push('\n');
            continue;
        }
        if si < out.metas.len { out.metas[si] = m; }
        guard si < out.obj_paths.len && clutch::path_ref_set(out.obj_paths[si], out.path_arena, obj_buf[..]) else {
            failed = true;
            err_out.append("path overflow storing published obj path\n");
            continue;
        }
    }

    out.wall_ms = (clock_ns() - t0) / 1000000;
    return !failed;
}
