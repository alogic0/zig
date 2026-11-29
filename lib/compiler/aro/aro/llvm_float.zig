//! Scalar C floating operations. In a dynamic rounding environment the
//! operation must remain visible to LLVM until instruction selection.
const std = @import("std");
const B = std.zig.llvm.Builder;
const Error = @import("Compilation.zig").Error;
const N = @import("Tree.zig").Node.Index;

fn metadata(b: *B, text: []const u8) !B.Value {
    return (try b.metadataString(text)).toMetadata().toValue();
}

fn suffix(c: anytype, n: N, ty: B.Type) Error![]const u8 {
    return switch (ty) {
        .float => "f32",
        .double => "f64",
        .x86_fp80 => "f80",
        .i1 => "i1",
        .i8 => "i8",
        .i16 => "i16",
        .i32 => "i32",
        .i64 => "i64",
        else => c.fail(n, "unsupported constrained floating-point operand type", .{}),
    };
}

fn intrinsic(c: anytype, n: N, operation: []const u8, overload: []const u8, ret: B.Type, args: []const B.Value) Error!B.Value {
    const name = try c.b.strtabStringFmt("llvm.experimental.constrained.{s}.{s}", .{ operation, overload });
    var types: [4]B.Type = undefined;
    for (args, types[0..args.len]) |arg, *ty| ty.* = arg.typeOfWip(c.w);
    const function_ty = try c.b.fnType(ret, types[0..args.len], .normal);
    const callee = if (c.b.getGlobal(name)) |global| callee: {
        if (global.ptrConst(c.b).kind != .function or global.typeOf(c.b) != function_ty)
            return c.fail(n, "conflicting declaration of a floating-point intrinsic", .{});
        break :callee global.toValue();
    } else (try c.b.addFunction(function_ty, name, .default)).toValue(c.b);
    var attrs = try B.FunctionAttributes.none.toWip(c.b);
    defer attrs.deinit(c.b);
    try attrs.addFnAttr(.strictfp, c.b);
    return c.w.call(.normal, .ccc, try attrs.finish(c.b), function_ty, callee, args, "");
}

pub fn binary(c: anytype, n: N, tag: B.Function.Instruction.Tag, lhs: B.Value, rhs: B.Value) Error!B.Value {
    if (!c.options.strict_fp) return c.w.bin(tag, lhs, rhs, "");
    const ty = lhs.typeOfWip(c.w);
    const overload = try suffix(c, n, ty);
    return intrinsic(c, n, @tagName(tag), overload, ty, &.{
        lhs, rhs, try metadata(c.b, "round.dynamic"), try metadata(c.b, if (c.options.trapping_math) "fpexcept.strict" else "fpexcept.ignore"),
    });
}

pub fn compare(c: anytype, n: N, pred: B.FloatCondition, lhs: B.Value, rhs: B.Value) Error!B.Value {
    if (!c.options.strict_fp) return c.w.fcmp(.normal, pred, lhs, rhs, "");
    const operation = switch (pred) {
        .oeq, .une => "fcmp",
        .olt, .ole, .ogt, .oge => "fcmps",
        else => unreachable,
    };
    return intrinsic(c, n, operation, try suffix(c, n, lhs.typeOfWip(c.w)), .i1, &.{
        lhs, rhs, try metadata(c.b, @tagName(pred)), try metadata(c.b, if (c.options.trapping_math) "fpexcept.strict" else "fpexcept.ignore"),
    });
}

pub fn cast(c: anytype, n: N, tag: B.Function.Instruction.Tag, value: B.Value, dest: B.Type) Error!B.Value {
    const src = value.typeOfWip(c.w);
    // A signed 64-bit x87 integer transfer covers the entire range of an
    // unsigned 32-bit (or narrower) C type. Use the same conversion in both
    // FP modes so strict requests retain their exception and rounding metadata.
    if (tag == .uitofp and dest == .x86_fp80 and src.scalarBits(c.b) <= 32) {
        return cast(c, n, .sitofp, try c.w.cast(.zext, value, .i64, ""), dest);
    }
    if (tag == .fptoui and src == .x86_fp80 and dest.scalarBits(c.b) <= 32) {
        return c.w.cast(.trunc, try cast(c, n, .fptosi, value, .i64), dest, "");
    }
    if (!c.options.strict_fp) return c.w.cast(tag, value, dest, "");
    const signed_int_to_extended = tag == .sitofp and (src == .i32 or src == .i64) and dest == .x86_fp80;
    const extended_to_signed_int = tag == .fptosi and src == .x86_fp80 and (dest == .i32 or dest == .i64);
    if ((src == .x86_fp80 or dest == .x86_fp80) and tag != .fpext and tag != .fptrunc and !signed_int_to_extended and !extended_to_signed_int)
        return c.fail(n, "unsupported constrained conversion between long double and an integer", .{});
    var buf: [16]u8 = undefined;
    const overload = std.fmt.bufPrint(&buf, "{s}.{s}", .{ try suffix(c, n, dest), try suffix(c, n, src) }) catch unreachable;
    const except = try metadata(c.b, if (c.options.trapping_math) "fpexcept.strict" else "fpexcept.ignore");
    return switch (tag) {
        .fpext, .fptosi, .fptoui => intrinsic(c, n, @tagName(tag), overload, dest, &.{ value, except }),
        .fptrunc, .sitofp, .uitofp => intrinsic(c, n, @tagName(tag), overload, dest, &.{ value, try metadata(c.b, "round.dynamic"), except }),
        else => unreachable,
    };
}
