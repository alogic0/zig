//! Object generation for a finalized Zig LLVM Builder, without a libLLVM module.
const std = @import("std");
const Compilation = @import("Compilation.zig");
const link = @import("link.zig");
const Io = std.Io;
const Provider = @This();

path: []const u8,
sha256: [32]u8,

const optimize_args = [_][]const u8{"--passes=zig-release-fast-accepted"};
const emit_args = [_][]const u8{
    "--emit=obj",                    "--generic-cfg-selector",            "--codegen-reachable",
    "--report-all-codegen-failures", "--target=x86_64-unknown-linux-gnu",
};

/// The installed C frontend is a distinct compiler input. An override changes
/// only the emitter; Aro always comes from the same SDK as its driver.
pub const CTools = struct {
    frontend: Provider,
    emitter: Provider,
    assembler: ?Provider = null,

    pub fn addToCacheHash(tools: CTools, hash: *std.Build.Cache.HashHelper) void {
        hash.addBytes("aro-llvm-c-object-v1");
        inline for (.{ tools.frontend, tools.emitter }) |tool| {
            hash.addBytes(tool.path);
            hash.addBytes(&tool.sha256);
        }
        if (tools.assembler) |as| {
            hash.addBytes(as.path);
            hash.addBytes(&as.sha256);
        }
        hash.addListOfBytes(&c_emit_args);
        inline for (std.enums.values(COptimization)) |mode| hash.addBytes(mode.passFlag());
        hash.addBytes("--dwarf-lines");
        hash.addBytes("--gnu-assembly");
        hash.addBytes("--stack-guards");
        hash.addBytes("--function-sections");
        hash.addBytes("--data-sections");
    }
};

pub fn init(arena: std.mem.Allocator, io: Io, path: []const u8) !Provider {
    const resolved = try Io.Dir.cwd().realPathFileAlloc(io, path, arena);
    const file = try Io.Dir.openFileAbsolute(io, resolved, .{});
    defer file.close(io);
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var reader = file.reader(io, &.{});
    var buffer: [32768]u8 = undefined;
    while (true) {
        const n = try reader.interface.readSliceShort(&buffer);
        hash.update(buffer[0..n]);
        if (n < buffer.len) break;
    }
    return .{ .path = resolved, .sha256 = hash.finalResult() };
}

pub fn addToCacheHash(provider: Provider, hash: *std.Build.Cache.HashHelper) void {
    hash.addBytes("zig-finalized-builder-zllvm-object");
    hash.addBytes(provider.path);
    hash.addBytes(&provider.sha256);
    hash.addListOfBytes(&optimize_args);
    hash.addListOfBytes(&emit_args);
}

pub fn emit(
    provider: Provider,
    comp: *Compilation,
    builder: *std.zig.llvm.Builder,
    object_path: []const u8,
    verbose_ir: ?[]const u8,
    emit_ir: ?[]const u8,
) link.Error!void {
    const io = comp.io;
    const cwd: Io.Dir = .cwd();
    const diags = &comp.link_diags;
    var arena_state = std.heap.ArenaAllocator.init(comp.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var nonce: u64 = undefined;
    io.random(@ptrCast(&nonce));
    const raw_path = try std.fmt.allocPrint(arena, "{s}.{s}.builder.ll", .{ object_path, std.fmt.hex(nonce) });
    const opt_path = try std.fmt.allocPrint(arena, "{s}.{s}.optimized.ll", .{ object_path, std.fmt.hex(nonce) });
    const raw = cwd.createFile(io, raw_path, .{ .exclusive = true }) catch |err|
        return diags.fail("unable to create Builder IR '{s}': {t}", .{ raw_path, err });
    defer cwd.deleteFile(io, raw_path) catch {};
    {
        defer raw.close(io);
        var buffer: [16384]u8 = undefined;
        builder.printToFile(io, raw, &buffer) catch |err|
            return diags.fail("unable to serialize finalized Builder for '{s}': {t}", .{ comp.root_name, err });
    }
    if (verbose_ir) |path| {
        if (std.mem.eql(u8, path, "-")) {
            var buffer: [16384]u8 = undefined;
            builder.printToFile(io, .stderr(), &buffer) catch |err|
                return diags.fail("unable to print finalized Builder: {t}", .{err});
        } else cwd.copyFile(raw_path, cwd, path, io, .{}) catch |err|
            return diags.fail("unable to write finalized Builder to '{s}': {t}", .{ path, err });
    }

    const optimized = cwd.createFile(io, opt_path, .{ .exclusive = true }) catch |err|
        return diags.fail("unable to create optimized IR '{s}': {t}", .{ opt_path, err });
    defer cwd.deleteFile(io, opt_path) catch {};
    {
        defer optimized.close(io);
        try run(provider, comp, arena, "optimizer", comp.root_name, &optimize_args, raw_path, optimized);
    }
    if (emit_ir) |path| {
        cwd.copyFile(opt_path, cwd, path, io, .{}) catch |err|
            return diags.fail("unable to emit optimized IR '{s}': {t}", .{ path, err });
    }

    try provider.emitRaw(comp, arena, comp.root_name, &emit_args, opt_path, object_path);
}

const c_emit_args = emit_args[0 .. emit_args.len - 1].* ++ [_][]const u8{"--noexecstack"};

pub const COptimization = enum {
    none,
    speed,
    size,

    pub fn fromFlag(flag: []const u8) ?COptimization {
        inline for (std.enums.values(COptimization)) |mode| {
            if (std.mem.eql(u8, flag, mode.ccFlag())) return mode;
        }
        return null;
    }

    pub fn ccFlag(mode: COptimization) []const u8 {
        return switch (mode) {
            .none => "-O0",
            .speed => "-O3",
            .size => "-Os",
        };
    }

    fn passFlag(mode: COptimization) []const u8 {
        return switch (mode) {
            .none => "--passes=verify",
            .speed => "--passes=verify,release-o3,verify",
            .size => "--passes=verify,release-oz,verify",
        };
    }
};

pub const CRequirements = struct {
    gnu_assembly: bool = false,
    stack_guards: bool = false,
    function_sections: bool = false,
    data_sections: bool = false,

    pub fn fromFrontendReply(reply: []const u8) ?CRequirements {
        var result: CRequirements = .{};
        var lines = std.mem.tokenizeScalar(u8, reply, '\n');
        while (lines.next()) |line| {
            if (std.mem.eql(u8, line, "gnu-assembly")) {
                result.gnu_assembly = true;
            } else if (std.mem.eql(u8, line, "stack-guards")) {
                result.stack_guards = true;
            } else if (std.mem.eql(u8, line, "function-sections")) {
                result.function_sections = true;
            } else if (std.mem.eql(u8, line, "data-sections")) {
                result.data_sections = true;
            } else return null;
        }
        // GNU as materializes separate sections and their relocation tables.
        result.gnu_assembly = result.gnu_assembly or result.function_sections or result.data_sections;
        return result;
    }
};

pub fn emitC(provider: Provider, comp: *Compilation, arena: std.mem.Allocator, source_path: []const u8, raw_path: []const u8, object_path: []const u8, target: *const std.Target, debug_lines: bool, optimization: COptimization, requirements: CRequirements) link.Error!void {
    var flags: std.ArrayList([]const u8) = .empty;
    try flags.appendSlice(arena, &c_emit_args);
    try flags.append(arena, optimization.passFlag());
    try flags.append(arena, if (target.abi == .musl) "--target=x86_64-unknown-linux-musl" else "--target=x86_64-unknown-linux-gnu");
    if (debug_lines) try flags.append(arena, "--dwarf-lines");
    if (requirements.gnu_assembly) try flags.append(arena, "--gnu-assembly");
    if (requirements.stack_guards) try flags.append(arena, "--stack-guards");
    if (requirements.function_sections) try flags.append(arena, "--function-sections");
    if (requirements.data_sections) try flags.append(arena, "--data-sections");
    try provider.emitRaw(comp, arena, source_path, flags.items, raw_path, object_path);
}

fn emitRaw(provider: Provider, comp: *Compilation, arena: std.mem.Allocator, source_name: []const u8, flags: []const []const u8, raw_path: []const u8, object_path: []const u8) link.Error!void {
    const io = comp.io;
    const diags = &comp.link_diags;
    var object = Io.Dir.cwd().createFileAtomic(io, object_path, .{ .replace = true }) catch |err|
        return diags.fail("unable to create z_llvm object '{s}': {t}", .{ object_path, err });
    defer object.deinit(io);
    try run(provider, comp, arena, "object emitter", source_name, flags, raw_path, object.file);
    object.replace(io) catch |err|
        return diags.fail("unable to publish z_llvm object '{s}': {t}", .{ object_path, err });
}

fn run(
    provider: Provider,
    comp: *Compilation,
    arena: std.mem.Allocator,
    stage: []const u8,
    source_name: []const u8,
    flags: []const []const u8,
    input: []const u8,
    output: Io.File,
) link.Error!void {
    const io = comp.io;
    const diags = &comp.link_diags;
    const st = Io.Dir.cwd().statFile(io, input, .{}) catch |err|
        return diags.fail("unable to stat z_llvm {s} input '{s}': {t}", .{ stage, input, err });
    const argv = try arena.alloc([]const u8, flags.len + 3);
    argv[0] = provider.path;
    @memcpy(argv[1..][0..flags.len], flags);
    argv[argv.len - 2] = try std.fmt.allocPrint(arena, "--input-limit={d}", .{st.size +| 1});
    argv[argv.len - 1] = input;
    var child = std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .{ .file = output },
        .stderr = .pipe,
    }) catch |err| return diags.fail("unable to start z_llvm {s} '{s}': {t}", .{ stage, provider.path, err });
    defer child.kill(io);
    var buffer: [4096]u8 = undefined;
    var stderr = child.stderr.?.readerStreaming(io, &buffer);
    const diagnostic = stderr.interface.allocRemaining(arena, .limited(32 * 1024 * 1024)) catch |err|
        return diags.fail("unable to read z_llvm {s} diagnostic: {t}", .{ stage, err });
    const term = child.wait(io) catch |err|
        return diags.fail("unable to wait for z_llvm {s}: {t}", .{ stage, err });
    switch (term) {
        .exited => |code| if (code != 0) return diags.fail("z_llvm {s} for '{s}' exited {d}: {s}", .{ stage, source_name, code, diagnostic }),
        else => return diags.fail("z_llvm {s} for '{s}' terminated {any}: {s}", .{ stage, source_name, term, diagnostic }),
    }
}
