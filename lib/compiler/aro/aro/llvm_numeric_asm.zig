const std = @import("std");
const B = std.zig.llvm.Builder;
const Tree = @import("Tree.zig");
const Expr = @import("llvm_expr.zig");
const literal = @import("llvm_asm.zig").literal;
const Error = @import("Compilation.zig").Error;

const Op = enum { cvtsd2si, cvtss2si, clz, ctz };

pub fn parse(template: []const u8) ?Op {
    if (std.mem.eql(u8, template, "cvtsd2si %1, %0")) return .cvtsd2si;
    if (std.mem.eql(u8, template, "cvtss2si %1, %0")) return .cvtss2si;
    if (std.mem.eql(u8, template, "bsr %1,%0 ; xor $63,%0")) return .clz;
    if (std.mem.eql(u8, template, "bsf %1,%0")) return .ctz;
    return null;
}

pub fn lower(c: anytype, n: Tree.Node.Index, stmt: Tree.Node.AsmStmt, op: Op) Error!void {
    const scan = op == .clz or op == .ctz;
    if (stmt.inputs.len != 1 or stmt.outputs.len != 1 or stmt.clobbers.len != 0 or
        (scan and stmt.quals.@"volatile")) return c.fail(n, "unsupported numeric GNU asm operands or qualifiers", .{});
    const input = stmt.inputs[0];
    const output = stmt.outputs[0];
    const ty: B.Type = switch (op) {
        .clz, .ctz => .i64,
        .cvtss2si => .float,
        .cvtsd2si => .double,
    };
    if (!std.mem.eql(u8, try literal(c, output.constraint), "=r") or
        !std.mem.eql(u8, try literal(c, input.constraint), if (scan) "r" else "x") or
        try c.ty(input.expr.qt(c.tree), input.expr) != ty or
        try c.ty(output.expr.qt(c.tree), output.expr) != .i64)
        return c.fail(n, "unsupported numeric GNU asm constraint or operand type", .{});
    const dst = try Expr.address(c, output.expr);
    const val = try Expr.value(c, input.expr);
    const result = if (scan)
        try c.w.callIntrinsic(.normal, .none, if (op == .clz) .ctlz else .cttz, &.{.i64}, &.{ val, try c.b.intValue(.i1, 1) }, "")
    else
        try c.w.callAsm(.none, try c.b.fnType(.i64, &.{ty}, .normal), .{ .sideeffect = stmt.quals.@"volatile" }, try c.b.string(if (op == .cvtsd2si) "cvtsd2si $1, $0" else "cvtss2si $1, $0"), try c.b.string("=r,x,~{dirflag},~{fpsr},~{flags}"), &.{val}, "");
    return Expr.store(c, output.expr, dst, result);
}
