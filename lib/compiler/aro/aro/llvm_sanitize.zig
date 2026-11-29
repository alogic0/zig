//! Runtime guards for the SDK's full C undefined-behavior sanitizer.
//! Descriptor and argument layouts follow the UBSan ABI consumed by
//! lib/ubsan_rt.zig. Keep check generation separate from C value conversion.
const std = @import("std");
const B = std.zig.llvm.Builder;
const N = @import("Tree.zig").Node.Index;
const Tree = @import("Tree.zig");
const QualType = @import("TypeStore.zig").QualType;
const Error = @import("Compilation.zig").Error;

fn structure(c: anytype, fields: []const B.Constant) Error!B.Constant {
    const types = try c.tree.comp.gpa.alloc(B.Type, fields.len);
    defer c.tree.comp.gpa.free(types);
    for (fields, types) |field, *ty| ty.* = field.typeOf(c.b);
    return c.b.structConst(try c.b.structType(.normal, types), fields);
}

fn data(c: anytype, name: B.StrtabString, init: B.Constant, mutability: B.Mutability) Error!B.Constant {
    if (c.b.getGlobal(name)) |g| return g.toConst();
    const object = try c.b.addVariable(name, init.typeOf(c.b), .default);
    object.ptr(c.b).global.setLinkage(.private, c.b);
    object.setMutability(mutability, c.b);
    try object.setInitializer(init, c.b);
    return object.toConst(c.b);
}

fn source(c: anytype, n: N) Error!B.Constant {
    // Clang diagnoses a subscript at the start of its base expression.
    var origin = n;
    if (n.get(c.tree) == .array_access_expr) {
        origin = n.get(c.tree).array_access_expr.base;
        while (origin.get(c.tree) == .cast and origin.get(c.tree).cast.implicit)
            origin = origin.get(c.tree).cast.operand;
    }
    const loc = origin.loc(c.tree).expand(c.tree.comp);
    const filename_z = try c.tree.comp.gpa.dupeSentinel(u8, loc.path, 0);
    defer c.tree.comp.gpa.free(filename_z);
    const str = try c.b.string(filename_z[0 .. filename_z.len + 1]);
    const filename = try data(c, try c.b.strtabStringFmt(".c.ubsan.filename.{d}", .{@backingInt(str)}), try c.b.stringConst(str), .constant);
    return structure(c, &.{ filename, try c.b.intConst(.i32, loc.line_no), try c.b.intConst(.i32, loc.col) });
}

fn descriptor(c: anytype, qt: QualType) Error!B.Constant {
    const comp = c.tree.comp;
    const int_ty = qt.isRealInt(comp);
    const repr = if (qt.get(comp, .@"enum")) |e| e.tag orelse qt else qt;
    const kind: u16 = if (int_ty) 0 else if (qt.isFloat(comp)) 1 else 0xffff;
    const info: u16 = if (int_ty)
        (@as(u16, std.math.log2_int(u64, qt.sizeof(comp) * 8)) << 1) | @intFromBool(repr.signedness(comp) == .signed)
    else if (kind == 1) @intCast(qt.bitSizeof(comp)) else 0;
    var name: std.Io.Writer.Allocating = .init(comp.gpa);
    defer name.deinit();
    name.writer.writeByte('\'') catch return error.OutOfMemory;
    qt.print(comp, &name.writer) catch return error.OutOfMemory;
    name.writer.writeAll("'\x00") catch return error.OutOfMemory;
    // UBSan prints arrays as 'int[N]'; Aro's declarator printer places a
    // space before the first dimension for an anonymous array declarator.
    const display_name = try std.mem.replaceOwned(u8, comp.gpa, name.written(), " [", "[");
    defer comp.gpa.free(display_name);
    const str = try c.b.string(display_name);
    const desc = try structure(c, &.{ try c.b.intConst(.i16, kind), try c.b.intConst(.i16, info), try c.b.stringConst(str) });
    return data(c, try c.b.strtabStringFmt(".c.ubsan.type.{d}.{d}.{d}", .{ @backingInt(str), kind, info }), desc, .constant);
}

fn intptr(c: anytype) Error!B.Type {
    return c.b.intType(c.tree.comp.target.ptrBitWidth());
}

fn handle(c: anytype, n: N, val: B.Value) Error!B.Value {
    const ty = val.typeOfWip(c.w);
    const word = try intptr(c);
    if (ty.isPointer(c.b)) return c.w.cast(.ptrtoint, val, word, "");
    if (!ty.isInteger(c.b) or ty.scalarBits(c.b) > word.scalarBits(c.b))
        return c.fail(n, "unsupported wide C sanitizer operand", .{});
    return c.w.cast(.zext, val, word, "");
}

// C truncates before checking representability. In particular, negative
// fractions greater than -1 are representable as unsigned zero.
fn floatCastRange(comptime F: type, c: anytype, value: B.Value, bits: u7, signed: bool) Error!B.Value {
    const magnitude_bits: u7 = bits - @intFromBool(signed);
    const upper: i128 = @as(i128, 1) << magnitude_bits;
    const lower: i128 = if (signed) -upper - 1 else -1;
    var lower_value: F = @floatFromInt(lower);
    // Use the greatest source-format number at or below the mathematical
    // exclusive lower bound. Rounding up would incorrectly reject INT_MIN.
    if (@as(i128, @intFromFloat(lower_value)) > lower)
        lower_value = std.math.nextAfter(F, lower_value, -std.math.inf(F));
    const lo = if (F == f32) try c.b.floatConst(lower_value) else try c.b.doubleConst(lower_value);
    const hi = if (F == f32) try c.b.floatConst(@floatFromInt(upper)) else try c.b.doubleConst(@floatFromInt(upper));
    const above = try c.w.fcmp(.normal, .ogt, value, lo.toValue(), "");
    const below = try c.w.fcmp(.normal, .olt, value, hi.toValue(), "");
    return c.w.bin(.@"and", above, below, "");
}

pub fn floatToInteger(c: anytype, n: N, value: B.Value, from: QualType, to: QualType) Error!void {
    const ty = value.typeOfWip(c.w);
    const bits = to.bitSizeof(c.tree.comp);
    if ((ty != .float and ty != .double) or bits == 0 or bits > 64 or c.options.strict_fp)
        return c.fail(n, "unsupported sanitized C floating-to-integer cast in this mode", .{});
    const signed = to.signedness(c.tree.comp) == .signed;
    const ok = if (ty == .float) try floatCastRange(f32, c, value, @intCast(bits), signed) else try floatCastRange(f64, c, value, @intCast(bits), signed);
    const payload = try c.w.cast(.bitcast, value, try c.b.intType(ty.scalarBits(c.b)), "");
    try guard(c, n, ok, "float_cast_overflow", &.{ try source(c, n), try descriptor(c, from), try descriptor(c, to) }, &.{payload});
}

/// Emit the recoverable handler call. The runtime determines whether it
/// returns. Both paths must remain valid when linked to a recovering runtime.
fn guard(c: anytype, n: N, ok: B.Value, comptime suffix: []const u8, fields: []const B.Constant, values: []const B.Value) Error!void {
    const meta = try structure(c, fields);
    // A single C expression can need multiple guards (such as index bounds,
    // address overflow and alignment). Each report kind owns its own record.
    const nm = try c.b.strtabStringFmt(".c.ubsan." ++ suffix ++ ".{d}.{d}", .{ @backingInt(n), @backingInt(meta) });
    const arg0 = try data(c, nm, meta, .global);
    const handler_name = try c.b.strtabString("__ubsan_handle_" ++ suffix);
    var arg_types: [3]B.Type = undefined;
    arg_types[0] = try c.b.ptrType(.default);
    for (arg_types[1..][0..values.len]) |*ty| ty.* = try intptr(c);
    const fn_ty = try c.b.fnType(.void, arg_types[0 .. values.len + 1], .normal);
    const handler = if (c.b.getGlobal(handler_name)) |existing| blk: {
        if (existing.typeOf(c.b) != fn_ty or existing.ptrConst(c.b).kind != .function)
            return c.fail(n, "conflicting UBSan handler declaration", .{});
        break :blk existing.toValue();
    } else (try c.b.addFunction(fn_ty, handler_name, .default)).toValue(c.b);

    const bad = try c.w.block(1, "ubsan.report");
    const cont = try c.w.block(2, "ubsan.cont");
    _ = try c.w.brCond(ok, cont, bad, .none);
    c.enter(bad);
    var args: [3]B.Value = undefined;
    args[0] = arg0.toValue();
    for (values, args[1..][0..values.len]) |val, *arg| arg.* = try handle(c, n, val);
    _ = try c.w.call(.normal, .ccc, .none, fn_ty, handler, args[0 .. values.len + 1], "");
    _ = try c.w.br(cont);
    c.enter(cont);
}

pub fn arithmetic(c: anytype, n: N, op: B.Function.Instruction.Tag, lhs: B.Value, rhs: B.Value, qt: QualType) Error!B.Value {
    const ty = lhs.typeOfWip(c.w);
    const intrinsic: B.Intrinsic = switch (op) {
        .add => .@"sadd.with.overflow",
        .sub => .@"ssub.with.overflow",
        .mul => .@"smul.with.overflow",
        else => unreachable,
    };
    const pair = try c.w.callIntrinsic(.normal, .none, intrinsic, &.{ty}, &.{ lhs, rhs }, "");
    const result = try c.w.extractValue(pair, &.{0}, "");
    const ok = try c.w.not(try c.w.extractValue(pair, &.{1}, ""), "");
    const fields = [_]B.Constant{ try source(c, n), try descriptor(c, qt) };
    switch (op) {
        .add => try guard(c, n, ok, "add_overflow", &fields, &.{ lhs, rhs }),
        .sub => try guard(c, n, ok, "sub_overflow", &fields, &.{ lhs, rhs }),
        .mul => try guard(c, n, ok, "mul_overflow", &fields, &.{ lhs, rhs }),
        else => unreachable,
    }
    return result;
}

pub fn negation(c: anytype, n: N, x: B.Value, qt: QualType) Error!B.Value {
    const ty = x.typeOfWip(c.w);
    const zero = try c.b.intValue(ty, 0);
    const pair = try c.w.callIntrinsic(.normal, .none, .@"ssub.with.overflow", &.{ty}, &.{ zero, x }, "");
    const result = try c.w.extractValue(pair, &.{0}, "");
    const ok = try c.w.not(try c.w.extractValue(pair, &.{1}, ""), "");
    try guard(c, n, ok, "negate_overflow", &.{ try source(c, n), try descriptor(c, qt) }, &.{x});
    return result;
}

pub fn division(c: anytype, n: N, lhs: B.Value, rhs: B.Value, qt: QualType) Error!void {
    const ty = lhs.typeOfWip(c.w);
    var ok = try c.w.icmp(.ne, rhs, try c.b.intValue(ty, 0), "");
    if (qt.signedness(c.tree.comp) == .signed) {
        const bits = ty.scalarBits(c.b);
        if (bits > 64) return c.fail(n, "unsupported wide C sanitizer operand", .{});
        const min = @as(u64, 1) << @intCast(bits - 1);
        const not_min = try c.w.icmp(.ne, lhs, try c.b.intValue(ty, min), "");
        const not_neg_one = try c.w.icmp(.ne, rhs, try c.b.intValue(ty, -1), "");
        ok = try c.w.bin(.@"and", ok, try c.w.bin(.@"or", not_min, not_neg_one, ""), "");
    }
    try guard(c, n, ok, "divrem_overflow", &.{ try source(c, n), try descriptor(c, qt) }, &.{ lhs, rhs });
}

pub fn shift(c: anytype, n: N, lhs: B.Value, rhs: B.Value, converted_rhs: B.Value, lhs_qt: QualType, rhs_qt: QualType, is_left: bool) Error!void {
    const lhs_ty = lhs.typeOfWip(c.w);
    const last_bit = lhs_ty.scalarBits(c.b) - 1;
    const exponent_ok = try c.w.icmp(.ule, rhs, try c.b.intValue(rhs.typeOfWip(c.w), last_bit), "");
    var ok = exponent_ok;
    if (is_left and lhs_qt.signedness(c.tree.comp) == .signed) {
        // Avoid an invalid LLVM shift even while testing an invalid C exponent.
        const bounded = try c.w.select(.normal, exponent_ok, converted_rhs, try c.b.intValue(lhs_ty, 0), "");
        const high = try c.w.bin(.sub, try c.b.intValue(lhs_ty, last_bit), bounded, "");
        const lost = try c.w.bin(.lshr, lhs, high, "");
        ok = try c.w.bin(.@"and", exponent_ok, try c.w.icmp(.eq, lost, try c.b.intValue(lhs_ty, 0), ""), "");
    }
    try guard(c, n, ok, "shift_out_of_bounds", &.{ try source(c, n), try descriptor(c, lhs_qt), try descriptor(c, rhs_qt) }, &.{ lhs, rhs });
}

pub fn booleanLoad(c: anytype, n: N, byte: B.Value, qt: QualType) Error!B.Value {
    const ok = try c.w.icmp(.ule, byte, try c.b.intValue(.i8, 1), "");
    try guard(c, n, ok, "load_invalid_value", &.{ try source(c, n), try descriptor(c, qt) }, &.{byte});
    return c.w.cast(.trunc, byte, .i1, "");
}

pub fn bounds(c: anytype, n: N, array_qt: QualType, index_qt: QualType, index: B.Value, one_past: bool) Error!void {
    const arr = array_qt.get(c.tree.comp, .array) orelse return;
    const word = try intptr(c);
    const len = switch (arr.len) {
        .fixed, .static => |len| try c.b.intValue(word, len),
        .variable => |expr| try @import("llvm_vla.zig").length(c, expr, false),
        else => return c.fail(n, "unsupported dynamically bounded C sanitizer access", .{}),
    };
    // Widen narrow indexes with the source signedness before comparing with
    // size_t, so negative signed indexes fail the unsigned bounds check.
    const bits = index.typeOfWip(c.w).scalarBits(c.b);
    const check_ty = if (bits > word.scalarBits(c.b)) index.typeOfWip(c.w) else word;
    const idx = try c.w.cast(if (index_qt.signedness(c.tree.comp) == .signed) .sext else .zext, index, check_ty, "");
    const ok = try c.w.icmp(if (one_past) .ule else .ult, idx, try c.w.cast(.zext, len, check_ty, ""), "");
    try guard(c, n, ok, "out_of_bounds", &.{ try source(c, n), try descriptor(c, array_qt), try descriptor(c, index_qt) }, &.{index});
}

pub fn vlaBound(c: anytype, n: N, qt: QualType, v: B.Value, sign: std.builtin.Signedness) Error!void {
    const ok = try c.w.icmp(if (sign == .signed) .sgt else .ne, v, try c.b.intValue(v.typeOfWip(c.w), 0), "");
    try guard(c, n, ok, "vla_bound_not_positive", &.{ try source(c, n), try descriptor(c, qt) }, &.{v});
}

pub const AccessKind = enum(u8) { load = 0, store = 1, member_access = 3 };

pub fn pointerAccess(c: anytype, n: N, qt: QualType, ptr: B.Value, kind: AccessKind) Error!void {
    const word = try intptr(c);
    const addr = try c.w.cast(.ptrtoint, ptr, word, "");
    const zero = try c.b.intValue(word, 0);
    var ok = try c.w.icmp(.ne, addr, zero, "");
    const alignment = qt.alignof(c.tree.comp);
    if (alignment > 1) {
        const low = try c.w.bin(.@"and", addr, try c.b.intValue(word, alignment - 1), "");
        ok = try c.w.bin(.@"and", ok, try c.w.icmp(.eq, low, zero, ""), "");
    }
    try guard(c, n, ok, "type_mismatch_v1", &.{
        try source(c, n), try descriptor(c, qt), try c.b.intConst(.i8, @ctz(alignment)), try c.b.intConst(.i8, @backingInt(kind)),
    }, &.{addr});
}

pub fn pointerOffset(c: anytype, n: N, ptr: B.Value, idx: B.Value, stride: B.Value, subtract: bool, signedness: std.builtin.Signedness) Error!void {
    const word = try intptr(c);
    const zero = try c.b.intValue(word, 0);
    const displacement = if (subtract) try c.w.neg(idx, "") else idx;
    const pair = try c.w.callIntrinsic(.normal, .none, .@"smul.with.overflow", &.{word}, &.{ displacement, stride }, "");
    const offset = try c.w.extractValue(pair, &.{0}, "");
    const ok_product = try c.w.not(try c.w.extractValue(pair, &.{1}, ""), "");
    const base = try c.w.cast(.ptrtoint, ptr, word, "");
    const result = try c.w.bin(.add, base, offset, "");
    const nullness = try c.w.icmp(.eq, try c.w.icmp(.ne, base, zero, ""), try c.w.icmp(.ne, result, zero, ""), "");
    const ordered = if (signedness == .unsigned)
        try c.w.icmp(if (subtract) .ule else .uge, result, base, "")
    else
        try c.w.select(.normal, try c.w.icmp(.sge, offset, zero, ""), try c.w.icmp(.uge, result, base, ""), try c.w.icmp(.ult, result, base, ""), "");
    const ok = try c.w.bin(.@"and", nullness, try c.w.bin(.@"and", ok_product, ordered, ""), "");
    try guard(c, n, ok, "pointer_overflow", &.{try source(c, n)}, &.{ base, result });
}
