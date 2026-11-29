//! Standard LLVM debug metadata for source-level C object debugging.
const std = @import("std");
const B = std.zig.llvm.Builder;
const Tree = @import("Tree.zig");
const QualType = @import("TypeStore.zig").QualType;
const Error = @import("Compilation.zig").Error;

fn file(c: anytype, path: []const u8) Error!B.Metadata {
    // Keep a relative source name relative to the compiler's working directory.
    return c.b.debugFile(try c.b.metadataString(path), try c.b.metadataString(c.options.compilation_dir));
}

pub fn init(c: anytype) Error!void {
    c.debug_unit = try c.b.debugCompileUnit(try file(c, c.options.source_path), try c.b.metadataString("Aro (Zig SDK)"), null, null, .{ .optimized = false });
    try c.b.addNamedMetadata(try c.b.string("llvm.dbg.cu"), &.{c.debug_unit.?});
    const flags = [_]B.Metadata{
        try flag(c.b, 2, "Debug Info Version", 3),
        try flag(c.b, 7, "Dwarf Version", 4),
    };
    try c.b.addNamedMetadata(try c.b.string("llvm.module.flags"), &flags);
}

fn flag(b: *B, behavior: u32, name: []const u8, x: u32) Error!B.Metadata {
    return b.metadataTuple(&.{ try b.metadataConstant(try b.intConst(.i32, behavior)), (try b.metadataString(name)).toMetadata(), try b.metadataConstant(try b.intConst(.i32, x)) });
}

fn typeInfo(c: anytype, qt: QualType) Error!?B.Metadata {
    const comp = c.tree.comp;
    const size = (qt.sizeofOrNull(comp) orelse return null) * 8;
    var spelling: std.Io.Writer.Allocating = .init(comp.gpa);
    defer spelling.deinit();
    qt.print(comp, &spelling.writer) catch return error.OutOfMemory;
    const name = try c.b.metadataString(spelling.written());
    return switch (qt.base(comp).type) {
        .void => null,
        .bool => try c.b.debugBoolType(name, size),
        .int, .@"enum" => if (qt.signedness(comp) == .signed)
            try c.b.debugSignedType(name, size)
        else
            try c.b.debugUnsignedType(name, size),
        .float => try c.b.debugFloatType(name, size),
        .pointer => |p| try c.b.debugPointerType(null, null, null, 0, try typeInfo(c, p.child), size, @as(u64, qt.alignof(comp)) * 8, 0),
        else => null,
    };
}

pub fn function(c: anytype, n: Tree.Node.Index, idx: B.Function.Index) Error!void {
    const node = n.get(c.tree).function;
    const loc = c.tree.tokens.items(.loc)[node.name_tok].expand(c.tree.comp);
    const sig = node.qt.base(c.tree.comp).type.func;
    const types = try c.b.gpa.alloc(B.Metadata.Optional, 1 + sig.params.len);
    defer c.b.gpa.free(types);
    types[0] = .wrap(try typeInfo(c, sig.return_type));
    for (sig.params, types[1..]) |p, *t| t.* = .wrap(try typeInfo(c, p.qt));
    const name = try c.b.metadataString(c.tree.tokSlice(node.name_tok));
    const scope = try c.b.debugSubprogram(try file(c, loc.path), name, null, loc.line_no, loc.line_no, try c.b.debugSubroutineType(try c.b.metadataTupleOptionals(types)), .{ .di_flags = .{}, .sp_flags = .{ .Definition = true, .LocalToUnit = node.static } }, c.debug_unit);
    idx.setSubprogram(scope, c.b);
    c.debug_scope = scope;
    c.debug_scope_path = loc.path;
    try location(c, n);
}

pub fn location(c: anytype, n: Tree.Node.Index) Error!void {
    const loc = c.tree.tokens.items(.loc)[n.tok(c.tree)];
    if (loc.id.index == .generated or loc.id.index == .unused) return;
    const expanded = loc.expand(c.tree.comp);
    const scope = if (std.mem.eql(u8, c.debug_scope_path, expanded.path)) c.debug_scope.? else try c.b.debugLexicalBlock(c.debug_scope, try file(c, expanded.path), expanded.line_no, expanded.col);
    c.w.debug_location = .{ .location = .{ .scope = scope.toOptional(), .inlined_at = .none, .line = expanded.line_no, .column = expanded.col } };
}
