//! Private SDK frontend. The driver owns temporary files and ELF publication.
const std = @import("std");
const aro = @import("aro/aro.zig");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var stderr_buf: [4096]u8 = undefined;
    var stderr = std.Io.File.stderr().writerStreaming(init.io, &stderr_buf);
    var diagnostics: aro.Diagnostics = .{ .output = .{ .to_writer = .{
        .mode = .no_color,
        .writer = &stderr.interface,
    } } };
    defer diagnostics.deinit();
    var comp = try aro.Compilation.init(.{
        .gpa = init.gpa,
        .arena = arena,
        .io = init.io,
        .diagnostics = &diagnostics,
        .environ_map = init.environ_map,
    });
    defer comp.deinit();
    comp.strict_object_attributes = true;
    comp.code_gen_options.emit_llvm_aliases = true;
    comp.code_gen_options.emit_llvm_used = true;
    var driver: aro.Driver = .{
        .comp = &comp,
        .diagnostics = &diagnostics,
        .aro_name = args[0],
        .only_compile = true,
        .emit_ir = emit,
    };
    defer driver.deinit();
    driver.compileTree(args) catch |err| switch (err) {
        error.FatalError => std.process.exit(1),
        else => |e| return e,
    };
    if (diagnostics.errors != 0) std.process.exit(1);
}

fn emit(d: *aro.Driver, source: aro.Source, tree: *const aro.Tree) aro.Compilation.Error!void {
    const target = d.comp.target.toZigTarget();
    if (target.cpu.arch != .x86_64 or target.os.tag != .linux or (target.abi != .gnu and target.abi != .musl) or target.ofmt != .elf)
        return d.fatal("unsupported direct C object target", .{});
    const debug_lines = d.comp.code_gen_options.debug != .strip;
    const cwd = std.zig.getResolvedCwd(d.comp.io, d.comp.arena) catch |err|
        return d.fatal("unable to resolve compilation directory: {s}", .{@errorName(err)});
    var builder = try std.zig.llvm.Builder.init(.{
        .allocator = d.comp.gpa,
        .target = &target,
        .name = source.path,
        .strip = !debug_lines,
    });
    defer builder.deinit();
    try aro.llvm_lower.lowerWithOptions(tree, &builder, .{
        .sanitize_undefined = d.sanitize_undefined,
        .stack_protector_strong = d.stack_protection == .strong,
        .stack_protector_all = d.stack_protection == .all,
        .emit_required_stack_guards = true,
        .strict_fp = d.strict_fp or d.trapping_math,
        .trapping_math = d.trapping_math,
        .debug_lines = debug_lines,
        .source_path = source.path,
        .compilation_dir = cwd,
    });
    if (d.diagnostics.errors != 0) return error.FatalError;
    const path = d.output_name.?;
    builder.printToFilePath(d.comp.io, d.comp.cwd, path) catch |err|
        return d.fatal("unable to write C LLVM IR '{s}': {s}", .{ path, @errorName(err) });
    const stdout = std.Io.File.stdout();
    if (d.comp.code_gen_options.func_sections)
        stdout.writeStreamingAll(d.comp.io, "function-sections\n") catch |err| return d.fatal("reporting function sections: {s}", .{@errorName(err)});
    if (d.comp.code_gen_options.data_sections)
        stdout.writeStreamingAll(d.comp.io, "data-sections\n") catch |err| return d.fatal("reporting data sections: {s}", .{@errorName(err)});
    if (builder.module_asm.items.len != 0) {
        std.Io.File.stdout().writeStreamingAll(d.comp.io, "gnu-assembly\n") catch |err|
            return d.fatal("unable to report file-scope assembly: {s}", .{@errorName(err)});
    }
    for (builder.functions.items) |function| {
        const attributes = function.attributes.func(&builder);
        if (attributes == .none) continue;
        for (attributes.slice(&builder)) |attr| {
            if (attr.getKind(&builder) == .sspreq) {
                std.Io.File.stdout().writeStreamingAll(d.comp.io, "stack-guards\n") catch |err|
                    return d.fatal("unable to report required C stack guards: {s}", .{@errorName(err)});
                return;
            }
        }
    }
}
