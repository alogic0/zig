//! Scalar expressions in Aro's typed C tree. Address-producing expressions
//! stay separate from loads so array decay and compound assignments can share
//! the same lvalue without repeating its side effects.
const std = @import("std");
const B = std.zig.llvm.Builder;
const Float = @import("llvm_float.zig");
const Tree = @import("Tree.zig");
const N = Tree.Node.Index;

fn needsAddressCanary(c: anytype, n: N) Error!bool {
    return switch (n.get(c.tree)) {
        .decl_ref_expr => |ref| (try c.lookup(ref.decl)).unwrap() == .instruction,
        .paren_expr => |un| needsAddressCanary(c, un.operand),
        .member_access_expr => |field| needsAddressCanary(c, field.base),
        // These consume the pointer value, not the address of its stack slot.
        // Local arrays have already been checked when allocating their storage.
        .deref_expr, .member_access_ptr_expr, .array_access_expr, .string_literal_expr => false,
        else => true,
    };
}
const Error = @import("Compilation.zig").Error;
const QualType = @import("TypeStore.zig").QualType;
const Interner = @import("../backend.zig").Interner;
const Abi = @import("llvm_abi.zig");
const Complex = @import("llvm_complex.zig");
const Bits = @import("llvm_bit_fields.zig");
const Sanitize = @import("llvm_sanitize.zig");
const Vla = @import("llvm_vla.zig");
const Debug = @import("llvm_debug.zig");

fn signedness(qt: QualType, comp: *const @import("Compilation.zig")) std.builtin.Signedness {
    // Lower enum values according to the integer type chosen by the target.
    const repr = if (qt.get(comp, .@"enum")) |e| e.tag orelse qt else qt;
    return repr.signedness(comp);
}

pub fn address(c: anytype, n: N) Error!B.Value {
    return addressMode(c, n, false);
}

fn addressMode(c: anytype, n: N, allow_one_past: bool) Error!B.Value {
    const previous_location = c.w.debug_location;
    defer c.w.debug_location = previous_location;
    if (c.options.debug_lines) try Debug.location(c, n);
    switch (n.get(c.tree)) {
        .decl_ref_expr => |ref| {
            if (@import("llvm_asm.zig").registerName(c, ref.decl)) |reg|
                return c.fail(n, "unsupported use of register-bound C local {s} outside its GNU asm operand", .{reg});
            return c.lookup(ref.decl);
        },
        .member_access_expr, .member_access_ptr_expr => |a| return Abi.memberAddress(c, n, a, n.get(c.tree) == .member_access_ptr_expr),
        .real_expr, .imag_expr => |un| {
            const qt = un.operand.qt(c.tree);
            if (!qt.is(c.tree.comp, .complex)) return c.fail(n, "unsupported real-scalar component lvalue", .{});
            const storage = try address(c, un.operand);
            if (c.options.sanitize_undefined) switch (lvalueOrigin(c, un.operand).get(c.tree)) {
                .deref_expr, .array_access_expr => return c.fail(n, "unsupported sanitized access to an indirect complex component", .{}),
                else => {},
            };
            return Complex.componentPointer(c, n, qt, storage, n.get(c.tree) == .imag_expr);
        },
        .compound_literal_expr => |lit| return Abi.literal(c, n, lit),
        .paren_expr => |un| return addressMode(c, un.operand, allow_one_past),
        .deref_expr => |un| return value(c, un.operand),
        .compound_assign_dummy_expr => return c.compound_value orelse c.fail(n, "missing compound assignment target", .{}),
        .array_access_expr => |sub| {
            if (!sub.base.qt(c.tree).is(c.tree.comp, .pointer))
                return c.fail(n, "unsupported non-pointer array subscript", .{});
            const ptr = try value(c, sub.base);
            const index = try value(c, sub.index);
            const idx_qt = sub.index.qt(c.tree);
            const base = sub.base.get(c.tree);
            if (c.options.sanitize_undefined and base == .cast and base.cast.kind == .array_to_pointer)
                try Sanitize.bounds(c, n, base.cast.operand.qt(c.tree), idx_qt, index, allow_one_past);
            return ptrOffset(c, n, ptr, sub.qt, index, idx_qt, false);
        },
        .string_literal_expr => return (try @import("llvm_globals.zig").stringAddress(c, n)).toValue(),
        else => |tag| return c.fail(n, "unsupported C lvalue '{s}'", .{@tagName(tag)}),
    }
}

fn volatileAccess(qt: QualType, c: anytype) B.MemoryAccessKind {
    var current = qt;
    while (true) {
        if (current.@"volatile") return .@"volatile";
        switch (current.type(c.tree.comp)) {
            .typeof => |t| current = t.base,
            .typedef => |t| current = t.base,
            else => return .normal,
        }
    }
}

fn lvalueOrigin(c: anytype, n: N) N {
    var base = n;
    while (true) switch (base.get(c.tree)) {
        .paren_expr, .compound_assign_dummy_expr => |un| base = un.operand,
        else => return base,
    };
}

fn lvalueType(c: anytype, origin: N) QualType {
    // Aro stores an unqualified type on a *p expression. Accessing its
    // storage must still honor the pointed-to qualifiers, including volatile.
    return switch (origin.get(c.tree)) {
        .deref_expr => |un| un.operand.qt(c.tree).childType(c.tree.comp),
        .real_expr, .imag_expr => |un| lvalueType(c, lvalueOrigin(c, un.operand)).qualifiedReal(c.tree.comp),
        else => origin.qt(c.tree),
    };
}

pub fn load(c: anytype, n: N, ptr: B.Value) Error!B.Value {
    const origin = lvalueOrigin(c, n);
    const qt = lvalueType(c, origin);
    if (qt.is(c.tree.comp, .atomic)) return c.fail(n, "unsupported atomic C load", .{});
    const access = volatileAccess(qt, c);
    if (try Bits.fromNode(c, origin)) |loc| return Bits.load(c, loc, n, ptr, access);
    if (c.options.sanitize_undefined) {
        try checkAccess(c, origin, qt, ptr, access, false);
        if (qt.is(c.tree.comp, .bool)) {
            const byte = try c.w.load(access, .i8, ptr, .fromByteUnits(1), "");
            return Sanitize.booleanLoad(c, n, byte, qt);
        }
    }
    if (access == .@"volatile" and (origin.get(c.tree) == .imag_expr or origin.get(c.tree) == .real_expr) and qt.is(c.tree.comp, .float))
        return Complex.component(c, n, qt, ptr, false, access);
    if (qt.is(c.tree.comp, .complex))
        return Complex.make(c, n, qt, try Complex.read(c, n, qt, ptr, access));
    if (Abi.storedAggregate(qt, c.tree.comp)) return Abi.spill(c, n, qt, ptr);
    return c.w.load(access, try c.ty(qt, n), ptr, .fromByteUnits(qt.alignof(c.tree.comp)), "");
}

pub fn store(c: anytype, n: N, ptr: B.Value, val: B.Value) Error!void {
    const origin = lvalueOrigin(c, n);
    _ = try storeValue(c, origin, ptr, val);
}

fn storeValue(c: anytype, origin: N, ptr: B.Value, val: B.Value) Error!B.Value {
    const qt = lvalueType(c, origin);
    if (qt.is(c.tree.comp, .atomic)) return c.fail(origin, "unsupported atomic C store", .{});
    const access = volatileAccess(qt, c);
    if (try Bits.fromNode(c, origin)) |loc| return Bits.store(c, loc, origin, ptr, val, access);
    if (c.options.sanitize_undefined) try checkAccess(c, origin, qt, ptr, access, true);
    if (access == .@"volatile" and (origin.get(c.tree) == .imag_expr or origin.get(c.tree) == .real_expr) and qt.is(c.tree.comp, .float)) {
        const scalar_ty = try c.ty(qt, origin);
        const bits = try c.w.cast(.bitcast, val, try c.b.intType(scalar_ty.scalarBits(c.b)), "");
        _ = try c.w.store(access, bits, ptr, .fromByteUnits(qt.alignof(c.tree.comp)));
        return val;
    }
    if (qt.is(c.tree.comp, .complex)) {
        try Complex.write(c, origin, qt, ptr, try Complex.read(c, origin, qt, val, .normal), access);
        return val;
    }
    if (qt.getRecord(c.tree.comp) != null) {
        try Abi.copy(c, origin, qt, ptr, val);
        return val;
    }
    // C _Bool occupies one byte in an object even though expression values
    // use i1. Materialize the canonical 0/1 representation on each write.
    const stored = if (qt.is(c.tree.comp, .bool)) try c.w.cast(.zext, val, .i8, "") else val;
    _ = try c.w.store(access, stored, ptr, .fromByteUnits(qt.alignof(c.tree.comp)));
    return val;
}

fn checkAccess(c: anytype, n: N, qt: QualType, ptr: B.Value, access: B.MemoryAccessKind, is_store: bool) Error!void {
    if (access == .@"volatile") return;
    switch (n.get(c.tree)) {
        .array_access_expr, .deref_expr => try Sanitize.pointerAccess(c, n, qt, ptr, if (is_store) .store else .load),
        else => {},
    }
}

pub fn intCast(c: anytype, val: B.Value, dest: B.Type, sign: std.builtin.Signedness) Error!B.Value {
    const src = val.typeOfWip(c.w);
    if (src == dest) return val;
    // A C narrowing conversion can discard significant bits. LLVM's
    // trunc nuw/nsw flags would incorrectly produce poison for such values.
    const tag: B.Function.Instruction.Tag = if (src.scalarBits(c.b) > dest.scalarBits(c.b))
        .trunc
    else if (sign == .signed) .sext else .zext;
    return c.w.cast(tag, val, dest, "");
}

fn ptrOffset(c: anytype, n: N, ptr: B.Value, elem: QualType, index: B.Value, idx_qt: QualType, subtract: bool) Error!B.Value {
    if (!idx_qt.isRealInt(c.tree.comp)) return c.fail(n, "non-integer pointer index", .{});
    const idx = try intCast(c, index, try c.b.intType(c.tree.comp.target.ptrBitWidth()), signedness(idx_qt, c.tree.comp));
    // GNU permits arithmetic on void and function pointers with byte stride.
    const byte_stride = elem.is(c.tree.comp, .void) or elem.is(c.tree.comp, .func);
    const dynamic_stride = Vla.dynamicArray(elem, c.tree.comp);
    const elem_ty: B.Type = if (byte_stride or dynamic_stride) .i8 else try c.ty(elem, n);
    const stride = if (dynamic_stride) try Vla.size(c, elem, n) else .none;
    if (c.options.sanitize_undefined) {
        if (idx_qt.bitSizeof(c.tree.comp) > c.tree.comp.target.ptrBitWidth())
            return c.fail(n, "unsupported sanitized wide pointer index", .{});
        try Sanitize.pointerOffset(c, n, ptr, idx, if (dynamic_stride) stride else try c.b.intValue(idx.typeOfWip(c.w), if (byte_stride) 1 else elem.sizeof(c.tree.comp)), subtract, signedness(idx_qt, c.tree.comp));
    }
    const offset = if (subtract) try c.w.neg(idx, "") else idx;
    return c.w.gep(.normal, elem_ty, ptr, &.{if (dynamic_stride) try c.w.bin(.mul, offset, stride, "") else offset}, "");
}

pub fn truth(c: anytype, n: N) Error!B.Value {
    const val = try value(c, n);
    if (n.qt(c.tree).is(c.tree.comp, .complex)) return Complex.truth(c, n, n.qt(c.tree), val);
    if (val == .none) return c.fail(n, "void value in C condition", .{});
    const ty = val.typeOfWip(c.w);
    if (ty == .i1) return val;
    const zero = try c.b.zeroInitValue(ty);
    if (ty.isInteger(c.b) or ty.isPointer(c.b)) return c.w.icmp(.ne, val, zero, "");
    if (ty.isFloatingPoint()) return Float.compare(c, n, .une, val, zero);
    return c.fail(n, "unsupported C condition type", .{});
}

fn fixedQueryType(qt: QualType, comp: *const @import("Compilation.zig")) bool {
    return switch (qt.base(comp).type) {
        .bool, .int, .bit_int, .float, .complex, .@"enum" => qt.sizeofOrNull(comp) != null,
        .pointer => |p| p.child.is(comp, .void) or fixedQueryType(p.child, comp),
        .array => |a| switch (a.len) {
            .fixed, .static => fixedQueryType(a.elem, comp),
            else => false,
        },
        else => false,
    };
}

/// Only omit a condition when its computation is a side-effect-free integer
/// constant expression. A fixed sizeof operand is unevaluated; a VLA bound
/// can execute code. Leave all other condition and control-flow lowering intact.
fn constantCondition(tree: *const Tree, n: N) bool {
    return switch (n.get(tree)) {
        .int_literal, .char_literal, .bool_literal, .enumeration_ref => true,
        .sizeof_expr, .alignof_expr => |t| fixedQueryType(t.operand_qt, tree.comp),
        .paren_expr, .plus_expr, .negate_expr, .bit_not_expr, .bool_not_expr => |u| constantCondition(tree, u.operand),
        .cast => |cast| switch (cast.kind) {
            .no_op, .int_cast, .int_to_bool, .bool_to_int => constantCondition(tree, cast.operand),
            else => false,
        },
        .equal_expr,
        .not_equal_expr,
        .less_than_expr,
        .less_than_equal_expr,
        .greater_than_expr,
        .greater_than_equal_expr,
        .bool_or_expr,
        .bool_and_expr,
        .bit_and_expr,
        .bit_or_expr,
        .bit_xor_expr,
        => |b| constantCondition(tree, b.lhs) and constantCondition(tree, b.rhs),
        else => false,
    };
}

fn conditional(c: anytype, n: N, cond: N, yes_expr: ?N, no_expr: ?N) Error!B.Value {
    const expr_qt = n.qt(c.tree);
    if (Vla.needsConditionalBound(c, expr_qt)) return c.fail(n, "unsupported branch-dependent C variable array extent", .{});
    if (yes_expr != null and no_expr != null and constantCondition(c.tree, cond)) {
        if (c.tree.value_map.get(cond)) |v| if (v.is(.int, c.tree.comp))
            return value(c, if (v.toBool(c.tree.comp)) yes_expr.? else no_expr.?);
    }
    const ty = if (Abi.storedAggregate(expr_qt, c.tree.comp)) try c.b.ptrType(.default) else try c.ty(expr_qt, n);
    const yes = try c.w.block(0, "cond.true");
    const no = try c.w.block(0, "cond.false");
    const end = try c.w.block(2, "cond.end");
    try c.condition(cond, yes, no);
    c.enter(yes);
    const lhs = if (yes_expr) |expr| try value(c, expr) else try c.b.intValue(ty, 1);
    const yes_from = c.w.cursor.block;
    _ = try c.w.br(end);
    c.enter(no);
    const rhs = if (no_expr) |expr| try value(c, expr) else try c.b.intValue(ty, 0);
    const no_from = c.w.cursor.block;
    _ = try c.w.br(end);
    c.enter(end);
    if (ty == .void) return .none;
    const phi = try c.w.phi(ty, "");
    phi.finish(&.{ lhs, rhs }, &.{ yes_from, no_from }, c.w);
    return phi.toValue();
}

fn literal(c: anytype, n: N) Error!B.Value {
    const val = c.tree.value_map.get(n) orelse return c.fail(n, "unsupported nonconstant C literal or type query", .{});
    const ty = try c.ty(n.qt(c.tree), n);
    const key = c.tree.comp.interner.get(val.ref());
    if (ty.isInteger(c.b) and key == .int) {
        var space: Interner.Tag.Int.BigIntSpace = undefined;
        return c.b.bigIntValue(ty, key.toBigInt(&space));
    }
    // Aro also interns exact floating zero and one as integer constants.
    if (key == .float or key == .int) switch (ty) {
        .float => return c.b.floatValue(val.toFloat(f32, c.tree.comp)),
        .double => return c.b.doubleValue(val.toFloat(f64, c.tree.comp)),
        .x86_fp80 => return c.b.x86_fp80Value(val.toFloat(f80, c.tree.comp)),
        else => {},
    };
    return c.fail(n, "unsupported C literal representation", .{});
}

fn arith(c: anytype, n: N, bin: Tree.Node.Binary) Error!B.Value {
    const comp = c.tree.comp;
    const tag = std.meta.activeTag(n.get(c.tree));
    const lhs_qt = bin.lhs.qt(c.tree);
    const rhs_qt = bin.rhs.qt(c.tree);
    if (lhs_qt.is(comp, .complex) or rhs_qt.is(comp, .complex)) return complexBinary(c, n, bin);
    if (tag == .add_expr or tag == .sub_expr) {
        if (lhs_qt.get(comp, .pointer)) |ptr| {
            if (rhs_qt.is(comp, .pointer)) {
                if (tag != .sub_expr) return c.fail(n, "invalid addition of two C pointers", .{});
                const ty = try c.ty(bin.qt, n);
                const a = try c.w.cast(.ptrtoint, try value(c, bin.lhs), ty, "");
                const b = try c.w.cast(.ptrtoint, try value(c, bin.rhs), ty, "");
                const bytes = try c.w.bin(.sub, a, b, "");
                if (Vla.dynamicArray(ptr.child, comp)) return c.w.bin(.sdiv, bytes, try Vla.size(c, ptr.child, n), "");
                const size = if (ptr.child.is(comp, .void) or ptr.child.is(comp, .func)) 1 else ptr.child.sizeofOrNull(c.tree.comp) orelse return c.fail(n, "pointer subtraction requires a complete C object type", .{});
                if (size == 0) return c.fail(n, "unsupported subtraction of zero-stride pointers", .{});
                if (size == 1) return bytes;
                return c.w.bin(.sdiv, bytes, try c.b.intValue(ty, size), "");
            }
            return ptrOffset(c, n, try value(c, bin.lhs), ptr.child, try value(c, bin.rhs), rhs_qt, tag == .sub_expr);
        }
        if (tag == .add_expr) if (rhs_qt.get(comp, .pointer)) |ptr|
            return ptrOffset(c, n, try value(c, bin.rhs), ptr.child, try value(c, bin.lhs), lhs_qt, false);
    }
    const lhs = try value(c, bin.lhs);
    var rhs = try value(c, bin.rhs);
    const lhs_ty = lhs.typeOfWip(c.w);
    const result_ty = try c.ty(bin.qt, n);
    if (lhs_ty.isFloatingPoint()) {
        const cmp: B.FloatCondition = switch (tag) {
            .equal_expr => .oeq,
            .not_equal_expr => .une,
            .less_than_expr => .olt,
            .less_than_equal_expr => .ole,
            .greater_than_expr => .ogt,
            .greater_than_equal_expr => .oge,
            else => {
                const op: B.Function.Instruction.Tag = switch (tag) {
                    .add_expr => .fadd,
                    .sub_expr => .fsub,
                    .mul_expr => .fmul,
                    .div_expr => .fdiv,
                    else => return c.fail(n, "unsupported floating-point operation '{s}'", .{@tagName(tag)}),
                };
                return Float.binary(c, n, op, lhs, rhs);
            },
        };
        return intCast(c, try Float.compare(c, n, cmp, lhs, rhs), result_ty, .unsigned);
    }
    const is_ptr = lhs_ty.isPointer(c.b);
    if (!is_ptr and !lhs_ty.isInteger(c.b)) return c.fail(n, "unsupported operands in '{s}'", .{@tagName(tag)});
    const signed = !is_ptr and signedness(lhs_qt, comp) == .signed;
    const cmp: B.IntegerCondition = switch (tag) {
        .equal_expr => .eq,
        .not_equal_expr => .ne,
        .less_than_expr => if (signed) .slt else .ult,
        .less_than_equal_expr => if (signed) .sle else .ule,
        .greater_than_expr => if (signed) .sgt else .ugt,
        .greater_than_equal_expr => if (signed) .sge else .uge,
        else => {
            if (is_ptr) return c.fail(n, "unsupported pointer operation '{s}'", .{@tagName(tag)});
            const op: B.Function.Instruction.Tag = switch (tag) {
                .add_expr => .add,
                .sub_expr => .sub,
                .mul_expr => .mul,
                .div_expr => if (signed) .sdiv else .udiv,
                .mod_expr => if (signed) .srem else .urem,
                .shl_expr => .shl,
                .shr_expr => if (signed) .ashr else .lshr,
                .bit_and_expr => .@"and",
                .bit_or_expr => .@"or",
                .bit_xor_expr => .xor,
                else => unreachable,
            };
            const original_rhs = rhs;
            if (tag == .shl_expr or tag == .shr_expr)
                rhs = try intCast(c, rhs, lhs_ty, signedness(rhs_qt, comp));
            if (c.options.sanitize_undefined) switch (op) {
                .add, .sub, .mul => if (signed) return Sanitize.arithmetic(c, n, op, lhs, rhs, bin.qt),
                .sdiv, .udiv, .srem, .urem => try Sanitize.division(c, n, lhs, rhs, lhs_qt),
                .ashr, .lshr, .shl => try Sanitize.shift(c, n, lhs, original_rhs, rhs, lhs_qt, rhs_qt, op == .shl),
                else => {},
            };
            return c.w.bin(op, lhs, rhs, "");
        },
    };
    return intCast(c, try c.w.icmp(cmp, lhs, rhs, ""), result_ty, .unsigned);
}

fn callExpr(c: anytype, n: N, call: Tree.Node.Call) Error!B.Value {
    const comp = c.tree.comp;
    const callable = call.callee.qt(c.tree);
    const fn_qt = if (callable.get(comp, .pointer)) |ptr| ptr.child else callable;
    const func = fn_qt.get(comp, .func) orelse return c.fail(n, "unsupported C callee", .{});
    return Abi.call(c, n, call, func);
}

fn increment(c: anytype, n: N, un: Tree.Node.Unary, decrement: bool, post: bool) Error!B.Value {
    const ptr = try address(c, un.operand);
    const old = try load(c, un.operand, ptr);
    const ty = old.typeOfWip(c.w);
    const op: B.Function.Instruction.Tag = if (decrement) .sub else .add;
    const result = result: {
        if (un.qt.get(c.tree.comp, .pointer)) |p|
            break :result try ptrOffset(c, n, old, p.child, try c.b.intValue(.i32, 1), .int, decrement);
        if (ty.isFloatingPoint()) {
            const one = try c.b.fpValue(ty, 1.0);
            break :result try Float.binary(c, n, if (decrement) .fsub else .fadd, old, one);
        }
        if (!ty.isInteger(c.b)) return c.fail(n, "unsupported C increment or decrement", .{});
        if (un.qt.is(c.tree.comp, .bool)) {
            if (decrement) break :result try c.w.not(old, "");
            break :result try c.b.intValue(ty, 1);
        }
        const one = try c.b.intValue(ty, 1);
        // A narrower integer promotes to int before the operation, so a
        // narrowing conversion after ++ is not signed arithmetic overflow.
        if (c.options.sanitize_undefined and signedness(un.qt, c.tree.comp) == .signed and
            un.qt.bitSizeof(c.tree.comp) >= QualType.int.bitSizeof(c.tree.comp))
            break :result try Sanitize.arithmetic(c, n, op, old, one, un.qt);
        break :result try c.w.bin(op, old, one, "");
    };
    const stored = try storeValue(c, lvalueOrigin(c, un.operand), ptr, result);
    return if (post) old else stored;
}

pub fn value(c: anytype, n: N) Error!B.Value {
    const previous_location = c.w.debug_location;
    defer c.w.debug_location = previous_location;
    if (c.options.debug_lines) try Debug.location(c, n);
    const node = n.get(c.tree);
    switch (node) {
        .int_literal,
        .char_literal,
        .bool_literal,
        .float_literal,
        .enumeration_ref,
        .alignof_expr,
        .builtin_types_compatible_p,
        => return literal(c, n),
        .sizeof_expr => |query| {
            if (!Vla.dynamicArray(query.operand_qt, c.tree.comp)) return literal(c, n);
            if (query.expr) |expr| _ = try value(c, expr);
            return Vla.size(c, query.operand_qt, n);
        },
        .paren_expr, .plus_expr => |un| return value(c, un.operand),
        .imaginary_literal => |un| {
            const v = try value(c, un.operand);
            if (!v.typeOfWip(c.w).isFloatingPoint()) return c.fail(n, "unsupported complex integer literal", .{});
            return Complex.make(c, n, un.qt, .{ .real = try c.b.zeroInitValue(v.typeOfWip(c.w)), .imag = v });
        },
        .real_expr, .imag_expr => |un| {
            const qt = un.operand.qt(c.tree);
            if (c.tree.isLval(n)) return load(c, n, try address(c, n));
            const v = try value(c, un.operand);
            if (qt.is(c.tree.comp, .complex)) return Complex.component(c, n, qt, v, node == .imag_expr, .normal);
            return if (node == .imag_expr) c.b.zeroInitValue(v.typeOfWip(c.w)) else v;
        },
        .string_literal_expr => return address(c, n),
        .builtin_call_expr => |b| {
            const name = c.tree.tokSlice(b.builtin_tok);
            if (std.mem.eql(u8, name, "__builtin_expect")) {
                if (b.args.len != 2 or !constantCondition(c.tree, b.args[1]))
                    return c.fail(n, "__builtin_expect requires a constant expectation on the direct C route", .{});
                // The expectation is a prediction hint. The returned value
                // is its first argument, evaluated exactly once.
                return value(c, b.args[0]);
            }
            if (std.mem.eql(u8, name, "__builtin_inf") or std.mem.eql(u8, name, "__builtin_inff") or
                std.mem.eql(u8, name, "__builtin_nan") or std.mem.eql(u8, name, "__builtin_nanf") or
                std.mem.eql(u8, name, "__builtin_offsetof") or std.mem.eql(u8, name, "__builtin_bitoffsetof"))
                return literal(c, n);
            return Abi.builtin(c, n, b);
        },
        .decl_ref_expr, .deref_expr, .member_access_expr, .member_access_ptr_expr, .compound_literal_expr, .array_access_expr, .compound_assign_dummy_expr => {
            const qt = n.qt(c.tree);
            const ptr = try address(c, n);
            if (qt.is(c.tree.comp, .array) or qt.is(c.tree.comp, .func)) return ptr;
            return load(c, n, ptr);
        },
        .addr_of_expr => |un| {
            const ptr = try addressMode(c, un.operand, true);
            if (c.options.stack_protector_strong and try needsAddressCanary(c, un.operand))
                try c.requireStackGuard(n, "an address-taken automatic object");
            return ptr;
        },
        .cast => |cast| {
            const operand = cast.operand;
            const source = operand.qt(c.tree);
            if (!cast.implicit) _ = try Vla.captureType(c, cast.qt);
            switch (cast.kind) {
                .lval_to_rval => return load(c, operand, try address(c, operand)),
                .function_to_pointer, .array_to_pointer => return address(c, operand),
                .no_op => return value(c, operand),
                .to_void => {
                    _ = try value(c, operand);
                    return .none;
                },
                .int_to_bool, .pointer_to_bool, .float_to_bool => return intCast(c, try truth(c, operand), try c.ty(cast.qt, n), .unsigned),
                .null_to_pointer => {
                    _ = try value(c, operand);
                    return c.b.nullValue(try c.ty(cast.qt, n));
                },
                .int_cast, .bool_to_int => return intCast(c, try value(c, operand), try c.ty(cast.qt, n), signedness(source, c.tree.comp)),
                .bool_to_pointer, .int_to_pointer => {
                    const word = try c.b.intType(c.tree.comp.target.ptrBitWidth());
                    // On SysV x86-64 a negative C int converts to a
                    // sign-extended address. LLVM inttoptr by itself would
                    // zero-extend a narrow operand.
                    const bits = try intCast(c, try value(c, operand), word, signedness(source, c.tree.comp));
                    return c.w.cast(.inttoptr, bits, try c.ty(cast.qt, n), "");
                },
                .pointer_to_int => {
                    const word = try c.b.intType(c.tree.comp.target.ptrBitWidth());
                    const bits = try c.w.cast(.ptrtoint, try value(c, operand), word, "");
                    return intCast(c, bits, try c.ty(cast.qt, n), .unsigned);
                },
                .bitcast => {
                    const v = try value(c, operand);
                    const ty = try c.ty(cast.qt, n);
                    if (v.typeOfWip(c.w) != ty) return c.fail(n, "unsupported C bitcast", .{});
                    return v;
                },
                .float_cast => {
                    const v = try value(c, operand);
                    const src = v.typeOfWip(c.w);
                    const dest = try c.ty(cast.qt, n);
                    if (src == dest) return v;
                    return Float.cast(c, n, if (src.scalarBits(c.b) > dest.scalarBits(c.b)) .fptrunc else .fpext, v, dest);
                },
                .int_to_float, .bool_to_float => return Float.cast(c, n, if (signedness(source, c.tree.comp) == .signed) .sitofp else .uitofp, try value(c, operand), try c.ty(cast.qt, n)),
                .complex_float_to_real => {
                    const real = try Complex.component(c, n, source, try value(c, operand), false, .normal);
                    return c.w.conv(.unneeded, real, try c.ty(cast.qt, n), "");
                },
                .real_to_complex_float => {
                    const real = try value(c, operand);
                    return Complex.make(c, n, cast.qt, .{ .real = real, .imag = try c.b.zeroInitValue(real.typeOfWip(c.w)) });
                },
                .complex_float_cast => return Complex.converted(c, n, cast.qt, try Complex.read(c, n, source, try value(c, operand), .normal)),
                .float_to_int => {
                    const v = try value(c, operand);
                    if (c.options.sanitize_undefined) try Sanitize.floatToInteger(c, n, v, source, cast.qt);
                    return Float.cast(c, n, if (signedness(cast.qt, c.tree.comp) == .signed) .fptosi else .fptoui, v, try c.ty(cast.qt, n));
                },
                else => return c.fail(n, "unsupported C cast '{s}'", .{@tagName(cast.kind)}),
            }
        },
        .comma_expr => |bin| {
            _ = try value(c, bin.lhs);
            return value(c, bin.rhs);
        },
        .cond_expr => |cond| return conditional(c, n, cond.cond, cond.then_expr, cond.else_expr),
        .bool_or_expr, .bool_and_expr => return conditional(c, n, n, null, null),
        .add_expr,
        .sub_expr,
        .mul_expr,
        .div_expr,
        .mod_expr,
        .shl_expr,
        .shr_expr,
        .bit_and_expr,
        .bit_or_expr,
        .bit_xor_expr,
        .equal_expr,
        .not_equal_expr,
        .greater_than_expr,
        .greater_than_equal_expr,
        .less_than_expr,
        .less_than_equal_expr,
        => |bin| return arith(c, n, bin),
        .assign_expr,
        .mul_assign_expr,
        .div_assign_expr,
        .mod_assign_expr,
        .add_assign_expr,
        .sub_assign_expr,
        .shl_assign_expr,
        .shr_assign_expr,
        .bit_and_assign_expr,
        .bit_or_assign_expr,
        .bit_xor_assign_expr,
        => |bin| {
            const ptr = try address(c, bin.lhs);
            const prev = c.compound_value;
            defer c.compound_value = prev;
            if (node != .assign_expr) c.compound_value = ptr;
            const v = try value(c, bin.rhs);
            return storeValue(c, lvalueOrigin(c, bin.lhs), ptr, v);
        },
        .bool_not_expr => |un| return intCast(c, try c.w.not(try truth(c, un.operand), ""), try c.ty(un.qt, n), .unsigned),
        .negate_expr => |un| {
            const val = try value(c, un.operand);
            if (un.qt.is(c.tree.comp, .complex)) {
                const lanes = try Complex.read(c, n, un.qt, val, .normal);
                return Complex.make(c, n, un.qt, .{ .real = try c.w.un(.fneg, lanes.real, ""), .imag = try c.w.un(.fneg, lanes.imag, "") });
            }
            if (val.typeOfWip(c.w).isFloatingPoint()) return c.w.un(.fneg, val, "");
            if (c.options.sanitize_undefined and signedness(un.qt, c.tree.comp) == .signed)
                return Sanitize.negation(c, n, val, un.qt);
            return c.w.neg(val, "");
        },
        .bit_not_expr => |un| {
            if (un.qt.is(c.tree.comp, .complex)) {
                const lanes = try Complex.read(c, n, un.qt, try value(c, un.operand), .normal);
                return Complex.make(c, n, un.qt, .{ .real = lanes.real, .imag = try c.w.un(.fneg, lanes.imag, "") });
            }
            return c.w.not(try value(c, un.operand), "");
        },
        .pre_inc_expr => |un| return increment(c, n, un, false, false),
        .post_inc_expr => |un| return increment(c, n, un, false, true),
        .pre_dec_expr => |un| return increment(c, n, un, true, false),
        .post_dec_expr => |un| return increment(c, n, un, true, true),
        .call_expr => |call| return callExpr(c, n, call),
        else => return c.fail(n, "unsupported C expression '{s}'", .{@tagName(node)}),
    }
}

/// Aro inserts a real-to-complex conversion during usual arithmetic conversions.
/// Keep the operand's original domain: adding a synthesized +0.0 to an
/// imaginary component can change the sign of a zero.
fn promotedReal(c: anytype, n: N) bool {
    const node = n.get(c.tree);
    return node == .cast and node.cast.implicit and node.cast.kind == .real_to_complex_float;
}

fn complexBinary(c: anytype, n: N, bin: Tree.Node.Binary) Error!B.Value {
    const tag = std.meta.activeTag(n.get(c.tree));
    const lhs_qt = bin.lhs.qt(c.tree);
    const rhs_qt = bin.rhs.qt(c.tree);
    if (!lhs_qt.is(c.tree.comp, .complex) or !rhs_qt.is(c.tree.comp, .complex))
        return c.fail(n, "unsupported C complex operand conversion", .{});
    const a = try Complex.read(c, n, lhs_qt, try value(c, bin.lhs), .normal);
    const b = try Complex.read(c, n, rhs_qt, try value(c, bin.rhs), .normal);
    const lhs_real = promotedReal(c, bin.lhs);
    const rhs_real = promotedReal(c, bin.rhs);
    switch (tag) {
        .equal_expr, .not_equal_expr => {
            const equal = tag == .equal_expr;
            const pred: B.FloatCondition = if (equal) .oeq else .une;
            const real = try Float.compare(c, n, pred, a.real, b.real);
            const imag = try Float.compare(c, n, pred, a.imag, b.imag);
            return intCast(c, try c.w.bin(if (equal) .@"and" else .@"or", real, imag, ""), try c.ty(bin.qt, n), .unsigned);
        },
        .add_expr, .sub_expr => {
            const op: B.Function.Instruction.Tag = if (tag == .add_expr) .fadd else .fsub;
            const imag = if (rhs_real) a.imag else if (lhs_real)
                (if (tag == .add_expr) b.imag else try c.w.un(.fneg, b.imag, ""))
            else
                try Float.binary(c, n, op, a.imag, b.imag);
            return Complex.make(c, n, bin.qt, .{ .real = try Float.binary(c, n, op, a.real, b.real), .imag = imag });
        },
        .mul_expr => if (!lhs_real and !rhs_real) return Complex.product(c, n, bin.qt, a, b) else {
            const imag = if (lhs_real) try Float.binary(c, n, .fmul, a.real, b.imag) else try Float.binary(c, n, .fmul, a.imag, b.real);
            return Complex.make(c, n, bin.qt, .{ .real = try Float.binary(c, n, .fmul, a.real, b.real), .imag = imag });
        },
        .div_expr => if (!rhs_real) return Complex.runtime(c, n, bin.qt, a, b, true) else {
            return Complex.make(c, n, bin.qt, .{ .real = try Float.binary(c, n, .fdiv, a.real, b.real), .imag = try Float.binary(c, n, .fdiv, a.imag, b.real) });
        },
        else => {},
    }
    return c.fail(n, "unsupported C complex operation '{s}'", .{@tagName(tag)});
}
