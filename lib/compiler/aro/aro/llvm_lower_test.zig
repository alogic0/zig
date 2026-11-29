//! Exercise the typed C frontend at the same all-or-error boundary as the driver.
const std = @import("std");
const Compilation = @import("Compilation.zig");
const Diagnostics = @import("Diagnostics.zig");
const Preprocessor = @import("Preprocessor.zig");
const lower = @import("llvm_lower.zig");

fn emit(source: []const u8, diagnostics: *std.Io.Writer, output: *std.Io.Writer) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var messages: Diagnostics = .{ .output = .{ .to_writer = .{ .mode = .no_color, .writer = diagnostics } } };
    defer messages.deinit();
    var comp = try Compilation.init(.{
        .gpa = std.testing.allocator,
        .arena = arena.allocator(),
        .diagnostics = &messages,
        .io = std.testing.io,
        .environ_map = null,
    });
    defer comp.deinit();
    const file = try comp.addSourceFromBuffer("case.c", source);
    var pp = try Preprocessor.init(&comp, .{ .base_file = file.id });
    defer pp.deinit();
    _ = try pp.preprocess(try comp.generateBuiltinMacros(.no_system_defines));
    try pp.addToken(try pp.preprocess(file));
    var tree = try pp.parse();
    defer tree.deinit();
    try std.testing.expectEqual(0, messages.errors);
    var builder = try std.zig.llvm.Builder.init(.{ .allocator = std.testing.allocator, .name = "case.c" });
    defer builder.deinit();
    try lower.lower(&tree, &builder);
    try builder.print(output);
}

test "C object lowering keeps an uncalled external definition and a switch over an initialized local array" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\extern int imported;
        \\_Static_assert(sizeof((int)1 << (unsigned long)1) == sizeof(int), "shift result is lhs");
        \\long shift_sign(int x, unsigned long n) { x >>= n; return x; }
        \\const unsigned char payload[3] = {2, 3, 4};
        \\__attribute__((visibility("hidden"))) int calculate(int n) {
        \\    int slots[6] = { n, [2] = n + 1 };
        \\    switch (n) { case 2: return slots[2]; default: return imported + slots[5]; }
        \\}
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    for ([_][]const u8{ "define hidden i32 @calculate(", "@payload = ", "@imported = external global", "switch i32 ", "ashr i32 " }) |needle| {
        try std.testing.expect(std.mem.find(u8, ir.written(), needle) != null);
    }
}

test "C object lowering publishes no partial IR when a later definition is unsupported" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try std.testing.expectError(error.FatalError, emit(
        \\int valid(int x) { return x + 1; }
        \\__attribute__((ms_abi)) int foreign(int value) { return value; }
    , &diagnostics.writer, &ir.writer));
    try std.testing.expect(std.mem.find(u8, diagnostics.written(), "case.c:2:") != null);
    try std.testing.expect(std.mem.find(u8, diagnostics.written(), "fatal error:") != null);
    try std.testing.expectEqualStrings("", ir.written());
}
