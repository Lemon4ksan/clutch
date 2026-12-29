// SPDX-License-Identifier: Apache-2.0
// Copyright (c) 2026 Lemon4ksan

// Integration tests for CLI UX: `clutch build -O0`, `clutch run -- ...`, `clutch init`, and per-subcommand `--help`.
//
// RUN: goose build -o %t.exe %s
// RUN: %t.exe
import std;
import os;
import goose_core from "github.com/Lemon4ksan/goose-core@v0.1.0";
import toml from "github.com/Lemon4ksan/goose-toml@v0.1.0";
import cli from "github.com/Lemon4ksan/goose-cli@v0.1.0";
import clutch_cli from "../..";

fn push_arg(argv: u8[>..]&, s: const u8[:]) {
    argv.append(s);
    argv.push(0);
}

fn clutch_bin_path(out: u8[>..]&) {
    out.clear();
    if clutch_sys::host_os() == 1 {
        let _ = clutch_sys::abs_path("bin/clutch.exe", out);
    } else {
        let _ = clutch_sys::abs_path("bin/clutch", out);
    }
    assert(file_exists(out[..]));
}

fn default_test_cc() -> const u8[:] {
    return "gcc";
}

fn run_ok(argv: const u8[:], out: u8[>..]&) {
    out.clear();
    let rc = clutch_sys::exec_argv_capture(argv, out);
    if rc != 0 {
        write_stdout("command failed:\n");
        write_stdout(out[..]);
        write_stdout("\n");
    }
    assert(rc == 0);
}

fn run_in_dir(dir: const u8[:], bin_p: const u8[:], sub_cmd: const u8[:], out: u8[>..]&) -> i32 {
    out.clear();
    var abs_dir: u8[>..] = [];
    assert(clutch_sys::abs_path(dir, abs_dir));

    var argv:    u8[>..] = [];
    var cmdline: u8[>..] = [];
    if clutch_sys::host_os() == 1 {
        push_arg(argv, "powershell.exe");
        push_arg(argv, "-NoLogo");
        push_arg(argv, "-NoProfile");
        push_arg(argv, "-Command");
        cmdline.append("Set-Location '");
        cmdline.append(abs_dir[..]);
        cmdline.append("'; & '");
        cmdline.append(bin_p);
        cmdline.append("' ");
        cmdline.append(sub_cmd);
        cmdline.append("; exit $LASTEXITCODE");
        push_arg(argv, cmdline[..]);
    } else {
        push_arg(argv, "sh");
        push_arg(argv, "-c");
        cmdline.append("cd \"");
        cmdline.append(abs_dir[..]);
        cmdline.append("\" && \"");
        cmdline.append(bin_p);
        cmdline.append("\" ");
        cmdline.append(sub_cmd);
        push_arg(argv, cmdline[..]);
    }
    return clutch_sys::exec_argv_capture(argv[..], out);
}

fn test_build_explicit_O0(bin_p: const u8[:]) {
    let _ = clutch_sys::mkdir_p("build/it_cli_ux");
    let cache_dir = "build/it_cli_ux/o0_cache";
    if is_dir(cache_dir) {
        let _ = clutch_sys::remove_tree(cache_dir);
    }
    let ext = if clutch_sys::host_os() == 1 { ".exe" } else { "" };

    var out_exe: u8[>..] = [];
    out_exe.append("build/it_cli_ux/o0_app");
    out_exe.append(ext);

    var saved_opt:   u8[>..] = [];
    var saved_cache: u8[>..] = [];
    let had_opt = env("CLUTCH_OPT", saved_opt);
    let had_cache = env("CLUTCH_CACHE_DIR", saved_cache);
    let _ = clutch_sys::setenv("CLUTCH_OPT", "");
    let _ = clutch_sys::setenv("CLUTCH_CACHE_DIR", cache_dir);

    // 1. Cold -O0 build populates cache
    var b1: u8[>..] = [];
    push_arg(b1, bin_p);
    push_arg(b1, "build");
    push_arg(b1, "--cc");
    push_arg(b1, default_test_cc());
    push_arg(b1, "-O0");
    push_arg(b1, "--report");
    push_arg(b1, "build/it_cli_ux/rep_o0_1.json");
    push_arg(b1, "-o");
    push_arg(b1, out_exe[..]);
    push_arg(b1, "tests/integration/fixtures/multi_features.goose");
    var build_out: u8[>..] = [];
    run_ok(b1[..], build_out);
    assert(file_exists(out_exe[..]));

    var r_argv: u8[>..] = [];
    push_arg(r_argv, out_exe[..]);
    var run_out: u8[>..] = [];
    run_ok(r_argv[..], run_out);
    assert(clutch::index_of(run_out[..], "dep_a_ok sum=55 found=21 gi=33 gu=9 g1=15 g2=22 tw=42") >= 0);

    // 2. Warm -O0 build must hit cache (misses == 0, hits > 0)
    var b2: u8[>..] = [];
    push_arg(b2, bin_p);
    push_arg(b2, "build");
    push_arg(b2, "--cc");
    push_arg(b2, default_test_cc());
    push_arg(b2, "-O0");
    push_arg(b2, "--report");
    push_arg(b2, "build/it_cli_ux/rep_o0_2.json");
    push_arg(b2, "-o");
    push_arg(b2, out_exe[..]);
    push_arg(b2, "tests/integration/fixtures/multi_features.goose");
    run_ok(b2[..], build_out);
    var rep_o0_2: u8[>..] = [];
    assert(read_file("build/it_cli_ux/rep_o0_2.json", rep_o0_2));
    assert(clutch::index_of(rep_o0_2[..], "\"hits\": 0") < 0);
    assert(clutch::index_of(rep_o0_2[..], "\"misses\": 0") >= 0);

    // 3. Switching to -O2 must miss cache (proving -O0 and -O2 produce distinct shard cache keys)
    var b3: u8[>..] = [];
    push_arg(b3, bin_p);
    push_arg(b3, "build");
    push_arg(b3, "--cc");
    push_arg(b3, default_test_cc());
    push_arg(b3, "-O2");
    push_arg(b3, "--report");
    push_arg(b3, "build/it_cli_ux/rep_o2.json");
    push_arg(b3, "-o");
    push_arg(b3, out_exe[..]);
    push_arg(b3, "tests/integration/fixtures/multi_features.goose");
    run_ok(b3[..], build_out);
    var rep_o2: u8[>..] = [];
    assert(read_file("build/it_cli_ux/rep_o2.json", rep_o2));
    assert(clutch::index_of(rep_o2[..], "\"misses\": 0") < 0);

    let _ = clutch_sys::setenv("CLUTCH_OPT", if had_opt { saved_opt[..] } else { "" });
    let _ = clutch_sys::setenv("CLUTCH_CACHE_DIR", if had_cache { saved_cache[..] } else { "" });
}

fn test_clutch_run_and_exit_code(bin_p: const u8[:]) {
    let _ = clutch_sys::mkdir_p("build/it_cli_ux");
    let prog_src: const u8[:] = "import std;\nimport os;\n\nfn main() {\n    let a = args();\n    write_stdout(\"argc=\");\n    var buf: u8[>..] = [];\n    var n = a.len;\n    if n == 0 { buf.push('0'); }\n    else {\n        var rev: u8[..32] = [];\n        while n > 0 {\n            rev.push(('0' as i64 + (n % 10)) as u8);\n            n /= 10;\n        }\n        var k = rev.len;\n        while k > 0 {\n            k--;\n            buf.push(rev[k]);\n        }\n    }\n    write_stdout(buf[..]);\n    for i in 1..a.len {\n        write_stdout(\"|\");\n        write_stdout(a[i]);\n    }\n    write_stdout(\"\\n\");\n    if a.len > 1 && a[1] == \"exit42\" {\n        exit(42);\n    }\n}\n";
    let prog_path = "build/it_cli_ux/run_prog.goose";
    assert(write_file(prog_path, prog_src));

    // 1. Normal execution with args after `--`
    var r1: u8[>..] = [];
    push_arg(r1, bin_p);
    push_arg(r1, "run");
    push_arg(r1, "--cc");
    push_arg(r1, default_test_cc());
    push_arg(r1, "--report");
    push_arg(r1, "build/it_cli_ux/run_report.json");
    push_arg(r1, "-O0");
    push_arg(r1, prog_path);
    push_arg(r1, "--");
    push_arg(r1, "arg1");
    push_arg(r1, "arg2");
    var out1: u8[>..] = [];
    run_ok(r1[..], out1);
    assert(clutch::index_of(out1[..], "argc=3|arg1|arg2") >= 0);

    // 2. Exit code propagation
    var r2: u8[>..] = [];
    push_arg(r2, bin_p);
    push_arg(r2, "run");
    push_arg(r2, "--cc");
    push_arg(r2, default_test_cc());
    push_arg(r2, "--report");
    push_arg(r2, "build/it_cli_ux/run_report.json");
    push_arg(r2, "-O0");
    push_arg(r2, prog_path);
    push_arg(r2, "--");
    push_arg(r2, "exit42");
    push_arg(r2, "arg2");
    var out2: u8[>..] = [];
    let rc2 = clutch_sys::exec_argv_capture(r2[..], out2);
    assert(rc2 == 42);
    assert(clutch::index_of(out2[..], "argc=3|exit42|arg2") >= 0);

    // 3. `--help` after `--` goes to the child binary, NOT `clutch run`
    var r3: u8[>..] = [];
    push_arg(r3, bin_p);
    push_arg(r3, "run");
    push_arg(r3, "--cc");
    push_arg(r3, default_test_cc());
    push_arg(r3, "--report");
    push_arg(r3, "build/it_cli_ux/run_report.json");
    push_arg(r3, "-O0");
    push_arg(r3, prog_path);
    push_arg(r3, "--");
    push_arg(r3, "--help");
    var out3: u8[>..] = [];
    run_ok(r3[..], out3);
    assert(clutch::index_of(out3[..], "argc=2|--help") >= 0);
}

fn test_clutch_init(bin_p: const u8[:]) {
    let init_dir = "build/it_cli_ux/init_dir";
    if is_dir(init_dir) {
        let _ = clutch_sys::remove_tree(init_dir);
    }
    assert(clutch_sys::mkdir_p(init_dir));

    let toml_path = "build/it_cli_ux/init_dir/clutch.toml";
    var out: u8[>..] = [];

    // 1. Create starter clutch.toml
    let rc1 = run_in_dir(init_dir, bin_p, "init", out);
    assert(rc1 == 0);
    assert(file_exists(toml_path));

    // 2. Verify clutch::load_config parses the generated starter file cleanly
    var cfg = clutch::ClutchConfig { .. };
    assert(clutch::load_config(init_dir, cfg));
    assert(cfg.max_shard_mb == 4);
    assert(cfg.coalesce_kb == 64);
    assert(cfg.rules.len >= 3);

    // 3. Refuse overwrite without --force (exit 1)
    assert(write_file(toml_path, "# sentinel\n"));
    let rc2 = run_in_dir(init_dir, bin_p, "init", out);
    assert(rc2 == 1);
    var sentinel_txt: u8[>..] = [];
    assert(read_file(toml_path, sentinel_txt));
    assert(sentinel_txt[..] == "# sentinel\n");

    // 4. Overwrite with --force (exit 0) and re-validate with load_config
    let rc3 = run_in_dir(init_dir, bin_p, "init --force", out);
    assert(rc3 == 0);
    var cfg2 = clutch::ClutchConfig { .. };
    assert(clutch::load_config(init_dir, cfg2));
    assert(cfg2.max_shard_mb == 4);
    assert(cfg2.rules.len >= 3);
}

fn assert_subcommand_help(bin_p: const u8[:], sub: const u8[:], flag: const u8[:]) {
    var argv: u8[>..] = [];
    push_arg(argv, bin_p);
    push_arg(argv, sub);
    push_arg(argv, flag);
    var out: u8[>..] = [];
    let rc = clutch_sys::exec_argv_capture(argv[..], out);
    if rc != 0 {
        write_stdout("help failed for ");
        write_stdout(sub);
        write_stdout(":\n");
        write_stdout(out[..]);
        write_stdout("\n");
    }
    assert(rc == 0);
    assert(clutch::index_of(out[..], "Usage:") >= 0);
}

fn test_subcommand_help(bin_p: const u8[:]) {
    // Top-level usage mentions `run`, `init`, and `--version` note
    var top_argv: u8[>..] = [];
    push_arg(top_argv, bin_p);
    push_arg(top_argv, "--help");
    var top_out: u8[>..] = [];
    run_ok(top_argv[..], top_out);
    assert(clutch::index_of(top_out[..], "clutch run ") >= 0);
    assert(clutch::index_of(top_out[..], "clutch init ") >= 0);
    assert(clutch::index_of(top_out[..], "clutch --version") >= 0);

    assert_subcommand_help(bin_p, "build", "--help");
    assert_subcommand_help(bin_p, "build", "-h");
    assert_subcommand_help(bin_p, "run", "--help");
    assert_subcommand_help(bin_p, "run", "-h");
    assert_subcommand_help(bin_p, "export", "--help");
    assert_subcommand_help(bin_p, "dll", "--help");
    assert_subcommand_help(bin_p, "cache", "--help");
    assert_subcommand_help(bin_p, "doctor", "--help");
    assert_subcommand_help(bin_p, "init", "--help");
    assert_subcommand_help(bin_p, "init", "-h");
}

fn test_cross_dir_config_and_dry_run_skips_dll(bin_p: const u8[:]) {
    let sub_dir = "build/it_cli_ux/subproj";
    if is_dir(sub_dir) {
        let _ = clutch_sys::remove_tree(sub_dir);
    }
    assert(clutch_sys::mkdir_p(sub_dir));

    let cache_dir = "build/it_cli_ux/subproj_cache";
    if is_dir(cache_dir) {
        let _ = clutch_sys::remove_tree(cache_dir);
    }
    var abs_cache: u8[>..] = [];
    assert(clutch_sys::abs_path(cache_dir, abs_cache));

    let sub_app = "build/it_cli_ux/subproj/app.goose";
    assert(write_file(sub_app, "import std;\n\nfn main() {\n    print(\"SUBPROJ_OK\\n\");\n}\n"));

    let sub_toml = "build/it_cli_ux/subproj/clutch.toml";
    assert(write_file(
        sub_toml,
        "[build]\ncoalesce_kb = 0\n[toolchain]\ncc_flags = [\"-DCLUTCH_SUB_TOML=1\"]\n\n[[dll]]\nname = \"bad\"\nentry = \"missing_entry_never_built.goose\"\n",
    ));

    var saved_cache: u8[>..] = [];
    let had_cache = env("CLUTCH_CACHE_DIR", saved_cache);
    let _ = clutch_sys::setenv("CLUTCH_CACHE_DIR", abs_cache[..]);

    // 1. `--dry-run` with [[dll]] pointing to a nonexistent entry must succeed (skips DLL build).
    var dry_argv: u8[>..] = [];
    push_arg(dry_argv, bin_p);
    push_arg(dry_argv, "build");
    push_arg(dry_argv, "--dry-run");
    push_arg(dry_argv, "--cc");
    push_arg(dry_argv, default_test_cc());
    push_arg(dry_argv, sub_app);
    var out: u8[>..] = [];
    run_ok(dry_argv[..], out);

    // 2. Replace toml without missing [[dll]] and build from workspace root with `--color never`.
    assert(write_file(
        sub_toml,
        "[build]\ncoalesce_kb = 0\n[toolchain]\ncc_flags = [\"-DCLUTCH_SUB_TOML=1\"]\n",
    ));
    let ext = if clutch_sys::host_os() == 1 { ".exe" } else { "" };
    var out_exe: u8[>..] = [];
    out_exe.append("build/it_cli_ux/subproj/app_out");
    out_exe.append(ext);

    var b_root: u8[>..] = [];
    push_arg(b_root, bin_p);
    push_arg(b_root, "build");
    push_arg(b_root, "--cc");
    push_arg(b_root, default_test_cc());
    push_arg(b_root, "--color");
    push_arg(b_root, "never");
    push_arg(b_root, "--report");
    push_arg(b_root, "build/it_cli_ux/root_report.json");
    push_arg(b_root, "-O0");
    push_arg(b_root, "-o");
    push_arg(b_root, out_exe[..]);
    push_arg(b_root, sub_app);
    run_ok(b_root[..], out);
    assert(file_exists(out_exe[..]));

    // 3. Rebuilding from inside subproj/ must hit every shard populated from workspace root!
    var rep_in: u8[>..] = [];
    assert(clutch_sys::abs_path("build/it_cli_ux/sub_rep_in.json", rep_in));
    var in_cmd: u8[>..] = [];
    in_cmd.append("build --cc ");
    in_cmd.append(default_test_cc());
    in_cmd.append(" -O0 --report ");
    in_cmd.append(rep_in[..]);
    in_cmd.append(" -o sub_app");
    in_cmd.append(ext);
    in_cmd.append(" app.goose");
    let rc_in = run_in_dir(sub_dir, bin_p, in_cmd[..], out);
    assert(rc_in == 0);
    var rep_txt: u8[>..] = [];
    assert(read_file(rep_in[..], rep_txt));
    assert(clutch::index_of(rep_txt[..], "\"misses\": 0") >= 0);
    assert(clutch::index_of(rep_txt[..], "\"hits\": 0") < 0);

    let _ = clutch_sys::setenv("CLUTCH_CACHE_DIR", if had_cache { saved_cache[..] } else { "" });
}

fn main() {
    var bin_p: u8[>..] = [];
    clutch_bin_path(bin_p);
    test_subcommand_help(bin_p[..]);
    test_clutch_init(bin_p[..]);
    test_build_explicit_O0(bin_p[..]);
    test_clutch_run_and_exit_code(bin_p[..]);
    test_cross_dir_config_and_dry_run_skips_dll(bin_p[..]);
    write_stdout("cli_ux_test: all passed\n");
}
