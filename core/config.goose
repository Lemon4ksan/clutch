// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// clutch.toml loader backed by goose-toml, upward config discovery, and CLUTCH_* env overrides.
namespace clutch;

import std;
import os;
import toml from "github.com/Lemon4ksan/goose-toml@v0.1.0";
import .bytes;
import .path;

struct ProfileRule {
    profile:    u8[..64]  = [],
    ns_glob:    u8[..128] = [],
    opt:        u8[..16]  = [],
    has_debug:  bool      = false,
    debug:      bool      = false,
    sanitizers: u8[..128] = [],
}

struct DllTarget {
    name:        u8[..64]  = [],
    entry:       PathRef   = PathRef { .. },
    out_dir:     PathRef   = PathRef { .. },
    out_dll:     PathRef   = PathRef { .. },
    out_header:  PathRef   = PathRef { .. },
    watch_dirs:  PathRef   = PathRef { .. },
    goose_flags: u8[..512] = [],
}

root struct ClutchConfig {
    max_shard_mb:      i64               = 4,
    max_shard_kb:      i64               = 0,
    coalesce_kb:       i64               = 64,
    c_units:           i64               = 0,
    jobs:              i64               = 0,
    default_profile:   u8[..64]          = [],
    lto:               u8[..16]          = ['n', 'o', 'n', 'e'],
    launcher:          u8[..64]          = [],
    keep_shards:       bool              = false,
    cc:                PathRef           = PathRef { inline_buf: ['a', 'u', 't', 'o'], .. },
    frontend:          PathRef           = PathRef { inline_buf: ['g', 'o', 'o', 's', 'e'], .. },
    cc_flags:          u8[>..]           = [],
    passthrough_flags: u8[>..]           = [],
    ld_flags:          u8[>..]           = [],
    opt_override:      u8[..16]          = [],
    cache_max_gb:      i64               = 4,
    cache_max_days:    i64               = 14,
    cache_dir:         PathRef           = PathRef { .. },
    path_arena:        PathOverflowArena = PathOverflowArena { .. },
    rules:             ProfileRule[>..]  = [],
    dlls:              DllTarget[>..]    = [],
}

checkfree fn cfg_cache_dir(cfg: const ClutchConfig&) -> const u8[:] {
    return path_ref_view(cfg.cache_dir, cfg.path_arena);
}

checkfree fn cfg_cc(cfg: const ClutchConfig&) -> const u8[:] {
    return path_ref_view(cfg.cc, cfg.path_arena);
}

checkfree fn cfg_frontend(cfg: const ClutchConfig&) -> const u8[:] {
    return path_ref_view(cfg.frontend, cfg.path_arena);
}

checkfree fn dll_entry(cfg: const ClutchConfig&, dll: const DllTarget&) -> const u8[:] {
    return path_ref_view(dll.entry, cfg.path_arena);
}

checkfree fn dll_out_dir(cfg: const ClutchConfig&, dll: const DllTarget&) -> const u8[:] {
    return path_ref_view(dll.out_dir, cfg.path_arena);
}

checkfree fn dll_out_dll(cfg: const ClutchConfig&, dll: const DllTarget&) -> const u8[:] {
    return path_ref_view(dll.out_dll, cfg.path_arena);
}

checkfree fn dll_out_header(cfg: const ClutchConfig&, dll: const DllTarget&) -> const u8[:] {
    return path_ref_view(dll.out_header, cfg.path_arena);
}

checkfree fn dll_watch_dirs(cfg: const ClutchConfig&, dll: const DllTarget&) -> const u8[:] {
    return path_ref_view(dll.watch_dirs, cfg.path_arena);
}

fn ensure_config_defaults(cfg: ClutchConfig&) {
    if cfg.max_shard_mb <= 0 {
        cfg.max_shard_mb = 4;
    }
    if cfg.lto.len == 0 {
        set_bounded(cfg.lto, "none");
    }
    if path_ref_len(cfg.cc) == 0 {
        path_ref_set(cfg.cc, cfg.path_arena, "auto");
    }
    if path_ref_len(cfg.frontend) == 0 {
        path_ref_set(cfg.frontend, cfg.path_arena, "goose");
    }
}

fn apply_nonneg_i64(val: const u8[:], min_val: i64, dst: i64&) -> bool {
    let v, ok = parse_i64(val);
    guard ok && v >= min_val else { return false; }
    dst = v;
    return true;
}

fn node_is_kind(doc: const toml::Doc&, nid: u32, kind: toml::ValKind) -> bool {
    let ni = nid as i64;
    guard ni >= 0 && ni < doc.nodes.len else { return false; }
    return doc.nodes[ni].kind == kind;
}

fn node_as_int_min(doc: const toml::Doc&, nid: u32, min_val: i64, dst: i64&) -> bool {
    let ni = nid as i64;
    guard ni >= 0 && ni < doc.nodes.len else { return false; }
    guard doc.nodes[ni].kind == toml::ValKind.Int else { return false; }
    let v = doc.nodes[ni].int_val;
    guard v >= min_val else { return false; }
    dst = v;
    return true;
}

fn node_as_bool(doc: const toml::Doc&, nid: u32, dst: bool&) -> bool {
    let ni = nid as i64;
    guard ni >= 0 && ni < doc.nodes.len else { return false; }
    guard doc.nodes[ni].kind == toml::ValKind.Bool else { return false; }
    dst = doc.nodes[ni].bool_val;
    return true;
}

fn node_as_bounded<B>(doc: const toml::Doc&, nid: u32, dst: B&) -> bool {
    let s, ok = toml::node_str(doc, nid);
    guard ok else { return false; }
    return set_bounded(dst, s);
}

fn node_as_path(doc: const toml::Doc&, nid: u32, dst: PathRef&, arena: PathOverflowArena&) -> bool {
    let s, ok = toml::node_str(doc, nid);
    guard ok else { return false; }
    return path_ref_set(dst, arena, s);
}

fn node_as_str_array(
    doc: const toml::Doc&,
    nid: u32,
    sep: u8,
    out: u8[>..]&,
) -> bool {
    guard node_is_kind(doc, nid, toml::ValKind.Array) else { return false; }
    out.clear();
    var items: u32[>..] = [];
    toml::iter_children(doc, nid, items);
    for elem in items {
        let s, ok = toml::node_str(doc, elem);
        guard ok else { return false; }
        if out.len > 0 { out.push(sep); }
        out.append(s);
    }
    return true;
}

fn apply_build_node(doc: const toml::Doc&, key: const u8[:], nid: u32, cfg: ClutchConfig&) -> bool {
    if key == "max_shard_mb" { return node_as_int_min(doc, nid, 1, cfg.max_shard_mb); }
    if key == "max_shard_kb" { return node_as_int_min(doc, nid, 0, cfg.max_shard_kb); }
    if key == "coalesce_kb" { return node_as_int_min(doc, nid, 0, cfg.coalesce_kb); }
    if key == "c_units" { return node_as_int_min(doc, nid, 0, cfg.c_units); }
    if key == "cache_max_gb" { return node_as_int_min(doc, nid, 0, cfg.cache_max_gb); }
    if key == "cache_max_days" { return node_as_int_min(doc, nid, 0, cfg.cache_max_days); }
    if key == "jobs" {
        if node_is_kind(doc, nid, toml::ValKind.String) {
            let s, ok = toml::node_str(doc, nid);
            guard ok && s == "auto" else { return false; }
            cfg.jobs = 0;
            return true;
        }
        return node_as_int_min(doc, nid, 0, cfg.jobs);
    }
    if key == "default_profile" { return node_as_bounded(doc, nid, cfg.default_profile); }
    if key == "lto" { return node_as_bounded(doc, nid, cfg.lto); }
    if key == "launcher" { return node_as_bounded(doc, nid, cfg.launcher); }
    if key == "keep_shards" { return node_as_bool(doc, nid, cfg.keep_shards); }
    return true;
}

fn load_build_section(doc: const toml::Doc&, cfg: ClutchConfig&) -> bool {
    let tid, ok = toml::get_child(doc, 0, "build");
    if !ok { return true; }
    guard node_is_kind(doc, tid, toml::ValKind.Table) else { return false; }
    var ch: u32[>..] = [];
    toml::iter_children(doc, tid, ch);
    for nid in ch {
        guard apply_build_node(doc, toml::node_key(doc, nid), nid, cfg) else { return false; }
    }
    return true;
}

fn apply_toolchain_node(doc: const toml::Doc&, key: const u8[:], nid: u32, cfg: ClutchConfig&) -> bool {
    if key == "cc" { return node_as_path(doc, nid, cfg.cc, cfg.path_arena); }
    if key == "frontend" { return node_as_path(doc, nid, cfg.frontend, cfg.path_arena); }
    if key == "cc_flags" { return node_as_str_array(doc, nid, '\n', cfg.cc_flags); }
    if key == "passthrough_flags" { return node_as_str_array(doc, nid, '\n', cfg.passthrough_flags); }
    if key == "ld_flags" { return node_as_str_array(doc, nid, '\n', cfg.ld_flags); }
    return true;
}

fn load_toolchain_section(doc: const toml::Doc&, cfg: ClutchConfig&) -> bool {
    let tid, ok = toml::get_child(doc, 0, "toolchain");
    if !ok { return true; }
    guard node_is_kind(doc, tid, toml::ValKind.Table) else { return false; }
    var ch: u32[>..] = [];
    toml::iter_children(doc, tid, ch);
    for nid in ch {
        guard apply_toolchain_node(doc, toml::node_key(doc, nid), nid, cfg) else { return false; }
    }
    return true;
}

fn apply_profile_rule_field(
    doc:  const toml::Doc&,
    key:  const u8[:],
    nid:  u32,
    rule: ProfileRule&,
    tmp:  u8[>..]&,
) -> bool {
    if key == "opt" { return node_as_bounded(doc, nid, rule.opt); }
    if key == "debug" {
        var b = false;
        guard node_as_bool(doc, nid, b) else { return false; }
        rule.has_debug = true;
        rule.debug = b;
        return true;
    }
    if key == "sanitize" {
        guard node_as_str_array(doc, nid, ',', tmp) else { return false; }
        return set_bounded(rule.sanitizers, tmp[..]);
    }
    return false;
}

fn load_profile_rule(
    doc:     const toml::Doc&,
    profile: const u8[:],
    r_nid:   u32,
    cfg:     ClutchConfig&,
    tmp:     u8[>..]&,
) -> bool {
    guard node_is_kind(doc, r_nid, toml::ValKind.Table) else { return false; }
    var rule = ProfileRule { .. };
    guard set_bounded(rule.profile, profile) else { return false; }
    guard set_bounded(rule.ns_glob, toml::node_key(doc, r_nid)) else { return false; }
    var fields: u32[>..] = [];
    toml::iter_children(doc, r_nid, fields);
    for fid in fields {
        guard apply_profile_rule_field(doc, toml::node_key(doc, fid), fid, rule, tmp) else {
            return false;
        }
    }
    cfg.rules.push(rule);
    return true;
}

fn load_profile_section(doc: const toml::Doc&, cfg: ClutchConfig&) -> bool {
    let tid, ok = toml::get_child(doc, 0, "profile");
    if !ok { return true; }
    guard node_is_kind(doc, tid, toml::ValKind.Table) else { return false; }
    var profiles: u32[>..] = [];
    toml::iter_children(doc, tid, profiles);
    var rules: u32[>..] = [];
    var tmp:   u8[>..]  = [];
    for p_nid in profiles {
        guard node_is_kind(doc, p_nid, toml::ValKind.Table) else { return false; }
        let pname = toml::node_key(doc, p_nid);
        toml::iter_children(doc, p_nid, rules);
        for r_nid in rules {
            guard load_profile_rule(doc, pname, r_nid, cfg, tmp) else { return false; }
        }
    }
    return true;
}

fn apply_dll_field(
    doc:   const toml::Doc&,
    key:   const u8[:],
    nid:   u32,
    dll:   DllTarget&,
    arena: PathOverflowArena&,
    tmp:   u8[>..]&,
) -> bool {
    if key == "name" { return node_as_bounded(doc, nid, dll.name); }
    if key == "entry" { return node_as_path(doc, nid, dll.entry, arena); }
    if key == "out_dir" { return node_as_path(doc, nid, dll.out_dir, arena); }
    if key == "out_dll" { return node_as_path(doc, nid, dll.out_dll, arena); }
    if key == "out_header" { return node_as_path(doc, nid, dll.out_header, arena); }
    if key == "watch_dirs" {
        guard node_as_str_array(doc, nid, '\n', tmp) else { return false; }
        return path_ref_set(dll.watch_dirs, arena, tmp[..]);
    }
    if key == "goose_flags" {
        guard node_as_str_array(doc, nid, '\n', tmp) else { return false; }
        return set_bounded(dll.goose_flags, tmp[..]);
    }
    return true;
}

fn load_dll_section(doc: const toml::Doc&, cfg: ClutchConfig&) -> bool {
    let aid, ok = toml::get_child(doc, 0, "dll");
    if !ok { return true; }
    guard node_is_kind(doc, aid, toml::ValKind.Array) else { return false; }
    var elems:  u32[>..] = [];
    var fields: u32[>..] = [];
    var tmp:    u8[>..]  = [];
    toml::iter_children(doc, aid, elems);
    for d_nid in elems {
        guard node_is_kind(doc, d_nid, toml::ValKind.Table) else { return false; }
        var dll = DllTarget { .. };
        toml::iter_children(doc, d_nid, fields);
        for fid in fields {
            guard apply_dll_field(doc, toml::node_key(doc, fid), fid, dll, cfg.path_arena, tmp) else {
                return false;
            }
        }
        cfg.dlls.push(dll);
    }
    return true;
}

fn copy_dll_target(
    src:       const DllTarget&,
    src_arena: const PathOverflowArena&,
    dst:       DllTarget&,
    dst_arena: PathOverflowArena&,
) -> bool {
    guard set_bounded(dst.name, src.name[..]) else { return false; }
    guard path_ref_copy(dst.entry, dst_arena, src.entry, src_arena) else { return false; }
    guard path_ref_copy(dst.out_dir, dst_arena, src.out_dir, src_arena) else { return false; }
    guard path_ref_copy(dst.out_dll, dst_arena, src.out_dll, src_arena) else { return false; }
    guard path_ref_copy(dst.out_header, dst_arena, src.out_header, src_arena) else { return false; }
    guard path_ref_copy(dst.watch_dirs, dst_arena, src.watch_dirs, src_arena) else { return false; }
    guard set_bounded(dst.goose_flags, src.goose_flags[..]) else { return false; }
    return true;
}

fn copy_config(src: const ClutchConfig&, dst: ClutchConfig&) {
    if src .== dst { return; }

    dst.max_shard_mb = src.max_shard_mb;
    dst.coalesce_kb = src.coalesce_kb;
    dst.c_units = src.c_units;
    dst.jobs = src.jobs;
    dst.keep_shards = src.keep_shards;
    dst.cache_max_gb = src.cache_max_gb;
    dst.cache_max_days = src.cache_max_days;

    set_bounded(dst.default_profile, src.default_profile[..]);
    set_bounded(dst.lto, src.lto[..]);
    set_bounded(dst.launcher, src.launcher[..]);
    set_bounded(dst.opt_override, src.opt_override[..]);

    path_overflow_reset(dst.path_arena);
    path_ref_clear(dst.cc);
    path_ref_clear(dst.frontend);
    path_ref_clear(dst.cache_dir);
    path_ref_copy(dst.cc, dst.path_arena, src.cc, src.path_arena);
    path_ref_copy(dst.frontend, dst.path_arena, src.frontend, src.path_arena);
    path_ref_copy(dst.cache_dir, dst.path_arena, src.cache_dir, src.path_arena);

    dst.cc_flags.clear();
    dst.cc_flags.append(src.cc_flags[..]);
    dst.passthrough_flags.clear();
    dst.passthrough_flags.append(src.passthrough_flags[..]);
    dst.ld_flags.clear();
    dst.ld_flags.append(src.ld_flags[..]);

    dst.rules.clear();
    for &r in src.rules {
        dst.rules.push(r);
    }
    dst.dlls.clear();
    for &s_dll in src.dlls {
        var d_dll = DllTarget { .. };
        if copy_dll_target(s_dll, src.path_arena, d_dll, dst.path_arena) {
            dst.dlls.push(d_dll);
        }
    }
}

fn strip_utf8_bom(text: const u8[:]) -> const u8[:] {
    if text.len >= 3 && text[0] == 0xEF && text[1] == 0xBB && text[2] == 0xBF {
        return text[3..];
    }
    return text;
}

fn parse_config_toml_into(text: const u8[:], cfg: ClutchConfig&) -> bool {
    ensure_config_defaults(cfg);
    var doc = toml::Doc { .. };
    let input = strip_utf8_bom(text);
    guard toml::parse(doc, input, toml::Limits { .. }) == toml::Error.Ok else { return false; }
    guard load_build_section(doc, cfg) else { return false; }
    guard load_toolchain_section(doc, cfg) else { return false; }
    guard load_profile_section(doc, cfg) else { return false; }
    guard load_dll_section(doc, cfg) else { return false; }
    return true;
}

fn parse_config_toml(text: const u8[:], cfg: ClutchConfig&) -> bool {
    var tmp = ClutchConfig { .. };
    guard parse_config_toml_into(text, tmp) else { return false; }
    copy_config(tmp, cfg);
    return true;
}

fn is_fs_root(dir: const u8[:]) -> bool {
    if dir == "/" { return true; }
    if dir.len == 2 && dir[1] == ':' { return true; }
    if dir.len == 3 && dir[1] == ':' && dir[2] == '/' { return true; }
    return false;
}

fn truncate_dir(dir: u8[>..<]&, new_len: i64) -> bool {
    guard new_len >= 0 && new_len <= dir.len else { return false; }
    while dir.len > new_len {
        dir.pop();
    }
    return true;
}

fn set_grow_bytes(dst: u8[>..<]&, src: const u8[:]) -> bool {
    dst.clear();
    dst.append(src);
    return true;
}

fn step_parent_dir(dir: u8[>..<]&, rel_ups: i64&) -> bool {
    if is_fs_root(dir[..]) {
        return false;
    }

    let sl = last_index_of_byte(dir[..], '/');
    if sl < 0 {
        if dir[..] == "." {
            return set_grow_bytes(dir, "..");
        }
        if dir[..] == ".." {
            guard rel_ups < 16 else { return false; }
            rel_ups++;
            dir.append("/..");
            return true;
        }
        return set_grow_bytes(dir, ".");
    }

    if sl == 0 {
        return set_grow_bytes(dir, "/");
    }
    if sl == 2 && dir.len >= 2 && dir[1] == ':' {
        return truncate_dir(dir, 3);
    }
    if ends_with(dir[..], "/..") {
        guard rel_ups < 16 else { return false; }
        rel_ups++;
        dir.append("/..");
        return true;
    }
    return truncate_dir(dir, sl);
}

fn load_config(start_dir: const u8[:], cfg: ClutchConfig&) -> bool {
    ensure_config_defaults(cfg);

    var norm_buf: u8[>..] = [];
    normalize_slashes(trim_ascii(start_dir), norm_buf);
    var norm = norm_buf[..];
    while norm.len > 1 && norm[norm.len - 1] == '/' {
        if norm.len == 3 && norm[1] == ':' { break; }
        norm = norm[..norm.len - 1];
    }

    var dir: u8[>..<] = [];
    if norm.len == 0 {
        dir.push('.');
    } else {
        dir.append(norm);
    }

    var cand:    u8[>..] = [];
    var rel_ups: i64     = 0;
    while true {
        cand.clear();
        if dir[..] == "." {
            cand.append("clutch.toml");
        } else {
            cand.append(dir[..]);
            if cand.len > 0 && cand[cand.len - 1] != '/' {
                cand.push('/');
            }
            cand.append("clutch.toml");
        }

        if file_exists(cand[..]) {
            var content: u8[>..] = [];
            guard read_file(cand[..], content) else { return false; }
            return parse_config_toml(content[..], cfg);
        }

        if !step_parent_dir(dir, rel_ups) {
            break;
        }
    }
    return false;
}

fn apply_env_cache_int_kv(key: const u8[:], v: const u8[:], cfg: ClutchConfig&) -> i32 {
    if key == "CLUTCH_CACHE_MAX_GB" { return if apply_nonneg_i64(v, 0, cfg.cache_max_gb) { 1 } else { 0 }; }
    if key == "CLUTCH_CACHE_MAX_DAYS" { return if apply_nonneg_i64(v, 0, cfg.cache_max_days) { 1 } else { 0 }; }
    return -1;
}

fn apply_env_shard_int_kv(key: const u8[:], v: const u8[:], cfg: ClutchConfig&) -> i32 {
    if key == "CLUTCH_MAX_SHARD_KB" { return if apply_nonneg_i64(v, 0, cfg.max_shard_kb) { 1 } else { 0 }; }
    if key == "CLUTCH_COALESCE_KB" { return if apply_nonneg_i64(v, 0, cfg.coalesce_kb) { 1 } else { 0 }; }
    return -1;
}

fn apply_env_int_kv(key: const u8[:], v: const u8[:], cfg: ClutchConfig&) -> i32 {
    if key == "CLUTCH_JOBS" {
        if v == "auto" {
            cfg.jobs = 0;
            return 1;
        }
        return if apply_nonneg_i64(v, 0, cfg.jobs) { 1 } else { 0 };
    }
    if key == "CLUTCH_C_UNITS" { return if apply_nonneg_i64(v, 0, cfg.c_units) { 1 } else { 0 }; }
    return apply_env_cache_int_kv(key, v, cfg);
}

fn apply_env_kv(key: const u8[:], val: const u8[:], cfg: ClutchConfig&) -> bool {
    let v = trim_ascii(val);
    guard v.len > 0 else { return false; }
    let shard_rc = apply_env_shard_int_kv(key, v, cfg);
    if shard_rc >= 0 { return shard_rc != 0; }
    let int_rc = apply_env_int_kv(key, v, cfg);
    if int_rc >= 0 { return int_rc != 0; }
    if key == "CLUTCH_PROFILE" { return set_bounded(cfg.default_profile, v); }
    if key == "CLUTCH_OPT" { return set_bounded(cfg.opt_override, v); }
    if key == "CLUTCH_LTO" { return set_bounded(cfg.lto, v); }
    if key == "CLUTCH_CACHE_DIR" { return path_ref_set(cfg.cache_dir, cfg.path_arena, v); }
    if key == "CLUTCH_REAL_CC" { return path_ref_set(cfg.cc, cfg.path_arena, v); }
    if key == "CLUTCH_FRONTEND" { return path_ref_set(cfg.frontend, cfg.path_arena, v); }
    return false;
}

fn apply_env_overrides(cfg: ClutchConfig&) {
    ensure_config_defaults(cfg);
    let keys: (const u8[:])[12] = [
        "CLUTCH_PROFILE",
        "CLUTCH_OPT",
        "CLUTCH_JOBS",
        "CLUTCH_C_UNITS",
        "CLUTCH_MAX_SHARD_KB",
        "CLUTCH_COALESCE_KB",
        "CLUTCH_LTO",
        "CLUTCH_CACHE_DIR",
        "CLUTCH_REAL_CC",
        "CLUTCH_FRONTEND",
        "CLUTCH_CACHE_MAX_GB",
        "CLUTCH_CACHE_MAX_DAYS",
    ];
    var val: u8[>..] = [];
    for k in keys {
        val.clear();
        if env(k, val) { apply_env_kv(k, val[..], cfg); }
    }
}

fn pattern_specificity(pat: const u8[:]) -> i64 {
    var has_wild = false;
    var literals: i64 = 0;
    for c in pat {
        if c == '*' || c == '?' {
            has_wild = true;
        } else {
            literals++;
        }
    }
    if !has_wild {
        return 1000000 + pat.len;
    }
    return literals;
}

fn resolve_ns_rule(
    cfg:          const ClutchConfig&,
    profile_name: const u8[:],
    ns:           const u8[:],
    out:          ProfileRule&,
) -> bool {
    guard profile_name.len > 0 else { return false; }

    var best_idx:   i64 = -1;
    var best_score: i64 = -1;
    for i in cfg.rules.len {
        let r .= cfg.rules[i];
        if r.profile[..] == profile_name && glob_match(r.ns_glob[..], ns) {
            let score = pattern_specificity(r.ns_glob[..]);
            if score >= best_score {
                best_score = score;
                best_idx = i;
            }
        }
    }

    guard best_idx >= 0 && best_idx < cfg.rules.len else { return false; }
    out = cfg.rules[best_idx];
    if cfg.opt_override.len > 0 {
        set_bounded(out.opt, cfg.opt_override[..]);
    }
    return true;
}
