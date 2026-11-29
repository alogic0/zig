//! Run in a fresh managed work directory. Arguments are absolute paths to
//! the installed zig, musl month source, reference clang, and evidence dir.
const std = @import("std");
const Io = std.Io;
const Case = struct {
    io: Io,
    arena: std.mem.Allocator,
    env: *std.process.Environ.Map,
    zig: []const u8,
    evidence: Io.Dir,

    fn run(c: Case, name: []const u8, argv: []const []const u8, success: bool) !std.process.RunResult {
        const res = try std.process.run(c.arena, c.io, .{ .argv = argv, .environ_map = c.env });
        var buf: Io.Writer.Allocating = .init(c.arena);
        try buf.writer.print("argv {f}\n{f}\n", .{ std.json.fmt(argv, .{}), res.term });
        try buf.writer.writeAll(res.stderr);
        try c.evidence.writeFile(c.io, .{ .sub_path = try c.arena.print("{s}.log", .{name}), .data = buf.written() });
        if (res.stdout.len != 0)
            try c.evidence.writeFile(c.io, .{ .sub_path = try c.arena.print("{s}.stdout", .{name}), .data = res.stdout });
        if (res.term.success() != success) {
            std.debug.print("{s}: {f}\n{s}\n", .{ name, res.term, res.stderr });
            return error.UnexpectedExit;
        }
        return res;
    }

    fn cc(c: Case, name: []const u8, flags: []const []const u8, success: bool) !std.process.RunResult {
        return c.tracedCC(name, &.{ "-c", "-g0", "-fno-sanitize=undefined" }, flags, success);
    }

    fn tracedCC(c: Case, name: []const u8, defaults: []const []const u8, flags: []const []const u8, success: bool) !std.process.RunResult {
        const trace = try c.evidence.realPathFileAlloc(c.io, ".", c.arena);
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(c.arena, &.{ "/usr/bin/strace", "-f", "-e", "trace=execve", "-s", "2048", "-o", try c.arena.print("{s}/{s}.execve", .{ trace, name }), c.zig, "cc" });
        try argv.appendSlice(c.arena, defaults);
        try argv.appendSlice(c.arena, flags);
        return c.run(name, argv.items, success);
    }

    fn contains(c: Case, bytes: []const u8, needle: []const u8) !void {
        _ = c;
        if (std.mem.find(u8, bytes, needle) == null) {
            std.debug.print("missing {s} in\n{s}\n", .{ needle, bytes });
            return error.MissingEvidence;
        }
    }

    fn write(c: Case, path: []const u8, data: []const u8) !void {
        try Io.Dir.cwd().writeFile(c.io, .{ .sub_path = path, .data = data });
    }

    fn read(c: Case, path: []const u8) ![]const u8 {
        return Io.Dir.cwd().readFileAlloc(c.io, path, c.arena, .limited(16 * 1024 * 1024));
    }
};

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 5 and args.len != 7) return error.ExpectedDriverSourceClangEvidence;
    var evidence = try Io.Dir.openDirAbsolute(init.io, args[4], .{});
    defer evidence.close(init.io);
    const c: Case = .{ .io = init.io, .arena = a, .env = init.environ_map, .zig = args[1], .evidence = evidence };
    // Only absolute tools remain accessible during the real SDK invocations.
    try c.env.put("PATH", "/no-host-compiler-on-path");
    if (args.len == 7 and std.mem.eql(u8, args[5], "defaults"))
        return checkDefaults(c, args[2], args[3], args[6]);
    if (args.len == 7 and std.mem.eql(u8, args[5], "gnu"))
        return checkGnuLink(c);
    if (args.len == 7 and std.mem.eql(u8, args[5], "sections"))
        return checkSectionOptions(c, args[3]);
    if (args.len == 7 and std.mem.eql(u8, args[5], "optimized"))
        return checkOptimized(c, args[2], args[3]);
    if (args.len == 7 and std.mem.eql(u8, args[5], "abi"))
        return checkSysVAbi(c, args[3], args[6]);
    if (args.len == 7 and std.mem.eql(u8, args[5], "includes"))
        return checkIncludeSearch(c);
    if (args.len == 7) return checkAssembly(c, args[3], args[5], args[6]);
    const month_args = [_][]const u8{ args[2], "-o", "month.o" };
    _ = try c.cc("month", &month_args, true);
    const elf = try c.run("month-elf", &.{ "/usr/bin/readelf", "-hsSW", "month.o" }, true);
    try c.contains(elf.stdout, "REL (Relocatable file)");
    try c.contains(elf.stdout, "Advanced Micro Devices X86-64");
    try c.contains(elf.stdout, " __month_to_secs");
    try c.contains(elf.stdout, ".note.GNU-stack");
    try c.write("caller.c", "int __month_to_secs(int,int);\nint main(void){return __month_to_secs(0,0)!=0 || __month_to_secs(2,1)!=5184000 || __month_to_secs(11,0)!=28857600;}\n");
    _ = try c.run("reference-caller", &.{ args[3], "-c", "caller.c", "-o", "caller.o" }, true);
    _ = try c.run("link-caller", &.{ args[3], "--ld-path=/usr/bin/ld", "-no-pie", "caller.o", "month.o", "-o", "caller" }, true);
    _ = try c.run("run-caller", &.{"./caller"}, true);
    const stack = try c.run("linked-stack", &.{ "/usr/bin/readelf", "-lW", "caller" }, true);
    var headers = std.mem.tokenizeScalar(u8, stack.stdout, '\n');
    while (headers.next()) |line| {
        if (std.mem.find(u8, line, "GNU_STACK") != null) {
            try c.contains(line, " RW ");
            break;
        }
    } else return error.MissingStackHeader;
    _ = try c.cc("month-warm", &month_args, true);
    const warm = try evidence.readFileAlloc(c.io, "month-warm.execve", a, .limited(65536));
    if (std.mem.find(u8, warm, "/aro-llvm\"") != null or std.mem.find(u8, warm, "/z_llvm\"") != null) return error.WarmCacheMiss;
    const cold = try evidence.readFileAlloc(c.io, "month.execve", a, .limited(65536));
    try c.contains(cold, "/aro-llvm\"");
    try c.contains(cold, "/z_llvm\"");
    try c.contains(cold, "--passes=verify");
    const expected = try c.read("month.o");
    const failed = try c.cc("provider-failure", &.{ "--zllvm-object-provider", "/usr/bin/false", args[2], "-o", "month.o" }, false);
    try c.contains(failed.stderr, try c.arena.print("object emitter for '{s}' exited", .{args[2]}));
    if (!std.mem.eql(u8, expected, try c.read("month.o"))) return error.PreexistingObjectChanged;
    try c.write("exports.c", "int spare(int i){return i+3;} __attribute__((visibility(\"hidden\"))) int secret(int x){return x;} extern int ext(int); int calls(int x){return ext(x);}\n");
    _ = try c.cc("exports", &.{ "-target", "x86_64-linux-gnu", "exports.c", "-o", "exports.o" }, true);
    const syms = try c.run("exports-elf", &.{ "/usr/bin/readelf", "-srW", "exports.o" }, true);
    for ([_][]const u8{ " spare", " secret", " calls", " ext", "HIDDEN", "R_X86_64_" }) |s| try c.contains(syms.stdout, s);
    try c.write("values.c", "int retained_data = 42;\n");
    _ = try c.cc("data", &.{ "values.c", "-o", "values.o" }, true);
    const data = try c.run("data-elf", &.{ "/usr/bin/readelf", "-sW", "values.o" }, true);
    try c.contains(data.stdout, " retained_data");
    try c.write("mixed.c", "int good(int x){return x+1;}\nint bad(void){__asm__ volatile (\"nop\");return 4;}\n");
    const bad = try c.cc("mixed", &.{ "mixed.c", "-o", "mixed.o" }, false);
    try c.contains(bad.stderr, "mixed.c:2:");
    if (Io.Dir.cwd().access(c.io, "mixed.o", .{})) |_| return error.PartialObjectPublished else |e| if (e != error.FileNotFound) return e;
    try c.write("mixed.c", "int good(int x){return x+1;}\nint fixed(int x){return x-2;}\n");
    _ = try c.cc("mixed-retry", &.{ "mixed.c", "-o", "mixed.o" }, true);
    try c.write("labels.c", "int name(void) __asm__(\"label\"); int name(void){return 0;}\n");
    const label = try c.cc("asm-label", &.{ "-w", "labels.c", "-o", "labels.o" }, false);
    try c.contains(label.stderr, "asm label");
    try c.write("unused-label.c", "extern int other(void) __asm__(\"renamed\"); int local(void){return 3;}\n");
    _ = try c.cc("unused-asm-label", &.{ "unused-label.c", "-o", "label.o" }, true);
    try c.write("unused-label.c", "extern int other(void) __asm__(\"renamed\"); int local(void){return other();}\n");
    const called = try c.cc("used-asm-label", &.{ "-w", "unused-label.c", "-o", "label.o" }, false);
    try c.contains(called.stderr, "asm label");
    try c.write("guard.c", "extern void escape(char *); void guard(void){char local[24]; escape(local);}\n");
    _ = try c.cc("guard-opt-out", &.{ "-fno-stack-protector", "guard.c", "-o", "guard.o" }, true);
    const without = try c.run("guard-opt-out-relocations", &.{ "/usr/bin/readelf", "-rW", "guard.o" }, true);
    if (std.mem.find(u8, without.stdout, "__stack_chk_fail") != null) return error.UnwantedStackGuard;
    _ = try c.tracedCC("guard-default", &.{"-c"}, &.{ "guard.c", "-o", "guard.o" }, true);
    const protected = try c.run("guard-default-relocations", &.{ "/usr/bin/readelf", "-rW", "guard.o" }, true);
    try c.contains(protected.stdout, "__stack_chk_fail");
    try c.write("guard.c", "extern void escape(int *); void guard(int i){escape(&i);}\n");
    _ = try c.cc("guard-address", &.{ "guard.c", "-o", "guard.o" }, true);
    const address = try c.run("guard-address-relocations", &.{ "/usr/bin/readelf", "-rW", "guard.o" }, true);
    try c.contains(address.stdout, "__stack_chk_fail");
    try c.write("guard.c", "extern int global; int *g(void){return &global;} int *sub(int *p,int i){ return &p[i]; }\n");
    _ = try c.cc("guard-pointer-value", &.{ "guard.c", "-o", "guard.o" }, true);
    _ = try c.cc("guard-every-definition", &.{ "-fno-stack-protector", "-fstack-protector-all", "guard.c", "-o", "all.o" }, true);
    const all = try c.run("guard-all-relocations", &.{ "/usr/bin/readelf", "-rW", "all.o" }, true);
    if (std.mem.count(u8, all.stdout, "__stack_chk_fail") != 2) return error.ExpectedTwoGuardedFunctions;
    _ = try c.cc("guard-last-opt-out", &.{ "-fstack-protector-all", "-fno-stack-protector", "guard.c", "-o", "none.o" }, true);
    const none = try c.run("guard-none-relocations", &.{ "/usr/bin/readelf", "-rW", "none.o" }, true);
    if (std.mem.find(u8, none.stdout, "__stack_chk_fail") != null) return error.UnwantedStackGuard;
    try checkCache(c, args[3]);
    std.debug.print("Installed stripped C object route passed\n", .{});
}

fn checkCache(c: Case, clang: []const u8) !void {
    try c.write("inc2.h", "#define OFFSET 4\n");
    try c.write("inc1.h", "#include \"inc2.h\"\n");
    try c.write("uses.c", "#include \"inc1.h\"\nint answer(void){return OFFSET + EXTRA;}\n");
    const uses = [_][]const u8{ "-DEXTRA=1", "uses.c", "-o", "uses.o" };
    _ = try c.cc("header-first", &uses, true);
    try c.write("inc2.h", "#define OFFSET 8\n");
    _ = try c.cc("header-edit", &uses, true);
    try checkAnswer(c, clang, "header", 9);
    _ = try c.cc("macro-edit", &.{ "-DEXTRA=6", "uses.c", "-o", "uses.o" }, true);
    try checkAnswer(c, clang, "macro", 14);

    const cwd = Io.Dir.cwd();
    const emitter = try std.fs.path.join(c.arena, &.{ std.fs.path.dirname(c.zig).?, "z_llvm" });
    try cwd.copyFile(emitter, cwd, "override", c.io, .{});
    const with_override = [_][]const u8{ "--zllvm-object-provider", "./override", "-DEXTRA=2", "uses.c", "-o", "uses.o" };
    _ = try c.cc("override-original", &with_override, true);
    const good = try c.read("uses.o");
    try cwd.copyFile("/usr/bin/false", cwd, "override", c.io, .{});
    _ = try c.cc("override-changed", &with_override, false);
    if (!std.mem.eql(u8, good, try c.read("uses.o"))) return error.FailedRebuildChangedOutput;
    try cwd.copyFile(emitter, cwd, "override", c.io, .{});
    _ = try c.cc("override-restored", &with_override, true);
    try checkAnswer(c, clang, "override", 10);

    const race = [_][]const u8{ c.zig, "cc", "-c", "-g0", "-fno-sanitize=undefined", "-DEXTRA=13", "uses.c", "-o", "uses.o" };
    var one = try std.process.spawn(c.io, .{ .argv = &race, .environ_map = c.env });
    defer one.kill(c.io);
    var two = try std.process.spawn(c.io, .{ .argv = &race, .environ_map = c.env });
    defer two.kill(c.io);
    if (!(try one.wait(c.io)).success() or !(try two.wait(c.io)).success()) return error.ConcurrentBuildFailed;
    try checkAnswer(c, clang, "concurrent", 21);
}

fn checkAnswer(c: Case, clang: []const u8, prefix: []const u8, expected: u32) !void {
    try c.write("answer.c", try c.arena.print("int answer(void); int main(void){{return answer()!={d};}}\n", .{expected}));
    _ = try c.run(try c.arena.print("{s}-link", .{prefix}), &.{ clang, "--ld-path=/usr/bin/ld", "-no-pie", "answer.c", "uses.o", "-o", "answer" }, true);
    _ = try c.run(try c.arena.print("{s}-exec", .{prefix}), &.{"./answer"}, true);
}

fn checkDefaults(c: Case, month: []const u8, clang: []const u8, reference: []const u8) !void {
    try c.write("month-caller.c", "int __month_to_secs(int,int);\nint main(int n,char **args){ (void)args; if(n>1) return __month_to_secs(12,0); return __month_to_secs(0,0)!=0 || __month_to_secs(2,1)!=5184000 || __month_to_secs(11,0)!=28857600; }\n");
    try c.env.put("UBSAN_OPTIONS", "halt_on_error=1");
    const ref_root = std.fs.path.dirname(std.fs.path.dirname(std.fs.path.dirname(reference).?).?).?;
    try c.env.put("ZIG_LIB_DIR", try std.fs.path.join(c.arena, &.{ ref_root, "source", "lib" }));
    _ = try c.run("default-reference", &.{ reference, "cc", "-c", month, "-o", "reference.o" }, true);
    _ = c.env.swapRemove("ZIG_LIB_DIR");
    _ = try c.tracedCC("default-candidate", &.{"-c"}, &.{month}, true);
    _ = try c.tracedCC("explicit-O0", &.{ "-c", "-O0", "-g" }, &.{ month, "-o", "explicit.o" }, true);
    for ([_][]const u8{ "reference.o", "__month_to_secs.o", "explicit.o" }) |obj| {
        const reloc = try c.run(try c.arena.print("{s}-relocs", .{obj}), &.{ "/usr/bin/readelf", "-rW", obj }, true);
        for ([_][]const u8{ "out_of_bounds", "pointer_overflow", "type_mismatch_v1", "add_overflow" }) |handler|
            try c.contains(reloc.stdout, try c.arena.print("__ubsan_handle_{s}", .{handler}));
        const info = try c.run(try c.arena.print("{s}-debug", .{obj}), &.{ "/usr/bin/readelf", "--debug-dump=info", obj }, true);
        try c.contains(info.stdout, "DW_TAG_subprogram");
        try c.contains(info.stdout, "__month_to_secs");
        const lines = try c.run(try c.arena.print("{s}-lines", .{obj}), &.{ "/usr/bin/readelf", "--wide", "--debug-dump=decodedline", obj }, true);
        var covered: [3]bool = @splat(false);
        var rows = std.mem.tokenizeScalar(u8, lines.stdout, '\n');
        while (rows.next()) |row| {
            const name = "__month_to_secs.c";
            const pos = std.mem.find(u8, row, name) orelse continue;
            var cols = std.mem.tokenizeAny(u8, row[pos + name.len ..], " \t");
            const line = std.fmt.parseInt(usize, cols.next() orelse continue, 10) catch continue;
            if (line >= 7 and line <= 9) covered[line - 7] = true;
        }
        if (!std.mem.allEqual(bool, &covered, true)) return error.MissingExecutableSourceLine;
        _ = try c.run(try c.arena.print("{s}-verify", .{obj}), &.{ "/usr/bin/llvm-dwarfdump-22", "--verify", obj }, true);
        _ = try c.run(try c.arena.print("{s}-link", .{obj}), &.{ clang, "--ld-path=/usr/bin/ld", "-no-pie", "-fsanitize=undefined", "month-caller.c", obj, "-o", "month-caller" }, true);
        _ = try c.run(try c.arena.print("{s}-valid", .{obj}), &.{"./month-caller"}, true);
        const invalid = try c.run(try c.arena.print("{s}-invalid", .{obj}), &.{ "./month-caller", "out-of-bounds" }, false);
        try c.contains(invalid.stderr, "__month_to_secs.c:7:");
        try c.contains(invalid.stderr, "runtime error: index 12 out of bounds");
    }
}

fn checkOptimized(c: Case, month: []const u8, clang: []const u8) !void {
    try c.write("policy.c",
        \\#ifndef __OPTIMIZE__
        \\#error optimization must be visible to the C source
        \\#endif
        \\#if __STDC_HOSTED__
        \\#error freestanding mode lost
        \\#endif
        \\#ifdef __OPTIMIZE_SIZE__
        \\int answer(void){return 2;}
        \\#else
        \\int answer(void){return 3;}
        \\#endif
    );
    try c.write("month-caller.c", "int __month_to_secs(int,int); int main(void){return __month_to_secs(0,0)!=0 || __month_to_secs(2,1)!=5184000 || __month_to_secs(11,0)!=28857600;}\n");
    for ([_][]const u8{ "-O3", "-Os" }, [_][]const u8{ "release-o3", "release-oz" }, 0..) |opt, passes, index| {
        const actual = [_][]const u8{ "-std=c99", "-ffreestanding", "-fexcess-precision=standard", "-frounding-math", "-ffp-contract=off", "-fno-strict-aliasing", "-Wa,--noexecstack", "-D_XOPEN_SOURCE=700", "-Qunused-arguments", "-w", opt };
        _ = try c.cc(passes, &(actual ++ .{ month, "-o", "month.o" }), true);
        const trace = try c.evidence.readFileAlloc(c.io, try c.arena.print("{s}.execve", .{passes}), c.arena, .limited(128 * 1024));
        try c.contains(trace, try c.arena.print("--passes=verify,{s},verify", .{passes}));
        _ = try c.run(try c.arena.print("{s}-link", .{passes}), &.{ clang, "--ld-path=/usr/bin/ld", "-no-pie", "month-caller.c", "month.o", "-o", "month" }, true);
        _ = try c.run(try c.arena.print("{s}-exec", .{passes}), &.{"./month"}, true);
        _ = try c.cc(try c.arena.print("{s}-policy", .{passes}), &(actual ++ .{ "policy.c", "-o", "uses.o" }), true);
        try checkAnswer(c, clang, try c.arena.print("{s}-policy", .{passes}), if (index == 0) 3 else 2);
    }
    try c.write("round.c", "double f(double a,double b){return a+b;}\n");
    _ = try c.cc("strict-rounding", &.{ "-O3", "-frounding-math", "round.c", "-o", "round.o" }, true);
    try c.write("round-caller.c",
        \\#include <fenv.h>
        \\double f(double, double);
        \\int main(void) {
        \\    if (fesetround(FE_UPWARD) || f(1., 0x1p-53) != 0x1.0000000000001p0) return 1;
        \\    if (fesetround(FE_DOWNWARD) || f(1., 0x1p-53) != 1.) return 2;
        \\    return 0;
        \\}
    );
    _ = try c.run("strict-rounding-link", &.{ clang, "--ld-path=/usr/bin/ld", "-no-pie", "round-caller.c", "round.o", "-lm", "-o", "round" }, true);
    _ = try c.run("strict-rounding-exec", &.{"./round"}, true);
    _ = try c.cc("unsupported-level", &.{ "-O4", "policy.c", "-o", "unsupported.o" }, false);
}

fn checkIncludeSearch(c: Case) !void {
    const cwd = Io.Dir.cwd();
    try cwd.createDir(c.io, "first", .default_dir);
    try cwd.createDir(c.io, "second", .default_dir);
    try c.write("first/stdio.h", "#define CHOSEN 1\n");
    try c.write("second/stdio.h", "#define CHOSEN 2\n");
    try c.write("uses.c", "#include <stdio.h>\n#if CHOSEN != EXPECTED\n#error wrong header\n#endif\nint check(void){return CHOSEN;}\n");
    _ = try c.cc("user-system-first", &.{ "-isystem", "first", "-isystem", "second", "-DEXPECTED=1", "uses.c", "-o", "one.o" }, true);
    _ = try c.cc("user-system-reversed", &.{ "-isystem", "second", "-isystem", "first", "-nostdinc", "-DEXPECTED=2", "uses.c", "-o", "two.o" }, true);
    try c.write("uses.c", "#include <stdio.h>\nint check(void){return 0;}\n");
    const absent = try c.cc("no-standard-headers", &.{ "-nostdinc", "uses.c", "-o", "missing.o" }, false);
    try c.contains(absent.stderr, "stdio.h");
    const no_libc = try c.cc("no-libc-headers", &.{ "-nostdlibinc", "uses.c", "-o", "missing.o" }, false);
    try c.contains(no_libc.stderr, "stdio.h");
    try c.write("uses.c", "#include <stddef.h>\nsize_t width(void){return sizeof(long);}\n");
    _ = try c.cc("builtin-only", &.{ "-nostdlibinc", "uses.c", "-o", "builtin.o" }, true);
    const no_builtin = try c.cc("no-builtin-or-libc", &.{ "-nostdlibinc", "-nobuiltininc", "uses.c", "-o", "missing.o" }, false);
    try c.contains(no_builtin.stderr, "stddef.h");
    if (cwd.access(c.io, "missing.o", .{})) |_| return error.PartialObjectPublished else |err| if (err != error.FileNotFound) return err;
}

fn checkSysVAbi(c: Case, clang: []const u8, mode: []const u8) !void {
    inline for (.{ "abi-main.c", "abi-callers.c", "abi-callees.c", "abi-sysv.h" }) |name|
        try c.write(name, @embedFile("abi/" ++ name));
    const register_pair_only = std.mem.eql(u8, mode, "default-registers");
    const original_default = std.mem.eql(u8, mode, "default-original");
    const plain = original_default or register_pair_only or std.mem.eql(u8, mode, "default");
    var flags: std.ArrayList([]const u8) = .empty;
    try flags.append(c.arena, "-c");
    if (plain) {
        if (!original_default) try flags.append(c.arena, "-DSDK_C_DEFAULT_ABI");
        if (register_pair_only) try flags.append(c.arena, "-DSDK_C_REGISTER_PAIR_ONLY");
    } else {
        if (!std.mem.eql(u8, mode, "-O0") and !std.mem.eql(u8, mode, "-O3") and !std.mem.eql(u8, mode, "-Os"))
            return error.UnrecognizedAbiMode;
        try flags.appendSlice(c.arena, &.{ mode, "-g0", "-fno-sanitize=undefined", "-fno-stack-protector" });
    }
    _ = try c.run("ref-main", &.{ clang, "-c", "abi-main.c", "-o", "main.o" }, true);
    for ([_][]const u8{ "callers", "callees" }) |role| {
        const source = try c.arena.print("abi-{s}.c", .{role});
        const object = try c.arena.print("{s}.o", .{role});
        const peer = try c.arena.print("ref-{s}.o", .{role});
        var ref: std.ArrayList([]const u8) = .empty;
        try ref.append(c.arena, clang);
        if (original_default) try ref.append(c.arena, "-fsanitize=undefined");
        try ref.appendSlice(c.arena, flags.items);
        try ref.appendSlice(c.arena, &.{ source, "-o", peer });
        _ = try c.run(peer, ref.items, true);
        _ = try c.tracedCC(role, flags.items, &.{ source, "-o", object }, true);
    }
    for ([_][]const u8{ "callers", "callees" }, [_][]const u8{ "ref-callees.o", "ref-callers.o" }) |role, peer| {
        const object = try c.arena.print("{s}.o", .{role});
        const out = try c.arena.print("check-{s}", .{role});
        _ = try c.run(out, &.{ clang, "--ld-path=/usr/bin/ld", "-no-pie", "-fsanitize=undefined", "main.o", object, peer, "-o", out }, true);
        const native = try c.run(try c.arena.print("{s}-run", .{role}), &.{try c.arena.print("./{s}", .{out})}, true);
        if (native.stderr.len != 0 or native.stdout.len != 0) return error.UnexpectedProgramOutput;
    }
    if (original_default) try checkRecoverableFloatCast(c, clang);
}

fn checkRecoverableFloatCast(c: Case, clang: []const u8) !void {
    const elf = try c.run("default-callee-relocations", &.{ "/usr/bin/readelf", "-Wr", "callees.o" }, true);
    try c.contains(elf.stdout, "__ubsan_handle_float_cast_overflow ");
    try c.contains(elf.stdout, "__stack_chk_fail");
    try c.write("range.c",
        \\#include "abi-sysv.h"
        \\int main(void) {
        \\    (void)exhausted(0, 0, 0, 0, 0, 0, (struct mixed){0, 1e300});
        \\    return 0;
        \\}
    );
    try c.env.put("UBSAN_OPTIONS", "halt_on_error=0:print_stacktrace=0");
    var reference: ?[]const u8 = null;
    for ([_][]const u8{ "ref-callees.o", "callees.o" }) |object| {
        _ = try c.run(try c.arena.print("range-link-{s}", .{object}), &.{ clang, "--ld-path=/usr/bin/ld", "-no-pie", "-fsanitize=undefined", "range.c", object, "-o", "range" }, true);
        const run = try c.run(try c.arena.print("range-run-{s}", .{object}), &.{"./range"}, true);
        if (run.stdout.len != 0 or std.mem.count(u8, run.stderr, "runtime error: ") != 1) return error.UnexpectedRangeDiagnostic;
        try c.contains(run.stderr, "abi-callees.c:");
        const start = std.mem.find(u8, run.stderr, "runtime error: ").?;
        const message = std.mem.sliceTo(run.stderr[start..], '\n');
        try c.contains(message, "outside the range");
        if (reference) |expected| {
            if (!std.mem.eql(u8, message, expected)) return error.RangeDiagnosticsDiffer;
        } else reference = message;
    }
}

fn checkGnuLink(c: Case) !void {
    try c.write("hello.c", "#include <stdio.h>\nint main(void){return puts(\"hello\") < 0;}\n");
    _ = try c.tracedCC("gnu-hello", &.{}, &.{ "hello.c", "-o", "hello" }, true);
    const hello = try c.run("gnu-hello-exec", &.{"./hello"}, true);
    if (!std.mem.eql(u8, hello.stdout, "hello\n") or hello.stderr.len != 0) return error.WrongProgramOutput;
    try c.write("message.c", "const char *message(void){return \"from another C unit\";}\n");
    try c.write("two.c", "#include <stdio.h>\nextern const char *message(void); int main(void){return puts(message()) < 0;}\n");
    _ = try c.tracedCC("gnu-two", &.{}, &.{ "two.c", "message.c", "-o", "two" }, true);
    const two = try c.run("gnu-two-exec", &.{"./two"}, true);
    if (!std.mem.eql(u8, two.stdout, "from another C unit\n") or two.stderr.len != 0) return error.WrongProgramOutput;
    const info = try c.run("gnu-elf", &.{ "/usr/bin/readelf", "-lWd", "hello" }, true);
    for ([_][]const u8{ "Requesting program interpreter:", "libc.so.6", "GNU_STACK" }) |s| try c.contains(info.stdout, s);
    for ([_][]const u8{ "gnu-hello.execve", "gnu-two.execve" }) |name| {
        const trace = try c.evidence.readFileAlloc(c.io, name, c.arena, .limited(256 * 1024));
        try c.contains(trace, "/aro-llvm\"");
        try c.contains(trace, "/z_llvm\"");
        for ([_][]const u8{ "/cc\"", "/clang\"", "/clang-22\"", "/gcc\"", "/ld\"", "/ld.lld\"" }) |tool|
            if (std.mem.find(u8, trace, tool) != null) return error.UnexpectedHostToolOnSDKRoute;
    }
    try Io.Dir.cwd().createDir(c.io, "empty-sysroot", .default_dir);
    const failed = try c.tracedCC("gnu-missing-libc", &.{}, &.{ "--sysroot=empty-sysroot", "hello.c", "-o", "missing" }, false);
    try c.contains(failed.stderr, "libc");
    if (Io.Dir.cwd().access(c.io, "missing", .{})) |_| return error.OutputFromMissingSysroot else |e| if (e != error.FileNotFound) return e;
}

fn checkSectionOptions(c: Case, clang: []const u8) !void {
    try c.write("units.c",
        \\extern int missing;
        \\int live_data = 40, spare_data = 7;
        \\int answer(void) { return live_data + 2; }
        \\int spare(void) { return spare_data + missing; }
    );
    try c.write("main.c", "int answer(void); int main(void) {return answer() != 42;}\n");
    for ([_]bool{ false, true, false, true }, [_]bool{ false, false, true, true }) |functions, data| {
        const name = try c.arena.print("sections-{d}-{d}", .{ @intFromBool(functions), @intFromBool(data) });
        const flags = [_][]const u8{ if (functions) "-ffunction-sections" else "-fno-function-sections", if (data) "-fdata-sections" else "-fno-data-sections", "units.c", "-o", "unit.o" };
        _ = try c.cc(name, &flags, true);
        const elf = try c.run(try c.arena.print("{s}-elf", .{name}), &.{ "/usr/bin/readelf", "-SW", "unit.o" }, true);
        for ([_][]const u8{ ".text.answer ", ".text.spare " }) |section|
            if ((std.mem.find(u8, elf.stdout, section) != null) != functions) return error.WrongFunctionSections;
        for ([_][]const u8{ ".data.live_data ", ".data.spare_data " }) |section|
            if ((std.mem.find(u8, elf.stdout, section) != null) != data) return error.WrongDataSections;
    }
    _ = try c.run("gc-link", &.{ clang, "--ld-path=/usr/bin/ld", "-Wl,--gc-sections", "-no-pie", "main.c", "unit.o", "-o", "program" }, true);
    _ = try c.run("gc-run", &.{"./program"}, true);
    const symbols = try c.run("gc-symbols", &.{ "/usr/bin/nm", "-g", "program" }, true);
    try c.contains(symbols.stdout, " answer\n");
    try c.contains(symbols.stdout, " live_data\n");
    for ([_][]const u8{ " spare\n", " spare_data\n", " missing\n" }) |unused|
        if (std.mem.find(u8, symbols.stdout, unused) != null) return error.UnusedDefinitionSurvivedGc;
    _ = try c.cc("sections-debug", &.{ "-g", "-ffunction-sections", "-fdata-sections", "units.c", "-o", "debug.o" }, true);
    _ = try c.run("sections-dwarf-verify", &.{ "/usr/bin/llvm-dwarfdump-22", "--verify", "debug.o" }, true);
    _ = try c.run("compress-dwarf", &.{ "/usr/bin/objcopy", "--compress-debug-sections=zlib", "debug.o", "compressed.o" }, true);
    const compressed = try c.run("compressed-sections", &.{ "/usr/bin/readelf", "-SW", "compressed.o" }, true);
    var sections = std.mem.tokenizeScalar(u8, compressed.stdout, '\n');
    while (sections.next()) |section| {
        if (std.mem.find(u8, section, ".debug_info ") != null) {
            try c.contains(section, " C ");
            break;
        }
    } else return error.MissingDebugInfo;
    _ = try c.run("partial-link", &.{ c.zig, "build-obj", "-target", "x86_64-linux-gnu", "-fno-lld", "compressed.o", "-femit-bin=partial.o" }, true);
    _ = try c.run("partial-link-dwarf", &.{ "/usr/bin/llvm-dwarfdump-22", "--verify", "partial.o" }, true);
    _ = try c.run("debug-gc-link", &.{ clang, "--ld-path=/usr/bin/ld", "-Wl,--gc-sections", "-no-pie", "main.c", "partial.o", "-o", "debug-program" }, true);
    _ = try c.run("debug-gc-run", &.{"./debug-program"}, true);
    const debug_symbols = try c.run("debug-symbols", &.{ "/usr/bin/nm", "--format=posix", "debug-program" }, true);
    var lines = std.mem.tokenizeScalar(u8, debug_symbols.stdout, '\n');
    while (lines.next()) |entry| {
        var cols = std.mem.tokenizeScalar(u8, entry, ' ');
        if (!std.mem.eql(u8, cols.next() orelse continue, "answer")) continue;
        _ = cols.next() orelse return error.MissingSymbolType;
        const addr = cols.next() orelse return error.MissingFunctionAddress;
        const source = try c.run("debug-source", &.{ "/usr/bin/addr2line", "-e", "debug-program", addr }, true);
        try c.contains(source.stdout, "units.c:3");
        return;
    }
    return error.MissingFunctionAddress;
}

fn checkAssembly(c: Case, clang: []const u8, libc: []const u8, list_path: []const u8) !void {
    var lines = std.mem.tokenizeAny(u8, try c.read(list_path), "\r\n");
    var n: usize = 0;
    while (lines.next()) |unit| : (n += 1) {
        const src = try std.fs.path.join(c.arena, &.{ libc, unit });
        const name = try c.arena.print("as-{d}", .{n});
        _ = try c.cc(name, &.{ "-target", "x86_64-linux-musl", src, "-o", "unit.o" }, true);
        _ = try c.run(try c.arena.print("{s}-reference", .{name}), &.{ "/usr/bin/as", "--64", "--noexecstack", "-o", "ref.o", src }, true);
        if (!std.mem.eql(u8, try c.read("unit.o"), try c.read("ref.o"))) return error.AssemblyMismatch;
        const trace = try c.evidence.readFileAlloc(c.io, try c.arena.print("{s}.execve", .{name}), c.arena, .limited(65536));
        try c.contains(trace, "/bin/as\"");
        if (std.mem.find(u8, trace, "/usr/bin/as\"") != null) return error.HostAssemblerOnSDKRoute;
    }
    if (n != 23) return error.MuslAssemblyPopulationChanged;
    try c.write("stack.s", ".text\n.globl marker\nmarker: ret\n.section .note.GNU-stack,\"x\",@progbits\n");
    _ = try c.cc("stack-source", &.{ "stack.s", "-o", "stack.o" }, true);
    _ = try c.run("stack-source-reference", &.{ "/usr/bin/as", "--64", "-o", "ref.o", "stack.s" }, true);
    if (!std.mem.eql(u8, try c.read("ref.o"), try c.read("stack.o"))) return error.AssemblyStackMismatch;
    _ = try c.cc("stack-override", &.{ "-Wa,--noexecstack", "stack.s", "-o", "stack.o" }, true);
    _ = try c.run("stack-override-reference", &.{ "/usr/bin/as", "--64", "--noexecstack", "-o", "ref.o", "stack.s" }, true);
    if (!std.mem.eql(u8, try c.read("ref.o"), try c.read("stack.o"))) return error.AssemblyStackMismatch;
    try c.write("amount.h", "#define BASE 7\n");
    try c.write("extra.inc", ".set extra, 3\n");
    try c.write("fixture.S", "#include \"amount.h\"\n#ifndef __ASSEMBLER__\n#error expected assembler preprocessor\n#endif\n.include \"extra.inc\"\n.text\n.globl answer\n.type answer,@function\nanswer:\nmov $(extra + BASE), %eax\nret\n");
    const pp_args = [_][]const u8{ "-target", "x86_64-linux-musl", "fixture.S", "-o", "uses.o" };
    _ = try c.cc("assembler-with-cpp", &pp_args, true);
    try checkAnswer(c, clang, "asm-cpp", 10);
    try c.write("extra.inc", ".set extra, 19\n");
    _ = try c.cc("gas-include-edited", &pp_args, true);
    try checkAnswer(c, clang, "asm-inc", 26);
    try c.write("amount.h", "#define BASE 12\n");
    _ = try c.cc("asm-header-edited", &pp_args, true);
    try checkAnswer(c, clang, "asm-header", 31);
    std.debug.print("23 pinned musl assembly objects and CPP/GAS dependency rebuilds passed\n", .{});
}
