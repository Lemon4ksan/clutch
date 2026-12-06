// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Streaming clutch.toml parser, upward config discovery, and CLUTCH_* env overrides.
namespace clutch;

import std;
import os;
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
    coalesce_kb:       i64               = 64,
    jobs:              i64               = 0,
    default_profile:   u8[..64]          = [],
    lto:               u8[..16]          = ['n', 'o', 'n', 'e'],
    launcher:          u8[..64]          = [],
    keep_shards:       bool              = false,
    cc:                PathRef           = PathRef { inline_buf: ['a', 'u', 't', 'o'], .. },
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

const SEC_ROOT:      i32 = 0;
const SEC_BUILD:     i32 = 1;
const SEC_TOOLCHAIN: i32 = 2;
const SEC_PROFILE:   i32 = 3;
const SEC_DLL:       i32 = 4;
const SEC_UNKNOWN:   i32 = 5;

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
}

struct QuoteState {
    in_dquote: bool = false,
    in_squote: bool = false,
    escaped:   bool = false,
}

inline fn quote_step(qs: QuoteState&, c: u8) -> bool {
    if qs.in_dquote {
        if qs.escaped {
            qs.escaped = false;
        } else if c == '\\' {
            qs.escaped = true;
        } else if c == '"' {
            qs.in_dquote = false;
        }
        return false;
    }
    if qs.in_squote {
        if c == '\'' { qs.in_squote = false; }
        return false;
    }
    if c == '"' {
        qs.in_dquote = true;
        return false;
    }
    if c == '\'' {
        qs.in_squote = true;
        return false;
    }
    return true;
}

fn strip_toml_comment(line: const u8[:]) -> const u8[:], bool {
    var qs = QuoteState { .. };
    var cut = line.len;
    for i in line.len {
        if quote_step(qs, line[i]) && line[i] == '#' {
            cut = i;
            break;
        }
    }
    if qs.in_dquote || qs.in_squote {
        return line[line.len..], false;
    }
    return trim_ascii(line[..cut]), true;
}

fn find_eq_outside_quotes(line: const u8[:]) -> i64 {
    var qs = QuoteState { .. };
    for i in line.len {
        if quote_step(qs, line[i]) && line[i] == '=' {
            return i;
        }
    }
    return -1;
}

fn find_top_comma(s: const u8[:]) -> i64 {
    var qs = QuoteState { .. };
    var depth: i64 = 0;
    for i in s.len {
        let c = s[i];
        if !quote_step(qs, c) { continue; }
        if c == '[' || c == '{' {
            depth++;
        } else if c == ']' || c == '}' {
            if depth > 0 { depth--; }
        } else if c == ',' && depth == 0 {
            return i;
        }
    }
    return -1;
}

fn toml_bracket_delta(s: const u8[:], depth: i64&) -> bool {
    var qs = QuoteState { .. };
    for i in s.len {
        let c = s[i];
        if !quote_step(qs, c) { continue; }
        if c == '[' || c == '{' {
            depth++;
        } else if c == ']' || c == '}' {
            depth--;
            if depth < 0 { return false; }
        }
    }
    return !qs.in_dquote && !qs.in_squote;
}

fn parse_toml_string(raw: const u8[:], out: u8[>..]&) -> bool {
    let t = trim_ascii(raw);
    out.clear();
    guard t.len >= 2 else { return false; }

    if t[0] == '"' && t[t.len - 1] == '"' {
        let inner = t[1..t.len - 1];
        let ilen = inner.len;
        var i: i64 = 0;
        while i < ilen {
            let c = inner[i];
            if c == '"' {
                return false;
            }
            if c == '\\' {
                i++;
                guard i < inner.len else { return false; }
                let esc = inner[i];
                if esc == '"' {
                    out.push('"');
                } else if esc == '\\' {
                    out.push('\\');
                } else if esc == 'n' {
                    out.push('\n');
                } else if esc == 'r' {
                    out.push('\r');
                } else if esc == 't' {
                    out.push('\t');
                } else if esc == 'b' {
                    out.push(8);
                } else if esc == 'f' {
                    out.push(12);
                } else {
                    return false;
                }
            } else {
                out.push(c);
            }
            i++;
        }
        return true;
    }

    if t[0] == '\'' && t[t.len - 1] == '\'' {
        let inner = t[1..t.len - 1];
        for c in inner {
            if c == '\'' { return false; }
            out.push(c);
        }
        return true;
    }

    return false;
}

fn is_bare_key_char(c: u8) -> bool {
    return (c >= 'a' && c <= 'z') ||
           (c >= 'A' && c <= 'Z') ||
           is_ascii_digit(c) ||
           c == '_' || c == '-';
}

fn parse_toml_key(raw: const u8[:], out: u8[>..]&) -> bool {
    let t = trim_ascii(raw);
    guard t.len > 0 else { return false; }
    if t[0] == '"' || t[0] == '\'' {
        return parse_toml_string(t, out);
    }
    out.clear();
    for c in t {
        guard is_bare_key_char(c) else { return false; }
        out.push(c);
    }
    return out.len > 0;
}

fn parse_toml_bool(raw: const u8[:]) -> bool, bool {
    let t = trim_ascii(raw);
    if t == "true" { return true, true; }
    if t == "false" { return false, true; }
    return false, false;
}

fn take_top_csv(rem: const u8[:]) -> const u8[:], const u8[:] {
    let pos = find_top_comma(rem);
    if pos >= 0 && pos < rem.len {
        return trim_ascii(rem[..pos]), trim_ascii(rem[pos + 1..]);
    }
    return trim_ascii(rem), rem[rem.len..];
}

fn parse_toml_array(raw: const u8[:], out: u8[>..]&, sep: u8) -> bool {
    let t = trim_ascii(raw);
    guard t.len >= 2 && t[0] == '[' && t[t.len - 1] == ']' else { return false; }
    out.clear();

    var rem = trim_ascii(t[1..t.len - 1]);
    var item: u8[>..] = [];
    while rem.len > 0 {
        let elem, next_rem = take_top_csv(rem);
        rem = next_rem;
        guard elem.len > 0 else { return false; }
        guard parse_toml_string(elem, item) else { return false; }
        if out.len > 0 { out.push(sep); }
        out.append(item[..]);
    }
    return true;
}

fn parse_toml_bounded<B>(val: const u8[:], dst: B&, tmp: u8[>..]&) -> bool {
    guard parse_toml_string(val, tmp) else { return false; }
    return set_bounded(dst, tmp[..]);
}

fn parse_toml_path(val: const u8[:], dst: PathRef&, arena: PathOverflowArena&, tmp: u8[>..]&) -> bool {
    guard parse_toml_string(val, tmp) else { return false; }
    return path_ref_set(dst, arena, tmp[..]);
}

fn apply_profile_field(key: const u8[:], val: const u8[:], rule: ProfileRule&, tmp: u8[>..]&) -> bool {
    if key == "opt" { return parse_toml_bounded(val, rule.opt, tmp); }
    if key == "debug" {
        let b, ok = parse_toml_bool(val);
        guard ok else { return false; }
        rule.has_debug = true;
        rule.debug = b;
        return true;
    }
    if key == "sanitize" {
        guard parse_toml_array(val, tmp, ',') else { return false; }
        return set_bounded(rule.sanitizers, tmp[..]);
    }
    return false;
}

fn parse_profile_inline_table(
    raw:      const u8[:],
    profile:  const u8[:],
    ns_glob:  const u8[:],
    out_rule: ProfileRule&,
) -> bool {
    let t = trim_ascii(raw);
    guard t.len >= 2 && t[0] == '{' && t[t.len - 1] == '}' else { return false; }
    out_rule = ProfileRule { .. };
    guard set_bounded(out_rule.profile, profile) else { return false; }
    guard set_bounded(out_rule.ns_glob, ns_glob) else { return false; }

    var rem = trim_ascii(t[1..t.len - 1]);
    var kbuf: u8[>..] = [];
    var vbuf: u8[>..] = [];
    while rem.len > 0 {
        let entry, next_rem = take_top_csv(rem);
        rem = next_rem;
        guard entry.len > 0 else { return false; }
        let eq_idx = find_eq_outside_quotes(entry);
        guard eq_idx > 0 && eq_idx < entry.len else { return false; }
        guard parse_toml_key(entry[..eq_idx], kbuf) else { return false; }
        let val = trim_ascii(entry[eq_idx + 1..]);
        guard val.len > 0 else { return false; }
        guard apply_profile_field(kbuf[..], val, out_rule, vbuf) else { return false; }
    }
    return true;
}

fn apply_nonneg_i64(val: const u8[:], min_val: i64, dst: i64&) -> bool {
    let v, ok = parse_i64(val);
    guard ok && v >= min_val else { return false; }
    dst = v;
    return true;
}

fn apply_build_int_kv(key: const u8[:], val: const u8[:], cfg: ClutchConfig&) -> i32 {
    if key == "max_shard_mb" { return if apply_nonneg_i64(val, 1, cfg.max_shard_mb) { 1 } else { 0 }; }
    if key == "coalesce_kb" { return if apply_nonneg_i64(val, 0, cfg.coalesce_kb) { 1 } else { 0 }; }
    return apply_build_cache_int_kv(key, val, cfg);
}

fn apply_build_cache_int_kv(key: const u8[:], val: const u8[:], cfg: ClutchConfig&) -> i32 {
    if key == "cache_max_gb" { return if apply_nonneg_i64(val, 0, cfg.cache_max_gb) { 1 } else { 0 }; }
    if key == "cache_max_days" { return if apply_nonneg_i64(val, 0, cfg.cache_max_days) { 1 } else { 0 }; }
    return -1;
}

fn apply_build_kv(key: const u8[:], val: const u8[:], cfg: ClutchConfig&, tmp: u8[>..]&) -> bool {
    guard val.len > 0 else { return false; }
    let int_rc = apply_build_int_kv(key, val, cfg);
    if int_rc >= 0 { return int_rc != 0; }
    if key == "jobs" {
        if val[0] == '"' || val[0] == '\'' {
            guard parse_toml_string(val, tmp) && tmp[..] == "auto" else { return false; }
            cfg.jobs = 0;
            return true;
        }
        return apply_nonneg_i64(val, 0, cfg.jobs);
    }
    if key == "default_profile" { return parse_toml_bounded(val, cfg.default_profile, tmp); }
    if key == "lto" { return parse_toml_bounded(val, cfg.lto, tmp); }
    if key == "launcher" { return parse_toml_bounded(val, cfg.launcher, tmp); }
    if key == "keep_shards" {
        let b, ok = parse_toml_bool(val);
        guard ok else { return false; }
        cfg.keep_shards = b;
        return true;
    }
    return true;
}

fn apply_toolchain_kv(key: const u8[:], val: const u8[:], cfg: ClutchConfig&, tmp: u8[>..]&) -> bool {
    if key == "cc" { return parse_toml_path(val, cfg.cc, cfg.path_arena, tmp); }
    if key == "cc_flags" { return parse_toml_array(val, cfg.cc_flags, '\n'); }
    if key == "passthrough_flags" { return parse_toml_array(val, cfg.passthrough_flags, '\n'); }
    if key == "ld_flags" { return parse_toml_array(val, cfg.ld_flags, '\n'); }
    return true;
}

fn apply_dll_kv(
    key:   const u8[:],
    val:   const u8[:],
    dll:   DllTarget&,
    arena: PathOverflowArena&,
    tmp:   u8[>..]&,
) -> bool {
    if key == "name" { return parse_toml_bounded(val, dll.name, tmp); }
    if key == "entry" { return parse_toml_path(val, dll.entry, arena, tmp); }
    if key == "out_dir" { return parse_toml_path(val, dll.out_dir, arena, tmp); }
    if key == "out_dll" { return parse_toml_path(val, dll.out_dll, arena, tmp); }
    if key == "out_header" { return parse_toml_path(val, dll.out_header, arena, tmp); }
    if key == "watch_dirs" {
        guard parse_toml_array(val, tmp, '\n') else { return false; }
        return path_ref_set(dll.watch_dirs, arena, tmp[..]);
    }
    if key == "goose_flags" {
        guard parse_toml_array(val, tmp, '\n') else { return false; }
        return set_bounded(dll.goose_flags, tmp[..]);
    }
    return true;
}

fn find_section_close(line: const u8[:], start: i64, is_array: bool) -> i64 {
    var qs = QuoteState { .. };
    for i in start..line.len {
        let c = line[i];
        if !quote_step(qs, c) { continue; }
        if c == '[' { return -1; }
        if c == ']' {
            if is_array {
                if i + 1 < line.len && line[i + 1] == ']' && i + 2 == line.len {
                    return i;
                }
                return -1;
            }
            if i + 1 == line.len { return i; }
            return -1;
        }
    }
    return -1;
}

fn parse_section_header(
    line:        const u8[:],
    sec:         i32&,
    cur_profile: u8[..64]&,
    cfg:         ClutchConfig&,
) -> bool {
    if starts_with(line, "[[") {
        let close_idx = find_section_close(line, 2, true);
        guard close_idx >= 2 && close_idx <= line.len else { return false; }
        let name = trim_ascii(line[2..close_idx]);
        guard name.len > 0 else { return false; }
        if name == "dll" {
            cfg.dlls.push(DllTarget { .. });
            sec = SEC_DLL;
        } else {
            sec = SEC_UNKNOWN;
        }
        return true;
    }

    let close_idx = find_section_close(line, 1, false);
    guard close_idx >= 1 && close_idx <= line.len else { return false; }
    let name = trim_ascii(line[1..close_idx]);
    guard name.len > 0 else { return false; }

    if name == "build" {
        sec = SEC_BUILD;
        return true;
    }
    if name == "toolchain" {
        sec = SEC_TOOLCHAIN;
        return true;
    }
    if name.len >= 8 && name[..8] == "profile." {
        var pname = trim_ascii(name[8..]);
        var pbuf: u8[>..] = [];
        guard parse_toml_key(pname, pbuf) else { return false; }
        guard set_bounded(cur_profile, pbuf[..]) else { return false; }
        sec = SEC_PROFILE;
        return true;
    }

    sec = SEC_UNKNOWN;
    return true;
}

fn dispatch_config_entry(
    sec:         i32,
    cur_profile: const u8[:],
    key:         const u8[:],
    val:         const u8[:],
    cfg:         ClutchConfig&,
    vbuf:        u8[>..]&,
) -> bool {
    if sec == SEC_BUILD {
        return apply_build_kv(key, val, cfg, vbuf);
    }
    if sec == SEC_TOOLCHAIN {
        return apply_toolchain_kv(key, val, cfg, vbuf);
    }
    if sec == SEC_PROFILE {
        var rule = ProfileRule { .. };
        guard parse_profile_inline_table(val, cur_profile, key, rule) else {
            return false;
        }
        cfg.rules.push(rule);
        return true;
    }
    if sec == SEC_DLL {
        guard cfg.dlls.len > 0 else { return false; }
        let d .= cfg.dlls[cfg.dlls.len - 1];
        return apply_dll_kv(key, val, d, cfg.path_arena, vbuf);
    }
    return true;
}

fn next_line_cursor(text: const u8[:], pos: i64&) -> const u8[:] {
    let p = pos;
    guard p >= 0 && p < text.len else {
        pos = text.len;
        return text[text.len..];
    }
    let line, rest = take_next_line(text[p..]);
    pos = text.len - rest.len;
    return line;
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
    path_ref_clear(dst.cache_dir);
    path_ref_copy(dst.cc, dst.path_arena, src.cc, src.path_arena);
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

fn parse_config_toml_into(text: const u8[:], cfg: ClutchConfig&) -> bool {
    ensure_config_defaults(cfg);

    var pos: i64 = 0;
    if text.len >= 3 && text[0] == 0xEF && text[1] == 0xBB && text[2] == 0xBF {
        pos = 3;
    }

    var sec:         i32      = SEC_ROOT;
    var cur_profile: u8[..64] = [];
    var kbuf:        u8[>..]  = [];
    var vbuf:        u8[>..]  = [];
    var joined:      u8[>..]  = [];
    let tlen = text.len;

    while pos < tlen {
        let raw_line = next_line_cursor(text, pos);
        let line, ok_line = strip_toml_comment(raw_line);
        guard ok_line else { return false; }
        if line.len == 0 {
            continue;
        }

        if line[0] == '[' {
            guard parse_section_header(line, sec, cur_profile, cfg) else { return false; }
            continue;
        }

        let eq_idx = find_eq_outside_quotes(line);
        guard eq_idx > 0 && eq_idx < line.len else { return false; }
        guard parse_toml_key(line[..eq_idx], kbuf) else { return false; }

        let rhs = trim_ascii(line[eq_idx + 1..]);
        guard rhs.len > 0 else { return false; }

        if rhs[0] == '[' || rhs[0] == '{' {
            var depth: i64 = 0;
            guard toml_bracket_delta(rhs, depth) else { return false; }
            if depth > 0 {
                joined.clear();
                joined.append(rhs);
                while depth > 0 {
                    guard pos < text.len else { return false; }
                    let cont_raw = next_line_cursor(text, pos);
                    let cont_line, ok_cont = strip_toml_comment(cont_raw);
                    guard ok_cont else { return false; }
                    if cont_line.len == 0 {
                        continue;
                    }
                    joined.push(' ');
                    joined.append(cont_line);
                    guard toml_bracket_delta(cont_line, depth) else { return false; }
                }
                guard dispatch_config_entry(sec, cur_profile[..], kbuf[..], joined[..], cfg, vbuf) else {
                    return false;
                }
                continue;
            }
        }

        guard dispatch_config_entry(sec, cur_profile[..], kbuf[..], rhs, cfg, vbuf) else {
            return false;
        }
    }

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

fn apply_env_int_kv(key: const u8[:], v: const u8[:], cfg: ClutchConfig&) -> i32 {
    if key == "CLUTCH_JOBS" {
        if v == "auto" {
            cfg.jobs = 0;
            return 1;
        }
        return if apply_nonneg_i64(v, 0, cfg.jobs) { 1 } else { 0 };
    }
    if key == "CLUTCH_CACHE_MAX_GB" { return if apply_nonneg_i64(v, 0, cfg.cache_max_gb) { 1 } else { 0 }; }
    if key == "CLUTCH_CACHE_MAX_DAYS" { return if apply_nonneg_i64(v, 0, cfg.cache_max_days) { 1 } else { 0 }; }
    return -1;
}

fn apply_env_kv(key: const u8[:], val: const u8[:], cfg: ClutchConfig&) -> bool {
    let v = trim_ascii(val);
    guard v.len > 0 else { return false; }
    let int_rc = apply_env_int_kv(key, v, cfg);
    if int_rc >= 0 { return int_rc != 0; }
    if key == "CLUTCH_PROFILE" { return set_bounded(cfg.default_profile, v); }
    if key == "CLUTCH_OPT" { return set_bounded(cfg.opt_override, v); }
    if key == "CLUTCH_LTO" { return set_bounded(cfg.lto, v); }
    if key == "CLUTCH_CACHE_DIR" { return path_ref_set(cfg.cache_dir, cfg.path_arena, v); }
    if key == "CLUTCH_REAL_CC" { return path_ref_set(cfg.cc, cfg.path_arena, v); }
    return false;
}

fn apply_env_overrides(cfg: ClutchConfig&) {
    ensure_config_defaults(cfg);
    let keys: (const u8[:])[8] = [
        "CLUTCH_PROFILE",
        "CLUTCH_OPT",
        "CLUTCH_JOBS",
        "CLUTCH_LTO",
        "CLUTCH_CACHE_DIR",
        "CLUTCH_REAL_CC",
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
