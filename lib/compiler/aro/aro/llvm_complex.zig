//! C complex values contain a real component followed by an imaginary
//! component of the same type. Keep their memory representation separate
//! from the SysV eightbyte carriers used at function boundaries.
const B = @import("std").zig.llvm.Builder;
const N = @import("Tree.zig").Node.Index;
const QT = @import("TypeStore.zig").QualType;
const Error = @import("Compilation.zig").Error;
const Float = @import("llvm_float.zig");
const Lanes = struct { real: B.Value, imag: B.Value };

pub fn componentPointer(c: anytype, n: N, qt: QT, ptr: B.Value, imaginary: bool) Error!B.Value {
    if (!imaginary) return ptr;
    _ = try c.ty(qt, n);
    return c.w.gep(.normal, .i8, ptr, &.{try c.b.intValue(.i64, qt.toReal(c.tree.comp).sizeof(c.tree.comp))}, "");
}

pub fn component(c: anytype, n: N, qt: QT, ptr: B.Value, imaginary: bool, access: B.MemoryAccessKind) Error!B.Value {
    const elem = qt.toReal(c.tree.comp);
    const ty = try c.ty(elem, n);
    const addr = try componentPointer(c, n, qt, ptr, imaginary);
    const align_bytes: B.Alignment = .fromByteUnits(elem.alignof(c.tree.comp));
    if (access == .@"volatile") {
        const bits = try c.w.load(access, try c.b.intType(ty.scalarBits(c.b)), addr, align_bytes, "");
        return c.w.cast(.bitcast, bits, ty, "");
    }
    return c.w.load(access, ty, addr, align_bytes, "");
}

pub fn read(c: anytype, n: N, qt: QT, ptr: B.Value, access: B.MemoryAccessKind) Error!Lanes {
    return .{
        .real = try component(c, n, qt, ptr, false, access),
        .imag = try component(c, n, qt, ptr, true, access),
    };
}

pub fn write(c: anytype, n: N, qt: QT, ptr: B.Value, lanes: Lanes, access: B.MemoryAccessKind) Error!void {
    const alignment: B.Alignment = .fromByteUnits(qt.toReal(c.tree.comp).alignof(c.tree.comp));
    const imag = try componentPointer(c, n, qt, ptr, true);
    const carrier = try c.b.intType(lanes.real.typeOfWip(c.w).scalarBits(c.b));
    _ = try c.w.store(access, if (access == .@"volatile") try c.w.cast(.bitcast, lanes.real, carrier, "") else lanes.real, ptr, alignment);
    _ = try c.w.store(access, if (access == .@"volatile") try c.w.cast(.bitcast, lanes.imag, carrier, "") else lanes.imag, imag, alignment);
}

pub fn make(c: anytype, n: N, qt: QT, lanes: Lanes) Error!B.Value {
    const ptr = try c.tempSlot(n, qt);
    try write(c, n, qt, ptr, lanes, .normal);
    return ptr;
}

pub fn truth(c: anytype, n: N, qt: QT, ptr: B.Value) Error!B.Value {
    const a = try read(c, n, qt, ptr, .normal);
    const zero = try c.b.zeroInitValue(a.real.typeOfWip(c.w));
    const real = try Float.compare(c, n, .une, a.real, zero);
    const imag = try Float.compare(c, n, .une, a.imag, zero);
    return c.w.bin(.@"or", real, imag, "");
}

pub fn converted(c: anytype, n: N, qt: QT, lanes: Lanes) Error!B.Value {
    const ty = try c.ty(qt.toReal(c.tree.comp), n);
    const src = lanes.real.typeOfWip(c.w);
    if (src == ty) return make(c, n, qt, lanes);
    const op: B.Function.Instruction.Tag = if (src.scalarBits(c.b) > ty.scalarBits(c.b)) .fptrunc else .fpext;
    return make(c, n, qt, .{
        .real = try Float.cast(c, n, op, lanes.real, ty),
        .imag = try Float.cast(c, n, op, lanes.imag, ty),
    });
}

/// Compiler-rt implements the complex product and quotient for exceptional
/// operands and extreme exponents. Match its x86-64 SysV return carriers.
pub fn runtime(c: anytype, n: N, qt: QT, a: Lanes, b: Lanes, divide: bool) Error!B.Value {
    const elem = a.real.typeOfWip(c.w);
    const name = switch (elem) {
        .float => if (divide) "__divsc3" else "__mulsc3",
        .double => if (divide) "__divdc3" else "__muldc3",
        .x86_fp80 => if (divide) "__divxc3" else "__mulxc3",
        else => return c.fail(n, "unsupported complex runtime precision", .{}),
    };
    const sym = try c.b.strtabString(name);
    const result_ty: B.Type = if (elem == .float) .double else try c.b.structType(.normal, &.{ elem, elem });
    const signature = try c.b.fnType(result_ty, &.{ elem, elem, elem, elem }, .normal);
    const function = if (c.b.getGlobal(sym)) |existing| blk: {
        if (existing.ptrConst(c.b).kind != .function or existing.typeOf(c.b) != signature)
            return c.fail(n, "conflicting declaration of complex runtime '{s}'", .{name});
        break :blk existing.toValue();
    } else (try c.b.addFunction(signature, sym, .default)).toValue(c.b);
    var attrs: B.FunctionAttributes.Wip = .{};
    defer attrs.deinit(c.b);
    if (c.options.strict_fp) try attrs.addFnAttr(.strictfp, c.b);
    const pair = try c.w.call(.normal, .ccc, try attrs.finish(c.b), signature, function, &.{ a.real, a.imag, b.real, b.imag }, "");
    if (elem == .float) {
        const slot = try c.tempSlot(n, qt);
        _ = try c.w.store(.normal, pair, slot, .fromByteUnits(qt.alignof(c.tree.comp)));
        return slot;
    }
    return make(c, n, qt, .{ .real = try c.w.extractValue(pair, &.{0}, ""), .imag = try c.w.extractValue(pair, &.{1}, "") });
}

/// C's complex product needs runtime recovery when both result components
/// are NaNs, for example when an infinite component was multiplied by zero.
pub fn product(c: anytype, n: N, qt: QT, a: Lanes, b: Lanes) Error!B.Value {
    const ac = try Float.binary(c, n, .fmul, a.real, b.real);
    const bd = try Float.binary(c, n, .fmul, a.imag, b.imag);
    const ad = try Float.binary(c, n, .fmul, a.real, b.imag);
    const bc = try Float.binary(c, n, .fmul, a.imag, b.real);
    const real = try Float.binary(c, n, .fsub, ac, bd);
    const imag = try Float.binary(c, n, .fadd, ad, bc);
    const result = try make(c, n, qt, .{ .real = real, .imag = imag });
    const check_imag = try c.w.block(1, "complex.check.imag");
    const recover = try c.w.block(1, "complex.recover");
    const done = try c.w.block(3, "complex.result");
    _ = try c.w.brCond(try Float.compare(c, n, .une, real, real), check_imag, done, .none);
    c.enter(check_imag);
    _ = try c.w.brCond(try Float.compare(c, n, .une, imag, imag), recover, done, .none);
    c.enter(recover);
    const fixed = try runtime(c, n, qt, a, b, false);
    try write(c, n, qt, result, try read(c, n, qt, fixed, .normal), .normal);
    _ = try c.w.br(done);
    c.enter(done);
    return result;
}
