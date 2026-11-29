//! Lower the typed x87 operand forms used by musl. The private, leaf SysV
//! helpers take pointers, leaving the ordinary C long double ABI unchanged.
const std = @import("std");
const B = std.zig.llvm.Builder;
const Tree = @import("Tree.zig");
const Expr = @import("llvm_expr.zig");
const literal = @import("llvm_asm.zig").literal;
const Error = @import("Compilation.zig").Error;
const N = Tree.Node.Index;

fn helper(c: anytype, n: N, comptime name: []const u8, ret: B.Type, params: []const B.Type, comptime code: []const u8) Error!B.Value {
    const ty = try c.b.fnType(ret, params, .normal);
    const sym = try c.b.strtabString(name);
    if (c.b.getGlobal(sym)) |g| {
        if (g.ptrConst(c.b).kind != .function or g.typeOf(c.b) != ty)
            return c.fail(n, "conflicting x87 assembly helper declaration", .{});
        return g.toValue();
    }
    try c.b.module_asm.appendSlice(c.b.gpa, ".pushsection .text." ++ name ++ ",\"ax\",@progbits\n.local " ++ name ++ "\n.type " ++ name ++ ",@function\n" ++
        name ++ ":\n" ++ code ++ "\nret\n.size " ++ name ++ ",.-" ++ name ++ "\n.popsection\n");
    return (try c.b.addFunction(ty, sym, .default)).toValue(c.b);
}

fn spill(c: anytype, n: N, value: B.Value) Error!B.Value {
    const slot = try c.tempSlot(n, n.qt(c.tree));
    _ = try c.w.store(.normal, value, slot, .fromByteUnits(16));
    return slot;
}

pub fn fistp(c: anytype, n: N, stmt: Tree.Node.AsmStmt) Error!void {
    if (stmt.outputs.len != 1 or stmt.inputs.len != 1 or stmt.clobbers.len != 1)
        return c.fail(n, "fistpll requires a 64-bit memory output, an x87 input and an st clobber", .{});
    const dst = stmt.outputs[0];
    const src = stmt.inputs[0];
    if (!std.mem.eql(u8, try literal(c, dst.constraint), "=m") or !std.mem.eql(u8, try literal(c, src.constraint), "t") or
        !std.mem.eql(u8, try literal(c, stmt.clobbers[0]), "st") or try c.ty(dst.expr.qt(c.tree), dst.expr) != .i64 or
        try c.ty(src.expr.qt(c.tree), src.expr) != .x86_fp80)
        return c.fail(n, "unsupported fistpll constraint or operand type", .{});
    const out = try Expr.address(c, dst.expr);
    const operand = try spill(c, src.expr, try Expr.value(c, src.expr));
    const sig = try c.b.fnType(.void, &.{ .ptr, .ptr }, .normal);
    const callee = try helper(c, n, ".Laro_x87_fistpll", .void, &.{ .ptr, .ptr }, "fldt (%rdi)\nfistpq (%rsi)");
    _ = try c.w.call(.normal, .ccc, .none, sig, callee, &.{ operand, out }, "");
}

pub fn remainderStep(c: anytype, n: N, stmt: Tree.Node.AsmStmt) Error!void {
    if (stmt.outputs.len != 2 or stmt.inputs.len != 1 or stmt.clobbers.len != 0)
        return c.fail(n, "fprem1 requires tied ST(0), AX status, and ST(1) operands", .{});
    const x = stmt.outputs[0];
    const status = stmt.outputs[1];
    const y = stmt.inputs[0];
    const sw_ty = try c.ty(status.expr.qt(c.tree), status.expr);
    if (!std.mem.eql(u8, try literal(c, x.constraint), "+t") or !std.mem.eql(u8, try literal(c, status.constraint), "=a") or
        !std.mem.eql(u8, try literal(c, y.constraint), "u") or try c.ty(x.expr.qt(c.tree), x.expr) != .x86_fp80 or
        try c.ty(y.expr.qt(c.tree), y.expr) != .x86_fp80 or (sw_ty != .i16 and sw_ty != .i32))
        return c.fail(n, "unsupported fprem1 constraint or operand type", .{});
    const x_dst = try Expr.address(c, x.expr);
    const sw_dst = try Expr.address(c, status.expr);
    const x_slot = try spill(c, x.expr, try Expr.load(c, x.expr, x_dst));
    const y_slot = try spill(c, y.expr, try Expr.value(c, y.expr));
    // Execute one reduction. C2 and the quotient bits belong to this step;
    // the original C loop decides whether another reduction is necessary.
    const sig = try c.b.fnType(.i32, &.{ .ptr, .ptr }, .normal);
    const callee = try helper(c, n, ".Laro_x87_fprem1", .i32, &.{ .ptr, .ptr }, "fldt (%rsi)\nfldt (%rdi)\nfprem1\nfnstsw %ax\nfstpt (%rdi)\nfstp %st(0)\nmovzwl %ax,%eax");
    const sw = try c.w.call(.normal, .ccc, .none, sig, callee, &.{ x_slot, y_slot }, "");
    try Expr.store(c, x.expr, x_dst, try c.w.load(.normal, .x86_fp80, x_slot, .fromByteUnits(16), ""));
    try Expr.store(c, status.expr, sw_dst, if (sw_ty == .i32) sw else try c.w.cast(.trunc, sw, .i16, ""));
}

pub fn addressInputs(c: anytype, n: N, stmt: Tree.Node.AsmStmt) Error!void {
    if (stmt.clobbers.len != 0) return c.fail(n, "unsupported clobbers on address-only asm", .{});
    var args: [2]B.Value = undefined;
    for (stmt.inputs, &args) |input, *value| {
        if (!std.mem.eql(u8, try literal(c, input.constraint), "X") or !input.expr.qt(c.tree).isPointer(c.tree.comp))
            return c.fail(n, "empty two-input asm requires two X pointer operands", .{});
        value.* = try Expr.value(c, input.expr);
    }
    _ = try c.w.callAsm(.none, try c.b.fnType(.void, &.{ .ptr, .ptr }, .normal), .{ .sideeffect = true }, try c.b.string(""), try c.b.string("X,X,~{dirflag},~{fpsr},~{flags}"), &args, "");
}
