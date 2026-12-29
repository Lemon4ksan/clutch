// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// RUN: goose build -o %t.exe %s
// RUN: %t.exe
import std;
import os;
import goose_core from "github.com/Lemon4ksan/goose-core@v0.1.0";
import toml from "github.com/Lemon4ksan/goose-toml@v0.1.0";
import cli from "github.com/Lemon4ksan/goose-cli@v0.1.0";
import clutch_cli from "../..";

fn push_arg(argv_nul: u8[>..]&, s: const u8[:]) {
    argv_nul.append(s);
    argv_nul.push(0);
}

fn push_u16_le(buf: u8[>..]&, v: u64) {
    buf.push((v & 0xFF) as u8);
    buf.push(((v >> 8) & 0xFF) as u8);
}

fn push_u32_le(buf: u8[>..]&, v: u64) {
    buf.push((v & 0xFF) as u8);
    buf.push(((v >> 8) & 0xFF) as u8);
    buf.push(((v >> 16) & 0xFF) as u8);
    buf.push(((v >> 24) & 0xFF) as u8);
}

fn push_u64_le(buf: u8[>..]&, v: u64) {
    push_u32_le(buf, v & 0xFFFFFFFF);
    push_u32_le(buf, (v >> 32) & 0xFFFFFFFF);
}

fn push_zeros(buf: u8[>..]&, count: i64) {
    for _ in count {
        buf.push(0);
    }
}

fn push_fixed_str(buf: u8[>..]&, s: const u8[:], width: i64) {
    for i in width {
        if i < s.len {
            buf.push(s[i]);
        } else {
            buf.push(0);
        }
    }
}

fn find_c_compiler(out: u8[>..]&) -> bool {
    if clutch_sys::find_on_path("gcc", "", out) { return true; }
    out.clear();
    if clutch_sys::find_on_path("clang", "", out) { return true; }
    out.clear();
    if clutch_sys::find_on_path("cc", "", out) { return true; }
    return false;
}

fn strip_cr_and_check_lines(raw: const u8[:], expected: const u8[:]) -> bool {
    var clean: u8[>..] = [];
    for b in raw {
        if b != '\r' {
            clean.push(b);
        }
    }
    return clean[..] == expected;
}

fn build_test_helper(tmp_dir: const u8[:], cc: const u8[:], exe_out: u8[>..]&) -> bool {
    var src_path: u8[>..] = [];
    src_path.append(tmp_dir);
    src_path.append("/helper.c");

    exe_out.clear();
    exe_out.append(tmp_dir);
    if clutch_sys::host_os() == 1 {
        exe_out.append("/helper.exe");
    } else {
        exe_out.append("/helper");
    }

    let c_src = """
        #include <stdio.h>
        #include <stdlib.h>
        #include <string.h>

        static volatile unsigned char g_touch[262144];

        int main(int argc, char **argv) {
            if (argc >= 2 && strcmp(argv[1], "--argv") == 0) {
                for (int i = 2; i < argc; i++) {
                    printf("[%s]\n", argv[i]);
                }
                return 0;
            }
            if (argc >= 2 && strcmp(argv[1], "--work") == 0) {
                for (size_t i = 0; i < sizeof(g_touch); i += 4096) {
                    g_touch[i] = (unsigned char)(i & 0xFF);
                }
                printf("cwd_ok\n");
                return 0;
            }
            if (argc >= 3 && strcmp(argv[1], "--exit") == 0) {
                return atoi(argv[2]);
            }
            return 0;
        }
        """;

    guard write_file(src_path[..], c_src) else { return false; }

    var argv_nul: u8[>..] = [];
    push_arg(argv_nul, cc);
    push_arg(argv_nul, src_path[..]);
    push_arg(argv_nul, "-o");
    push_arg(argv_nul, exe_out[..]);

    var build_out: u8[>..] = [];
    let rc = clutch_sys::exec_argv_capture(argv_nul[..], build_out);
    return rc == 0 && file_exists(exe_out[..]);
}

fn test_env_self_path_and_passthrough(tmp_dir: const u8[:], helper_exe: const u8[:]) {
    assert(clutch_sys::cpu_count() >= 1);
    assert(clutch_sys::avail_mem_mb() > 0);
    let hos = clutch_sys::host_os();
    assert(hos >= 1 && hos <= 3);
    assert(clutch_sys::pid() > 0);

    var exe_path: u8[>..] = [];
    assert(clutch_sys::self_exe(exe_path));
    assert(exe_path.len > 0);
    assert(file_exists(exe_path[..]));

    assert(clutch_sys::setenv("CLUTCH_SYS_TEST_VAR", "hello_clutch_42"));
    var env_read: u8[>..] = [];
    assert(env("CLUTCH_SYS_TEST_VAR", env_read));
    assert(env_read[..] == "hello_clutch_42");

    // Verify find_on_path skips skip_dir (and its subdirectories) even when first in PATH.
    var skip_root: u8[>..] = [];
    skip_root.append(tmp_dir);
    skip_root.append("/shims");
    var skip_sub: u8[>..] = [];
    skip_sub.append(skip_root[..]);
    skip_sub.append("/gcc");
    var real_dir: u8[>..] = [];
    real_dir.append(tmp_dir);
    real_dir.append("/real_bin");

    assert(clutch_sys::mkdir_p(skip_sub[..]));
    assert(clutch_sys::mkdir_p(real_dir[..]));

    var fake_skip: u8[>..] = [];
    fake_skip.append(skip_sub[..]);
    var fake_real: u8[>..] = [];
    fake_real.append(real_dir[..]);
    if hos == 1 {
        fake_skip.append("/clutch_dummy_cc.exe");
        fake_real.append("/clutch_dummy_cc.exe");
    } else {
        fake_skip.append("/clutch_dummy_cc");
        fake_real.append("/clutch_dummy_cc");
    }
    assert(clutch_sys::copy_file(helper_exe, fake_skip[..]));
    assert(clutch_sys::copy_file(helper_exe, fake_real[..]));

    var old_path: u8[>..] = [];
    env("PATH", old_path);

    var new_path: u8[>..] = [];
    new_path.append(skip_sub[..]);
    if hos == 1 {
        new_path.push(';');
    } else {
        new_path.push(':');
    }
    new_path.append(real_dir[..]);
    if old_path.len > 0 {
        if hos == 1 {
            new_path.push(';');
        } else {
            new_path.push(':');
        }
        new_path.append(old_path[..]);
    }
    assert(clutch_sys::setenv("PATH", new_path[..]));

    var found: u8[>..] = [];
    assert(clutch_sys::find_on_path("clutch_dummy_cc", skip_root[..], found));
    var abs_real: u8[>..] = [];
    assert(clutch_sys::abs_path(fake_real[..], abs_real));
    assert(found[..] == abs_real[..]);

    // Restore PATH before continuing.
    clutch_sys::setenv("PATH", old_path[..]);

    // Verify exec_argv_passthrough returns exact child exit codes.
    var argv_ok: u8[>..] = [];
    push_arg(argv_ok, helper_exe);
    push_arg(argv_ok, "--exit");
    push_arg(argv_ok, "0");
    assert(clutch_sys::exec_argv_passthrough(argv_ok[..]) == 0);

    var argv_err: u8[>..] = [];
    push_arg(argv_err, helper_exe);
    push_arg(argv_err, "--exit");
    push_arg(argv_err, "7");
    assert(clutch_sys::exec_argv_passthrough(argv_err[..]) == 7);
}

fn test_argv_nul_spaces_and_quotes(helper_exe: const u8[:]) {
    var argv_nul: u8[>..] = [];
    push_arg(argv_nul, helper_exe);
    push_arg(argv_nul, "--argv");
    push_arg(argv_nul, "hello world");
    push_arg(argv_nul, "a\"b");
    push_arg(argv_nul, "a\\\"b");
    push_arg(argv_nul, "C:\\Program Files\\clutch test\\");
    push_arg(argv_nul, "");
    push_arg(argv_nul, "plain");

    var out: u8[>..] = [];
    let rc = clutch_sys::exec_argv_capture(argv_nul[..], out);
    assert(rc == 0);

    let expected = "[hello world]\n[a\"b]\n[a\\\"b]\n[C:\\Program Files\\clutch test\\]\n[]\n[plain]\n";
    assert(strip_cr_and_check_lines(out[..], expected));

    // Verify heap-overflow fallback (> 1024 fast_buf and > 4096 chunk size) in exec_argv_capture.
    var big_arg: u8[>..] = [];
    for _ in 5000 {
        big_arg.push('Z');
    }
    var big_argv: u8[>..] = [];
    push_arg(big_argv, helper_exe);
    push_arg(big_argv, "--argv");
    push_arg(big_argv, big_arg[..]);

    var big_out: u8[>..] = [];
    assert(clutch_sys::exec_argv_capture(big_argv[..], big_out) == 0);
    var big_expected: u8[>..] = [];
    big_expected.push('[');
    big_expected.append(big_arg[..]);
    big_expected.append("]\n");
    assert(strip_cr_and_check_lines(big_out[..], big_expected[..]));
}

fn test_parallel_pool_and_rss(tmp_dir: const u8[:], helper_exe: const u8[:]) {
    var abs_helper: u8[>..] = [];
    assert(clutch_sys::abs_path(helper_exe, abs_helper));

    var work_dir: u8[>..] = [];
    work_dir.append(tmp_dir);
    work_dir.append("/pool_cwd");
    assert(clutch_sys::mkdir_p(work_dir[..]));

    assert(clutch_sys::pool_init(4));

    var out0: u8[>..] = [];
    out0.append(tmp_dir);
    out0.append("/pool_0.txt");
    var out1: u8[>..] = [];
    out1.append(tmp_dir);
    out1.append("/pool_1.txt");
    var out2: u8[>..] = [];
    out2.append(tmp_dir);
    out2.append("/pool_2.txt");
    var out3: u8[>..] = [];
    out3.append(tmp_dir);
    out3.append("/pool_3.txt");

    var argv_nul: u8[>..] = [];
    push_arg(argv_nul, abs_helper[..]);
    push_arg(argv_nul, "--work");

    assert(clutch_sys::pool_spawn(0, argv_nul[..], out0[..], work_dir[..]));
    assert(clutch_sys::pool_spawn(1, argv_nul[..], out1[..], work_dir[..]));
    assert(clutch_sys::pool_spawn(2, argv_nul[..], out2[..], work_dir[..]));
    assert(clutch_sys::pool_spawn(3, argv_nul[..], out3[..], work_dir[..]));

    // Spawning into an active or out-of-range slot must fail cleanly.
    assert(!clutch_sys::pool_spawn(0, argv_nul[..], out0[..], work_dir[..]));
    assert(!clutch_sys::pool_spawn(4, argv_nul[..], out0[..], work_dir[..]));

    var seen: i64[4] = [0, 0, 0, 0];
    for _ in 4 {
        var exit_code:  i32 = -1;
        var rss_kb:     i64 = 0;
        var elapsed_ms: i64 = -1;
        let slot = clutch_sys::pool_wait_any(exit_code, rss_kb, elapsed_ms);
        assert(slot >= 0 && slot < 4);
        assert(exit_code == 0);
        assert(rss_kb > 0);
        assert(elapsed_ms >= 0);
        seen[slot] += 1;
    }

    for i in 4 {
        assert(seen[i] == 1);
    }

    var empty_exit: i32 = 0;
    var empty_rss:  i64 = 0;
    var empty_ms:   i64 = 0;
    assert(clutch_sys::pool_wait_any(empty_exit, empty_rss, empty_ms) == -1);

    var log_buf: u8[>..] = [];
    assert(read_file(out0[..], log_buf));
    assert(strip_cr_and_check_lines(log_buf[..], "cwd_ok\n"));

    // Verify non-zero exit code + empty out_path/cwd handling in pool_spawn.
    var fail_argv: u8[>..] = [];
    push_arg(fail_argv, abs_helper[..]);
    push_arg(fail_argv, "--exit");
    push_arg(fail_argv, "9");
    assert(clutch_sys::pool_spawn(0, fail_argv[..], "", ""));
    var f_exit: i32 = 0;
    var f_rss:  i64 = 0;
    var f_ms:   i64 = -1;
    assert(clutch_sys::pool_wait_any(f_exit, f_rss, f_ms) == 0);
    assert(f_exit == 9);
    assert(f_rss > 0);
    assert(f_ms >= 0);
}

fn test_fs_atomic_rename_hardlink_walk(tmp_dir: const u8[:]) {
    var fs_dir: u8[>..] = [];
    fs_dir.append(tmp_dir);
    fs_dir.append("/fs_case");

    var nested: u8[>..] = [];
    nested.append(fs_dir[..]);
    nested.append("/sub/deep");
    assert(clutch_sys::mkdir_p(nested[..]));
    assert(is_dir(nested[..]));

    var src_file: u8[>..] = [];
    src_file.append(fs_dir[..]);
    src_file.append("/alpha.txt");
    var tmp_file: u8[>..] = [];
    tmp_file.append(fs_dir[..]);
    tmp_file.append("/alpha.tmp");
    assert(write_file(tmp_file[..], "new_payload_12345"));
    assert(write_file(src_file[..], "old"));

    assert(clutch_sys::atomic_rename(tmp_file[..], src_file[..]));
    assert(!file_exists(tmp_file[..]));
    assert(clutch_sys::file_size(src_file[..]) == 17);

    var rd: u8[>..] = [];
    assert(read_file(src_file[..], rd));
    assert(rd[..] == "new_payload_12345");

    let mt = clutch_sys::file_mtime(src_file[..]);
    assert(mt > 1000000000);
    assert(clutch_sys::touch_mtime(src_file[..]));
    assert(clutch_sys::file_mtime(src_file[..]) >= mt);

    var link_dst: u8[>..] = [];
    link_dst.append(fs_dir[..]);
    link_dst.append("/linked.txt");
    assert(write_file(link_dst[..], "stale"));
    assert(clutch_sys::hardlink_or_copy(src_file[..], link_dst[..]));
    // Self-hardlink must be a safe no-op, and self-copy must fail without truncating `src_file`.
    assert(clutch_sys::hardlink_or_copy(src_file[..], src_file[..]));
    assert(!clutch_sys::copy_file(src_file[..], src_file[..]));
    assert(clutch_sys::file_size(src_file[..]) == 17);

    rd.clear();
    assert(read_file(src_file[..], rd));
    assert(rd[..] == "new_payload_12345");

    rd.clear();
    assert(read_file(link_dst[..], rd));
    assert(rd[..] == "new_payload_12345");

    // Populate tree for walk_files and verify ignored dirs + sorting + forward slashes.
    var f1: u8[>..] = [];
    f1.append(fs_dir[..]);
    f1.append("/sub/deep/z.goose");
    assert(write_file(f1[..], "z"));

    var f2: u8[>..] = [];
    f2.append(fs_dir[..]);
    f2.append("/mid/m.goose");
    var mid_dir: u8[>..] = [];
    mid_dir.append(fs_dir[..]);
    mid_dir.append("/mid");
    assert(clutch_sys::mkdir_p(mid_dir[..]));
    assert(write_file(f2[..], "m"));

    var skip_dirs: const u8[:][5] = [".git", "build", "bin", ".lit", "tests"];
    for sdir in skip_dirs {
        var sd: u8[>..] = [];
        sd.append(fs_dir[..]);
        sd.push('/');
        sd.append(sdir);
        assert(clutch_sys::mkdir_p(sd[..]));
        sd.append("/ignored.txt");
        assert(write_file(sd[..], "skip"));
    }

    var walked: u8[>..] = [];
    assert(clutch_sys::walk_files(fs_dir[..], walked));
    assert(walked[..] == "alpha.txt\nlinked.txt\nmid/m.goose\nsub/deep/z.goose\n");

    // Verify empty directory returns true with 0 lines, and missing path returns false.
    var empty_dir: u8[>..] = [];
    empty_dir.append(fs_dir[..]);
    empty_dir.append("/empty_dir");
    assert(clutch_sys::mkdir_p(empty_dir[..]));
    var empty_walked: u8[>..] = [];
    assert(clutch_sys::walk_files(empty_dir[..], empty_walked));
    assert(empty_walked.len == 0);

    var missing_dir: u8[>..] = [];
    missing_dir.append(fs_dir[..]);
    missing_dir.append("/no_such_dir");
    assert(!clutch_sys::walk_files(missing_dir[..], empty_walked));

    // Verify heap-overflow fallback (> 4096 bytes) for walk_files and (> 1024 bytes) for abs_path.
    var many_dir: u8[>..] = [];
    many_dir.append(fs_dir[..]);
    many_dir.append("/many");
    assert(clutch_sys::mkdir_p(many_dir[..]));
    for idx in 90 {
        var fpath: u8[>..] = [];
        fpath.append(many_dir[..]);
        fpath.append("/clutch_walk_overflow_probe_file_with_long_name_");
        fpath.push(('0' + ((idx / 10) % 10)) as u8);
        fpath.push(('0' + (idx % 10)) as u8);
        fpath.append(".txt");
        assert(write_file(fpath[..], "x"));
    }
    var many_walked: u8[>..] = [];
    assert(clutch_sys::walk_files(many_dir[..], many_walked));
    assert(many_walked.len > 4500);

    var long_rel: u8[>..] = [];
    long_rel.append(fs_dir[..]);
    for _ in 1200 {
        long_rel.push('a');
    }
    var long_abs: u8[>..] = [];
    assert(clutch_sys::abs_path(long_rel[..], long_abs));
    assert(long_abs.len > 1200);

    assert(clutch_sys::remove_tree(fs_dir[..]));
    assert(!is_dir(fs_dir[..]));
}

fn test_obj_section_reader(tmp_dir: const u8[:], cc: const u8[:]) {
    var obj_dir: u8[>..] = [];
    obj_dir.append(tmp_dir);
    obj_dir.append("/obj_case");
    assert(clutch_sys::mkdir_p(obj_dir[..]));

    var c_path: u8[>..] = [];
    c_path.append(obj_dir[..]);
    c_path.append("/sample.c");
    var o_path: u8[>..] = [];
    o_path.append(obj_dir[..]);
    o_path.append("/sample.o");
    var od_path: u8[>..] = [];
    od_path.append(obj_dir[..]);
    od_path.append("/sample_dbg.o");

    let c_code = """
        const char k_ro_banner[64] = "clutch_rodata_probe_0123456789";
        int g_rw_counter = 7;
        int add_pair(int a, int b) { return a + b + k_ro_banner[0] + g_rw_counter; }
        """;
    assert(write_file(c_path[..], c_code));

    var argv1: u8[>..] = [];
    push_arg(argv1, cc);
    push_arg(argv1, "-c");
    push_arg(argv1, c_path[..]);
    push_arg(argv1, "-o");
    push_arg(argv1, o_path[..]);
    var cc_out: u8[>..] = [];
    assert(clutch_sys::exec_argv_capture(argv1[..], cc_out) == 0);

    var tb: i64 = 0;
    var rb: i64 = 0;
    var db: i64 = 0;
    assert(clutch_sys::read_obj_sections(o_path[..], tb, rb, db));
    assert(tb > 0);
    assert(rb > 0);
    assert(db > 0);

    // Compile with -g to verify COFF string-table (/offset) .debug_* sections do not inflate rodata.
    var argv2: u8[>..] = [];
    push_arg(argv2, cc);
    push_arg(argv2, "-g");
    push_arg(argv2, "-c");
    push_arg(argv2, c_path[..]);
    push_arg(argv2, "-o");
    push_arg(argv2, od_path[..]);
    cc_out.clear();
    assert(clutch_sys::exec_argv_capture(argv2[..], cc_out) == 0);

    var tb_d: i64 = 0;
    var rb_d: i64 = 0;
    var db_d: i64 = 0;
    assert(clutch_sys::read_obj_sections(od_path[..], tb_d, rb_d, db_d));
    assert(tb_d > 0);
    assert(rb_d == rb);

    // Synthetic COFF with /4 long section name in string table (.rodata$probe).
    var coff_buf: u8[>..] = [];
    push_u16_le(coff_buf, 0x8664); // AMD64
    push_u16_le(coff_buf, 2);      // NumberOfSections
    push_u32_le(coff_buf, 0);      // TimeDateStamp
    push_u32_le(coff_buf, 100);    // PointerToSymbolTable = 20 + 2*40
    push_u32_le(coff_buf, 0);      // NumberOfSymbols
    push_u16_le(coff_buf, 0);      // SizeOfOptionalHeader
    push_u16_le(coff_buf, 0);      // Characteristics
    // Section 0: .text (16 bytes)
    push_fixed_str(coff_buf, ".text", 8);
    push_u32_le(coff_buf, 0);
    push_u32_le(coff_buf, 0);
    push_u32_le(coff_buf, 16);         // SizeOfRawData
    push_u32_le(coff_buf, 0);
    push_zeros(coff_buf, 12);
    push_u32_le(coff_buf, 0x60000020); // CNT_CODE | MEM_EXECUTE | MEM_READ
    // Section 1: /4 -> .rodata$probe (24 bytes)
    push_fixed_str(coff_buf, "/4", 8);
    push_u32_le(coff_buf, 0);
    push_u32_le(coff_buf, 0);
    push_u32_le(coff_buf, 24);         // SizeOfRawData
    push_u32_le(coff_buf, 0);
    push_zeros(coff_buf, 12);
    push_u32_le(coff_buf, 0x40000040); // CNT_INITIALIZED_DATA | MEM_READ
    // String table at offset 100: size=18 (4 + ".rodata$probe\0")
    push_u32_le(coff_buf, 18);
    coff_buf.append(".rodata$probe");
    coff_buf.push(0);

    var syn_coff: u8[>..] = [];
    syn_coff.append(obj_dir[..]);
    syn_coff.append("/syn_coff.o");
    assert(write_file(syn_coff[..], coff_buf[..]));
    assert(clutch_sys::read_obj_sections(syn_coff[..], tb, rb, db));
    assert(tb == 16 && rb == 24 && db == 0);

    // Synthetic ELF64 (little-endian) with .text (32), .rodata (12), .data (8), and non-alloc .comment (99).
    var elf_buf: u8[>..] = [];
    elf_buf.push(0x7F);
    elf_buf.push('E');
    elf_buf.push('L');
    elf_buf.push('F');
    elf_buf.push(2); // ELFCLASS64
    elf_buf.push(1); // ELFDATA2LSB
    elf_buf.push(1); // EV_CURRENT
    push_zeros(elf_buf, 9);
    push_u16_le(elf_buf, 1);  // ET_REL
    push_u16_le(elf_buf, 62); // EM_X86_64
    push_u32_le(elf_buf, 1);  // EV_CURRENT
    push_u64_le(elf_buf, 0);  // e_entry
    push_u64_le(elf_buf, 0);  // e_phoff
    push_u64_le(elf_buf, 64); // e_shoff
    push_u32_le(elf_buf, 0);  // e_flags
    push_u16_le(elf_buf, 64); // e_ehsize
    push_u16_le(elf_buf, 0);  // e_phentsize
    push_u16_le(elf_buf, 0);  // e_phnum
    push_u16_le(elf_buf, 64); // e_shentsize
    push_u16_le(elf_buf, 4);  // e_shnum
    push_u16_le(elf_buf, 0);  // e_shstrndx
    // Shdr 0: SHF_ALLOC | SHF_EXECINSTR (32 bytes)
    push_u32_le(elf_buf, 0);
    push_u32_le(elf_buf, 1);
    push_u64_le(elf_buf, 6);
    push_u64_le(elf_buf, 0);
    push_u64_le(elf_buf, 0);
    push_u64_le(elf_buf, 32);
    push_zeros(elf_buf, 24);
    // Shdr 1: SHF_ALLOC (12 bytes)
    push_u32_le(elf_buf, 0);
    push_u32_le(elf_buf, 1);
    push_u64_le(elf_buf, 2);
    push_u64_le(elf_buf, 0);
    push_u64_le(elf_buf, 0);
    push_u64_le(elf_buf, 12);
    push_zeros(elf_buf, 24);
    // Shdr 2: SHF_ALLOC | SHF_WRITE (8 bytes)
    push_u32_le(elf_buf, 0);
    push_u32_le(elf_buf, 1);
    push_u64_le(elf_buf, 3);
    push_u64_le(elf_buf, 0);
    push_u64_le(elf_buf, 0);
    push_u64_le(elf_buf, 8);
    push_zeros(elf_buf, 24);
    // Shdr 3: non-alloc metadata (99 bytes)
    push_u32_le(elf_buf, 0);
    push_u32_le(elf_buf, 1);
    push_u64_le(elf_buf, 0);
    push_u64_le(elf_buf, 0);
    push_u64_le(elf_buf, 0);
    push_u64_le(elf_buf, 99);
    push_zeros(elf_buf, 24);

    var syn_elf: u8[>..] = [];
    syn_elf.append(obj_dir[..]);
    syn_elf.append("/syn_elf.o");
    assert(write_file(syn_elf[..], elf_buf[..]));
    assert(clutch_sys::read_obj_sections(syn_elf[..], tb, rb, db));
    assert(tb == 32 && rb == 12 && db == 8);

    // Synthetic Mach-O 64 (little-endian) with LC_SEGMENT_64 (3 sections: __text 40, __const 16, __data 20).
    var macho_buf: u8[>..] = [];
    push_u32_le(macho_buf, 0xFEEDFACF); // MH_MAGIC_64
    push_u32_le(macho_buf, 0x01000007); // CPU_TYPE_X86_64
    push_u32_le(macho_buf, 3);
    push_u32_le(macho_buf, 1);          // MH_OBJECT
    push_u32_le(macho_buf, 1);          // ncmds = 1
    push_u32_le(macho_buf, 312);        // sizeofcmds = 72 + 3*80
    push_u32_le(macho_buf, 0);
    push_u32_le(macho_buf, 0);
    // LC_SEGMENT_64 (72 bytes)
    push_u32_le(macho_buf, 0x19);       // LC_SEGMENT_64
    push_u32_le(macho_buf, 312);        // cmdsize
    push_zeros(macho_buf, 56);          // segname..initprot
    push_u32_le(macho_buf, 3);          // nsects
    push_u32_le(macho_buf, 0);          // flags
    // section 0: __TEXT,__text (40 bytes)
    push_fixed_str(macho_buf, "__text", 16);
    push_fixed_str(macho_buf, "__TEXT", 16);
    push_u64_le(macho_buf, 0);
    push_u64_le(macho_buf, 40);
    push_zeros(macho_buf, 16);
    push_u32_le(macho_buf, 0x80000400); // S_ATTR_PURE_INSTRUCTIONS | S_ATTR_SOME_INSTRUCTIONS
    push_zeros(macho_buf, 12);
    // section 1: __TEXT,__const (16 bytes)
    push_fixed_str(macho_buf, "__const", 16);
    push_fixed_str(macho_buf, "__TEXT", 16);
    push_u64_le(macho_buf, 0);
    push_u64_le(macho_buf, 16);
    push_zeros(macho_buf, 16);
    push_u32_le(macho_buf, 0);
    push_zeros(macho_buf, 12);
    // section 2: __DATA,__data (20 bytes)
    push_fixed_str(macho_buf, "__data", 16);
    push_fixed_str(macho_buf, "__DATA", 16);
    push_u64_le(macho_buf, 0);
    push_u64_le(macho_buf, 20);
    push_zeros(macho_buf, 16);
    push_u32_le(macho_buf, 0);
    push_zeros(macho_buf, 12);

    var syn_macho: u8[>..] = [];
    syn_macho.append(obj_dir[..]);
    syn_macho.append("/syn_macho.o");
    assert(write_file(syn_macho[..], macho_buf[..]));
    assert(clutch_sys::read_obj_sections(syn_macho[..], tb, rb, db));
    assert(tb == 40 && rb == 16 && db == 20);

    // Truncated / malformed inputs must fail safely without OOB reads.
    var bad_trunc: u8[>..] = [];
    bad_trunc.append(obj_dir[..]);
    bad_trunc.append("/bad_trunc.o");
    assert(write_file(bad_trunc[..], elf_buf[..100]));
    assert(!clutch_sys::read_obj_sections(bad_trunc[..], tb, rb, db));
    assert(!clutch_sys::read_obj_sections(obj_dir[..], tb, rb, db));

    var bad_macho: u8[>..] = [];
    bad_macho.append(obj_dir[..]);
    bad_macho.append("/bad_macho.o");
    assert(write_file(bad_macho[..], macho_buf[..120]));
    assert(!clutch_sys::read_obj_sections(bad_macho[..], tb, rb, db));

    // Synthetic COFF BigObj with 2 sections (.text 18, .rdata 10).
    var bigobj_buf: u8[>..] = [];
    push_u16_le(bigobj_buf, 0x0000);     // Sig1
    push_u16_le(bigobj_buf, 0xFFFF);     // Sig2
    push_u16_le(bigobj_buf, 2);          // Version >= 2
    push_u16_le(bigobj_buf, 0x8664);     // AMD64
    push_u32_le(bigobj_buf, 0);          // TimeDateStamp
    // BigObj CLSID: C7 A1 BA D1 EE BA A9 4B AF 20 FA F6 6A A4 DC B8
    bigobj_buf.push(0xC7);
    bigobj_buf.push(0xA1);
    bigobj_buf.push(0xBA);
    bigobj_buf.push(0xD1);
    bigobj_buf.push(0xEE);
    bigobj_buf.push(0xBA);
    bigobj_buf.push(0xA9);
    bigobj_buf.push(0x4B);
    bigobj_buf.push(0xAF);
    bigobj_buf.push(0x20);
    bigobj_buf.push(0xFA);
    bigobj_buf.push(0xF6);
    bigobj_buf.push(0x6A);
    bigobj_buf.push(0xA4);
    bigobj_buf.push(0xDC);
    bigobj_buf.push(0xB8);
    push_u32_le(bigobj_buf, 0);          // SizeOfData
    push_u32_le(bigobj_buf, 0);          // Flags
    push_u32_le(bigobj_buf, 0);          // MetaDataSize
    push_u32_le(bigobj_buf, 0);          // MetaDataOffset
    push_u32_le(bigobj_buf, 2);          // NumberOfSections
    push_u32_le(bigobj_buf, 0);          // PointerToSymbolTable
    push_u32_le(bigobj_buf, 0);          // NumberOfSymbols
    // Section 0: .text (18 bytes)
    push_fixed_str(bigobj_buf, ".text", 8);
    push_u32_le(bigobj_buf, 0);
    push_u32_le(bigobj_buf, 0);
    push_u32_le(bigobj_buf, 18);
    push_u32_le(bigobj_buf, 0);
    push_zeros(bigobj_buf, 12);
    push_u32_le(bigobj_buf, 0x60000020);
    // Section 1: .rdata (10 bytes)
    push_fixed_str(bigobj_buf, ".rdata", 8);
    push_u32_le(bigobj_buf, 0);
    push_u32_le(bigobj_buf, 0);
    push_u32_le(bigobj_buf, 10);
    push_u32_le(bigobj_buf, 0);
    push_zeros(bigobj_buf, 12);
    push_u32_le(bigobj_buf, 0x40000040);

    var syn_bigobj: u8[>..] = [];
    syn_bigobj.append(obj_dir[..]);
    syn_bigobj.append("/syn_bigobj.obj");
    assert(write_file(syn_bigobj[..], bigobj_buf[..]));
    assert(clutch_sys::read_obj_sections(syn_bigobj[..], tb, rb, db));
    assert(tb == 18 && rb == 10 && db == 0);
}

fn main() {
    make_dir("build");
    var tmp_dir: u8[>..] = [];
    tmp_dir.append("build/tmp_sys_test");
    clutch_sys::remove_tree(tmp_dir[..]);
    assert(clutch_sys::mkdir_p(tmp_dir[..]));

    var cc: u8[>..] = [];
    assert(find_c_compiler(cc));

    var helper_exe: u8[>..] = [];
    assert(build_test_helper(tmp_dir[..], cc[..], helper_exe));

    test_env_self_path_and_passthrough(tmp_dir[..], helper_exe[..]);
    test_argv_nul_spaces_and_quotes(helper_exe[..]);
    test_parallel_pool_and_rss(tmp_dir[..], helper_exe[..]);
    test_fs_atomic_rename_hardlink_walk(tmp_dir[..]);
    test_obj_section_reader(tmp_dir[..], cc[..]);

    assert(clutch_sys::remove_tree(tmp_dir[..]));
    print("sys_test: ok\n");
}
