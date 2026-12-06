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
                    err_out.append("thread sanitizer is not supported on Windows clang-cl in v0.1");
                    return false;
                }
            } else if tc.abi_key[..] == "msvc" {
                if t != "address" {
                    err_out.append("only address sanitizer is supported on Windows msvc in v0.1");
                    return false;
                }
            } else {
                // MinGW gcc / mingw-clang: UBSan only unless ASan/TSan runtime exists.
                if t == "address" || t == "thread" {
                    err_out.append("sanitizer '");
                    err_out.append(t);
                    err_out.append("' is not supported on Windows MinGW in v0.1; use clang-cl or Linux");
                    return false;
                }
            }
        }
    }
    return true;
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

fn build_shard_compile_argv_and_sig(
    tc:            const ResolvedToolchain&,
    cfg:           const clutch::ClutchConfig&,
    parsed_args:   const ParsedCCArgs&,
    shard:         const clutch::EmittedShard&,
    shard_c_path:  const u8[:],
    common_rt_dir: const u8[:],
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
        let f = clutch::path_ref_view(tc.abi_flags[i], tc.path_arena);
        push_nul_arg(argv_nul, f);
        flags_sig.append(f);
        flags_sig.push(' ');
    }

    var opt_flag: u8[..16] = [];
    effective_opt_flag(eff_opt, tc.style, opt_flag);
    push_nul_arg(argv_nul, opt_flag[..]);
    flags_sig.append(opt_flag[..]);
    flags_sig.push(' ');

    if eff_debug {
        if tc.style == STYLE_MSVC {
            push_nul_arg(argv_nul, "/DGS_DEBUG=1");
            push_nul_arg(argv_nul, "/Zi");
            flags_sig.append("/DGS_DEBUG=1 /Zi ");
        } else {
            push_nul_arg(argv_nul, "-DGS_DEBUG=1");
            push_nul_arg(argv_nul, "-g");
            flags_sig.append("-DGS_DEBUG=1 -g ");
        }
    }

    if use_thin_lto && shard.kind != clutch::SHARD_CONSTS {
        push_nul_arg(argv_nul, "-flto=thin");
        flags_sig.append("-flto=thin ");
    }

    if eff_san.len > 0 && shard.kind != clutch::SHARD_CONSTS {
        if tc.style == STYLE_MSVC {
            var rem: const u8[:] = eff_san;
            while rem.len > 0 {
                let tok, rest = clutch::take_next_delim(rem, ',');
                rem = rest;
                let t = clutch::trim_ascii(tok);
                if t == "address" {
                    push_nul_arg(argv_nul, "/fsanitize=address");
                    flags_sig.append("/fsanitize=address ");
                } else if t == "undefined" {
                    push_nul_arg(argv_nul, "-fsanitize=undefined");
                    flags_sig.append("-fsanitize=undefined ");
                }
            }
        } else {
            var sf: u8[>..] = [];
            sf.append("-fsanitize=");
            sf.append(eff_san);
            push_nul_arg(argv_nul, sf[..]);
            flags_sig.append(sf[..]);
            flags_sig.push(' ');
        }
    }

    if parsed_args.is_shared && tc.style != STYLE_MSVC && clutch_sys::host_os() != 1 {
        push_nul_arg(argv_nul, "-fPIC");
        flags_sig.append("-fPIC ");
    }

    // Forward original non-opt/non-debug compile flags from goose.
    for i in parsed_args.compile_flags.len {
        let cf = clutch::path_ref_view(parsed_args.compile_flags[i], parsed_args.path_arena);
        if cf.len == 0 { continue; }
        push_nul_arg(argv_nul, cf);
        flags_sig.append(cf);
        flags_sig.push(' ');
    }

    // Append user [toolchain].cc_flags (newline-delimited blob).
    var cc_rem: const u8[:] = cfg.cc_flags[..];
    while cc_rem.len > 0 {
        let f, rest = clutch::take_next_line(cc_rem);
        cc_rem = rest;
        if f.len == 0 { continue; }
        push_nul_arg(argv_nul, f);
        flags_sig.append(f);
        flags_sig.push(' ');
    }

    // Ensure `#include "common_rt.h"` resolves from shard dir / common_rt_dir.
    if common_rt_dir.len > 0 {
        var inc: u8[>..] = [];
        inc.append(if tc.style == STYLE_MSVC { "/I" } else { "-I" });
        inc.append(common_rt_dir);
        push_nul_arg(argv_nul, inc[..]);
    }

    if tc.style == STYLE_MSVC {
        push_nul_arg(argv_nul, "/nologo");
        push_nul_arg(argv_nul, "/c");
        push_nul_arg(argv_nul, shard_c_path);
        var fo: u8[>..] = [];
        fo.append("/Fo:");
        fo.append(tmp_obj_path);
        push_nul_arg(argv_nul, fo[..]);
        if eff_debug {
            var fd: u8[>..] = [];
            fd.append("/Fd:");
            fd.append(tmp_obj_path);
            fd.append(".pdb");
            push_nul_arg(argv_nul, fd[..]);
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
    for i in n {
        let s .= emit.shards[i];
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

    var miss_indices:  i64[>..]      = [];
    var miss_keys:     u8[..64][>..] = [];
    var miss_argv_off: i64[>..]      = [];
    var miss_argv_len: i64[>..]      = [];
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
    for i in n {
        let s .= emit.shards[i];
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
                if rule.has_debug {
                    eff_debug = rule.debug;
                }
                if rule.sanitizers.len > 0 {
                    clutch::set_bounded(eff_san, rule.sanitizers[..]);
                }
            }
        } else {
            // Support shards (`gs_runtime`, `gs_data`, `gs_entry`) inherit union sanitizers.
            clutch::set_bounded(eff_san, union_san[..]);
        }

        let shard_c = clutch::path_ref_view(s.c_path, emit.path_arena);
        tmp_obj.clear();
        tmp_obj.append(work_dir);
        tmp_obj.push('/');
        tmp_obj.append(s.name[..]);
        tmp_obj.append(".tmp.");
        clutch::append_i64(tmp_obj, clutch_sys::pid());
        tmp_obj.append(obj_ext_for_style(tc.style));

        build_shard_compile_argv_and_sig(
            tc, cfg, parsed_args, s, shard_c, common_rt_dir[..], tmp_obj[..],
            eff_opt[..], eff_debug, eff_san[..], use_thin_lto,
            argv_buf, flags_sig,
        );

        compute_shard_cache_key(tc.cc_id[..], flags_sig[..], emit.common_rt_sha256[..], s.content_sha256[..], key_buf);

        var cached_meta = ShardMeta { .. };
        if cache_root.len > 0 && cache_lookup(cache_root, key_buf[..], tc.style, obj_buf, cached_meta) {
            let s_ns = clutch::path_ref_view(s.ns, emit.path_arena);
            let nlim = min(s_ns.len, cached_meta.ns.cap);
            cached_meta.ns.clear();
            cached_meta.ns.append(s_ns[..nlim]);
            clutch::set_bounded(cached_meta.shard, s.name[..]);
            cached_meta.c_bytes = s.c_bytes;
            cached_meta.fn_count = s.fn_count;
            cached_meta.cache_hit = true;
            out.metas[i] = cached_meta;
            guard clutch::path_ref_set(out.obj_paths[i], out.path_arena, obj_buf[..]) else {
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
            miss_argv_len.push(argv_buf.len);
            miss_argv_all.append(argv_buf[..]);
            out.misses++;
        }
    }

    if miss_indices.len == 0 {
        return true;
    }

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
    var next_miss: i64 = 0;
    var active:    i64 = 0;
    var failed = false;

    while next_miss < miss_indices.len || active > 0 {
        while !failed && active < max_workers && next_miss < miss_indices.len {
            // Find free slot.
            var free_slot: i32 = -1;
            for sl in max_workers {
                if slots[sl].shard_idx < 0 {
                    free_slot = sl;
                    break;
                }
            }
            if free_slot < 0 { break; }

            let mi = next_miss;
            next_miss++;
            let si = miss_indices[mi];
            let s .= emit.shards[si];

            var tmp_o: u8[>..] = [];
            tmp_o.append(work_dir);
            tmp_o.push('/');
            tmp_o.append(s.name[..]);
            tmp_o.append(".tmp.");
            clutch::append_i64(tmp_o, clutch_sys::pid());
            tmp_o.append(obj_ext_for_style(tc.style));

            var log_p: u8[>..] = [];
            log_p.append(work_dir);
            log_p.push('/');
            log_p.append(s.name[..]);
            log_p.append(".log");

            let a_off = miss_argv_off[mi];
            let a_len = miss_argv_len[mi];
            let argv_slice = miss_argv_all[a_off..a_off + a_len];

            if !clutch_sys::pool_spawn(free_slot, argv_slice, log_p[..], "") {
                failed = true;
                err_out.append("failed to spawn C compiler for shard ");
                err_out.append(s.name[..]);
                err_out.push('\n');
                break;
            }
            slots[free_slot].shard_idx = si;
            clutch::set_bounded(slots[free_slot].cache_key, miss_keys[mi][..]);
            clutch::path_ref_set(slots[free_slot].tmp_obj, slot_arena, tmp_o[..]);
            clutch::path_ref_set(slots[free_slot].log_path, slot_arena, log_p[..]);
            active++;
        }

        if active == 0 { break; }

        var rc:     i32 = 0;
        var rss_kb: i64 = 0;
        var el_ms:  i64 = 0;
        let done_slot = clutch_sys::pool_wait_any(rc, rss_kb, el_ms);
        if done_slot < 0 { break; }
        active--;

        let si = slots[done_slot].shard_idx;
        slots[done_slot].shard_idx = -1;
        if rss_kb > out.peak_rss_kb { out.peak_rss_kb = rss_kb; }

        let s .= emit.shards[si];
        let tmp_o_v = clutch::path_ref_view(slots[done_slot].tmp_obj, slot_arena);
        let log_p_v = clutch::path_ref_view(slots[done_slot].log_path, slot_arena);

        if rc != 0 {
            failed = true;
            err_out.append("compile failed for shard ");
            err_out.append(s.name[..]);
            err_out.append(" (exit ");
            clutch::append_i64(err_out, rc);
            err_out.append("):\n");
            var log_txt: u8[>..] = [];
            if read_file(log_p_v, log_txt) {
                err_out.append(log_txt[..]);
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
        let mlim = min(s_ns_m.len, m.ns.cap);
        m.ns.clear();
        m.ns.append(s_ns_m[..mlim]);
        clutch::set_bounded(m.shard, s.name[..]);
        var tb: i64 = 0;
        var rb: i64 = 0;
        var db: i64 = 0;
        if clutch_sys::read_obj_sections(tmp_o_v, tb, rb, db) {
            m.text_bytes = tb;
            m.rodata_bytes = rb;
            m.data_bytes = db;
        }

        var final_o: u8[>..] = [];
        if cache_root.len == 0 {
            final_o.append(tmp_o_v);
        } else if !cache_publish(cache_root, slots[done_slot].cache_key[..], tc.style, tmp_o_v, m, final_o) {
            failed = true;
            err_out.append("failed to publish cached object for shard ");
            err_out.append(s.name[..]);
            err_out.push('\n');
            continue;
        }
        out.metas[si] = m;
        guard clutch::path_ref_set(out.obj_paths[si], out.path_arena, final_o[..]) else {
            failed = true;
            err_out.append("path overflow storing published obj path\n");
            continue;
        }
    }

    out.wall_ms = (clock_ns() - t0) / 1000000;
    return !failed;
}
