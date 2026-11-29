//! x86-64 System V C record layout and call lowering. A record expression is
//! represented by the address of its bytes. Only the boundary representation
//! splits small records into integer and SSE eightbytes.
const std = @import("std");
const B = std.zig.llvm.Builder;
const Tree = @import("Tree.zig");
const N = Tree.Node.Index;
const TS = @import("TypeStore.zig");
const QT = TS.QualType;
const Func = TS.Type.Func;
const Error = @import("Compilation.zig").Error;
const Expr = @import("llvm_expr.zig");
const Sanitize = @import("llvm_sanitize.zig");
const Bits = @import("llvm_bit_fields.zig");

pub fn recordType(c: anytype, qt: QT, n: N) Error!B.Type {
    const comp = c.tree.comp;
    const r = qt.getRecord(comp).?;
    const layout = r.layout orelse return c.fail(n, "incomplete C record layout", .{});
    if (layout.size_bits == 0) return c.fail(n, "unsupported empty C record", .{});
    if (qt.is(comp, .@"union")) {
        var carrier: QT = .invalid;
        var alignment: u64 = 0;
        var carrier_size: u64 = 0;
        var max_size: u64 = 0;
        for (r.fields) |f| {
            if (f.bit_width.unpack()) |width| {
                if (f.name_tok == 0) continue;
                if (!f.qt.isRealInt(comp) or width == 0 or width > 64)
                    return c.fail(n, "unsupported C union bit-field type or width", .{});
            }
            if (f.layout.offset_bits != 0) return c.fail(n, "unsupported C union member offset", .{});
            const size = f.qt.sizeofOrNull(comp) orelse return c.fail(n, "incomplete C union member", .{});
            const member_align = f.qt.alignof(comp);
            if (member_align > alignment or (member_align == alignment and size > carrier_size)) {
                carrier = f.qt;
                carrier_size = size;
                alignment = member_align;
            }
            max_size = @max(max_size, size);
        }
        const size = layout.size_bits / 8;
        if (alignment == 0 or alignment != qt.alignof(comp) or std.mem.alignForward(u64, max_size, alignment) != size)
            return c.fail(n, "unsupported packed or over-aligned C union", .{});
        // One naturally aligned member and trailing bytes give the union its
        // exact size/stride when it is nested in another record or an array.
        const head = if (carrier.is(comp, .bool)) .i8 else try c.ty(carrier, n);
        if (carrier_size == size) return c.b.structType(.normal, &.{head});
        return c.b.structType(.normal, &.{ head, try c.b.arrayType(size - carrier_size, .i8) });
    }
    if (Bits.has(r)) return Bits.record(c, qt, n);
    const fields = try comp.gpa.alloc(B.Type, r.fields.len);
    defer comp.gpa.free(fields);
    var pos: u64 = 0;
    var max_alignment: u64 = 1;
    for (r.fields, fields, 0..) |f, *out, i| {
        const alignment = f.qt.alignof(comp);
        const size = f.qt.sizeofOrNull(comp) orelse if (Bits.flexible(c, f.qt)) @as(u64, 0) else return c.fail(n, "incomplete C record member", .{});
        pos = std.mem.alignForward(u64, pos, alignment);
        if (f.layout.offset_bits != pos * 8) return c.fail(n, "unsupported non-natural C field alignment", .{});
        out.* = try Bits.fieldType(c, f, i + 1 == r.fields.len, n);
        pos += size;
        max_alignment = @max(max_alignment, alignment);
    }
    if (max_alignment != qt.alignof(comp) or std.mem.alignForward(u64, pos, max_alignment) * 8 != layout.size_bits)
        return c.fail(n, "unsupported packed or over-aligned C record", .{});
    return c.b.structType(.normal, fields);
}

const Class = enum { empty, gp, sse };
const Shape = struct {
    kind: enum { scalar, registers, memory },
    lanes: [2]B.Type = .{ .void, .void },
    count: usize = 0,
};
const Registers = struct { gp: usize = 0, sse: usize = 0 };

fn complexX87(qt: QT, comp: *const @import("Compilation.zig")) bool {
    const elem = qt.get(comp, .complex) orelse return false;
    const fp = elem.get(comp, .float) orelse return false;
    return fp.bits(comp) == 80;
}

fn laneOffset(ty: B.Type, index: usize) usize {
    return index * (if (ty == .x86_fp80) @as(usize, 16) else 8);
}

fn countLeaves(c: anytype, n: N, qt: QT, pos: usize, classes: *[2]Class) Error!void {
    const comp = c.tree.comp;
    switch (qt.base(comp).type) {
        .complex => |element| {
            try countLeaves(c, n, element, pos, classes);
            try countLeaves(c, n, element, pos + @as(usize, @intCast(element.sizeof(comp))), classes);
        },
        .@"struct", .@"union" => |record| for (record.fields) |f| {
            if (f.bit_width.unpack()) |width| {
                if (f.name_tok == 0 or width == 0) continue;
                const start = pos * 8 + f.layout.offset_bits;
                for (start / 64..(start + width + 63) / 64) |lane| classes[lane] = .gp;
                continue;
            }
            try countLeaves(c, n, f.qt, pos + @as(usize, @intCast(f.layout.offset_bits / 8)), classes);
        },
        .array => |arr| {
            const len = switch (arr.len) {
                .fixed, .static => |len| len,
                else => return c.fail(n, "unsupported C ABI array", .{}),
            };
            for (0..@intCast(len)) |i| try countLeaves(c, n, arr.elem, pos + i * @as(usize, @intCast(arr.elem.sizeof(comp))), classes);
        },
        .int, .bool, .@"enum", .pointer, .float => {
            const size = qt.sizeof(comp);
            if (size == 0 or size > 8 or pos / 8 != (pos + size - 1) / 8)
                return c.fail(n, "unsupported C ABI record leaf", .{});
            const class: Class = if (qt.is(comp, .float)) .sse else .gp;
            const dest = &classes[pos / 8];
            if (class == .gp or dest.* == .empty) dest.* = class;
        },
        else => return c.fail(n, "unsupported C ABI record member", .{}),
    }
}

pub fn storedAggregate(qt: QT, comp: *const @import("Compilation.zig")) bool {
    return qt.getRecord(comp) != null or qt.is(comp, .complex);
}

fn shape(c: anytype, qt: QT, n: N, regs: ?*Registers) Error!Shape {
    const comp = c.tree.comp;
    if (!storedAggregate(qt, comp)) {
        if (qt.get(comp, .float)) |f| {
            // The x86-64 SysV ABI passes scalar x87 operands in 16-byte
            // stack slots and returns the result in ST(0). The backend owns
            // those locations. Neither consumes a GP or SSE argument register.
            if (f.bits(comp) == 80) return .{ .kind = .scalar };
        }
        if (regs) |r| {
            if (qt.is(comp, .float)) {
                r.sse = @min(r.sse + 1, 8);
            } else {
                const size = qt.sizeofOrNull(comp) orelse return c.fail(n, "incomplete C parameter type", .{});
                if (size > 16) return c.fail(n, "unsupported wide scalar C parameter", .{});
                const need = (size + 7) / 8;
                if (r.gp + need <= 6) r.gp += @intCast(need);
            }
        }
        return .{ .kind = .scalar };
    }
    _ = try c.ty(qt, n);
    // COMPLEX_X87 returns real in ST(0), imaginary in ST(1). As arguments,
    // two scalar x87 slots match the 32-byte, 16-aligned memory parameter;
    // neither component consumes a GP or SSE register.
    if (complexX87(qt, comp))
        return .{ .kind = .registers, .count = 2, .lanes = .{ .x86_fp80, .x86_fp80 } };
    if (qt.getRecord(comp)) |record| {
        const fields = record.fields;
        if (fields.len > 0 and Bits.flexible(c, fields[fields.len - 1].qt)) return c.fail(n, "unsupported by-value C ABI for flexible array record", .{});
    }
    const size = qt.sizeof(comp);
    if (size > 16) return .{ .kind = .memory };
    var classes = [2]Class{ .empty, .empty };
    try countLeaves(c, n, qt, 0, &classes);
    var result: Shape = .{ .kind = .registers, .count = @intCast((size + 7) / 8) };
    var need: Registers = .{};
    for (0..result.count) |i| {
        const bytes: usize = @intCast(@min(8, size - i * 8));
        result.lanes[i] = switch (classes[i]) {
            .empty => return c.fail(n, "unsupported C ABI padding eightbyte", .{}),
            .gp => blk: {
                need.gp += 1;
                break :blk try c.b.intType(@intCast(bytes * 8));
            },
            .sse => blk: {
                need.sse += 1;
                break :blk switch (bytes) {
                    4 => .float,
                    8 => .double,
                    else => return c.fail(n, "unsupported C SSE eightbyte", .{}),
                };
            },
        };
    }
    if (regs) |r| {
        if (r.gp + need.gp > 6 or r.sse + need.sse > 8) return .{ .kind = .memory };
        r.gp += need.gp;
        r.sse += need.sse;
    }
    return result;
}

const Signature = struct { ty: B.Type, attrs: B.FunctionAttributes };
fn extension(c: anytype, qt: QT) ?B.Attribute {
    const comp = c.tree.comp;
    const repr = if (qt.get(comp, .@"enum")) |e| e.tag orelse return null else qt;
    if (repr.is(comp, .bool)) return .zeroext;
    if (!repr.is(comp, .int) or repr.bitSizeof(comp) >= 32) return null;
    return if (repr.signedness(comp) == .signed) .signext else .zeroext;
}

fn functionName(c: anytype, n: N) ?[]const u8 {
    var node = if (n.get(c.tree) == .call_expr) n.get(c.tree).call_expr.callee else n;
    while (true) switch (node.get(c.tree)) {
        .paren_expr => |p| node = p.operand,
        .cast => |p| if (p.kind == .function_to_pointer) {
            node = p.operand;
        } else return null,
        .decl_ref_expr => |ref| node = ref.decl,
        .function => |decl| return c.tree.tokSlice(decl.name_tok),
        else => return null,
    };
}

// In C before C23, () leaves the parameters unspecified. A definition
// with an empty list has zero parameters. A weak alias shares its target's
// fixed ABI, while an unresolved call uses the SysV promoted-argument ABI.
fn effectiveFunction(c: anytype, original: Func, n: N) Error!Func {
    if (original.kind != .old_style) return original;
    if (original.params.len != 0) return c.fail(n, "unsupported named K&R function parameters", .{});
    switch (original.cc) {
        .default, .cdecl, .sysv_abi => {},
        else => return c.fail(n, "unsupported C calling convention", .{}),
    }
    const comp = c.tree.comp;
    var name = functionName(c, n);
    var remaining = c.file_declarations.count();
    while (name) |current| {
        const decls = c.file_declarations.get(current) orelse break;
        if (remaining == 0) return c.fail(n, "cyclic C alias", .{});
        remaining -= 1;
        name = null;
        for (decls.items) |decl_node| {
            const decl = switch (decl_node.get(c.tree)) {
                .function => |f| f,
                else => return c.fail(n, "C function alias targets an object", .{}),
            };
            var found = decl.qt.get(comp, .func).?;
            if (!original.return_type.eql(found.return_type, comp)) return c.fail(n, "incompatible non-prototype C function return type", .{});
            if (decl.identifier_list or (found.kind == .old_style and found.params.len != 0))
                return c.fail(n, "unsupported named K&R function parameters", .{});
            if (found.kind != .old_style or decl.body != null) {
                if (found.kind == .variadic) return c.fail(n, "incompatible variadic prototype for non-prototype C function", .{});
                for (found.params) |p| {
                    if ((p.qt.isRealInt(comp) and p.qt.bitSizeof(comp) < QT.int.bitSizeof(comp)) or
                        p.qt.get(comp, .float) == .float)
                        return c.fail(n, "non-prototype C function parameter changes under default argument promotion", .{});
                }
                found.kind = .normal;
                return found;
            }
            for (c.tree.attr_map.attrs(decl_node)) |ref| switch (c.tree.attr_map.get(ref).args) {
                .alias => |target| name = target,
                else => {},
            };
        }
    }
    var external = original;
    external.kind = .variadic;
    return external;
}

pub fn signature(c: anytype, original: Func, n: N) Error!Signature {
    return functionSignature(c, try effectiveFunction(c, original, n), n);
}

fn functionSignature(c: anytype, f: Func, n: N) Error!Signature {
    switch (f.cc) {
        .default, .cdecl, .sysv_abi => {},
        else => return c.fail(n, "unsupported C calling convention", .{}),
    }
    var attrs: B.FunctionAttributes.Wip = .{};
    defer attrs.deinit(c.b);
    const return_shape = try shape(c, f.return_type, n, null);
    var regs: Registers = .{};
    var args: std.ArrayList(B.Type) = .empty;
    defer args.deinit(c.tree.comp.gpa);
    const result: B.Type = switch (return_shape.kind) {
        .scalar => blk: {
            if (extension(c, f.return_type)) |attr| try attrs.addRetAttr(attr, c.b);
            break :blk try c.ty(f.return_type, n);
        },
        .memory => blk: {
            try attrs.addParamAttr(0, .{ .sret = try c.ty(f.return_type, n) }, c.b);
            try args.append(c.tree.comp.gpa, .ptr);
            regs.gp = 1;
            break :blk .void;
        },
        .registers => if (return_shape.count == 1) return_shape.lanes[0] else try c.b.structType(.normal, return_shape.lanes[0..return_shape.count]),
    };
    for (f.params) |p| {
        const s = try shape(c, p.qt, n, &regs);
        switch (s.kind) {
            .scalar => {
                if (extension(c, p.qt)) |attr| try attrs.addParamAttr(args.items.len, attr, c.b);
                try args.append(c.tree.comp.gpa, try c.ty(p.qt, n));
            },
            .registers => try args.appendSlice(c.tree.comp.gpa, s.lanes[0..s.count]),
            .memory => {
                try attrs.addParamAttr(args.items.len, .{ .byval = try c.ty(p.qt, n) }, c.b);
                try args.append(c.tree.comp.gpa, .ptr);
            },
        }
    }
    return .{ .attrs = try attrs.finish(c.b), .ty = try c.b.fnType(result, args.items, if (f.kind == .variadic) .vararg else .normal) };
}

fn at(c: anytype, ptr: B.Value, offset: usize) Error!B.Value {
    if (offset == 0) return ptr;
    return c.w.gep(.normal, .i8, ptr, &.{try c.b.intValue(.i64, offset)}, "");
}

pub fn copy(c: anytype, n: N, qt: QT, dest: B.Value, src: B.Value) Error!void {
    if (qt.@"volatile" or qt.base(c.tree.comp).qt.@"volatile") return c.fail(n, "unsupported volatile C record copy", .{});
    const len: usize = @intCast(qt.sizeof(c.tree.comp));
    if (len > 32) {
        const alignment = B.Alignment.fromByteUnits(qt.alignof(c.tree.comp));
        _ = try c.w.callMemMove(dest, alignment, src, alignment, try c.b.intValue(.i64, len), .normal);
        return;
    }
    var pos: usize = 0;
    while (pos < len) {
        const remaining = len - pos;
        const bytes: usize = if (remaining >= 8) 8 else if (remaining >= 4) 4 else if (remaining >= 2) 2 else 1;
        const v = try c.w.load(.normal, try c.b.intType(@intCast(bytes * 8)), try at(c, src, pos), .fromByteUnits(1), "");
        _ = try c.w.store(.normal, v, try at(c, dest, pos), .fromByteUnits(1));
        pos += bytes;
    }
}

pub fn spill(c: anytype, n: N, qt: QT, ptr: B.Value) Error!B.Value {
    const temp = try c.tempSlot(n, qt);
    try copy(c, n, qt, temp, ptr);
    return temp;
}

fn writeLanes(c: anytype, slot: B.Value, values: []const B.Value) Error!void {
    for (values, 0..) |v, i| _ = try c.w.store(.normal, v, try at(c, slot, laneOffset(v.typeOfWip(c.w), i)), .fromByteUnits(1));
}

pub fn parameters(c: anytype, f: Func, n: N) Error!void {
    const comp = c.tree.comp;
    var pos: usize = 0;
    var regs: Registers = .{};
    if ((try shape(c, f.return_type, n, null)).kind == .memory) {
        pos = 1;
        regs.gp = 1;
    }
    for (f.params) |p| {
        const s = try shape(c, p.qt, n, &regs);
        const width = if (s.kind == .registers) s.count else 1;
        if (p.node.unpack()) |pn| {
            if (s.kind == .memory) {
                try c.bind(pn, c.w.arg(@intCast(pos)));
            } else {
                const slot = try c.localSlot(pn, p.qt);
                if (s.kind == .scalar) {
                    const v = c.w.arg(@intCast(pos));
                    const stored = if (p.qt.is(comp, .bool)) try c.w.cast(.zext, v, .i8, "") else v;
                    _ = try c.w.store(.normal, stored, slot, .fromByteUnits(p.qt.alignof(comp)));
                } else {
                    var values: [2]B.Value = undefined;
                    for (0..width) |i| values[i] = c.w.arg(@intCast(pos + i));
                    try writeLanes(c, slot, values[0..width]);
                }
            }
        }
        pos += width;
    }
}

pub fn ret(c: anytype, n: N, qt: QT, src: B.Value) Error!void {
    const s = try shape(c, qt, n, null);
    switch (s.kind) {
        .scalar => unreachable,
        .memory => {
            try copy(c, n, qt, c.w.arg(0), src);
            _ = try c.w.retVoid();
        },
        .registers => {
            var vals: [2]B.Value = undefined;
            for (0..s.count) |i| vals[i] = try c.w.load(.normal, s.lanes[i], try at(c, src, laneOffset(s.lanes[i], i)), .fromByteUnits(1), "");
            const value = if (s.count == 1) vals[0] else try c.w.buildAggregate(try c.b.structType(.normal, s.lanes[0..s.count]), vals[0..s.count], "");
            _ = try c.w.ret(value);
        },
    }
}

pub fn call(c: anytype, n: N, node: Tree.Node.Call, original: Func) Error!B.Value {
    const f = try effectiveFunction(c, original, n);
    if (node.args.len < f.params.len or (f.kind != .variadic and node.args.len != f.params.len))
        return c.fail(n, "unsupported C call argument count", .{});
    const sig = try functionSignature(c, f, n);
    const comp = c.tree.comp;
    const rs = try shape(c, f.return_type, n, null);
    const slot = if (rs.kind != .scalar) try c.tempSlot(n, f.return_type) else .none;
    var args: std.ArrayList(B.Value) = .empty;
    defer args.deinit(comp.gpa);
    var regs: Registers = .{};
    if (rs.kind == .memory) {
        try args.append(comp.gpa, slot);
        regs.gp = 1;
    }
    const callee = try Expr.value(c, node.callee);
    for (node.args, 0..) |arg, i| {
        const qt = if (i < f.params.len) f.params[i].qt else arg.qt(c.tree);
        if (original.kind == .old_style) {
            // The parser performs default promotions. These are the promoted
            // scalar classes qualified for calls with no visible prototype.
            const actual = arg.qt(c.tree);
            const promoted_int = actual.isRealInt(comp) and actual.bitSizeof(comp) >= 32 and actual.bitSizeof(comp) <= 64;
            if (storedAggregate(qt, comp) or (!promoted_int and !actual.isPointer(comp) and actual.get(comp, .float) != .double))
                return c.fail(arg, "unsupported promoted argument in a non-prototype C call", .{});
        }
        const fixed_shape = try shape(c, qt, arg, &regs);
        const s = if (i >= f.params.len and storedAggregate(qt, comp)) blk: {
            // A single register-class eightbyte also uses scalar stack passing
            // once its register bank is exhausted.
            const anonymous = if (fixed_shape.kind == .memory) try shape(c, qt, arg, null) else fixed_shape;
            if (!complexX87(qt, comp) and (anonymous.kind != .registers or anonymous.count != 1)) return c.fail(arg, "unsupported multi-eightbyte variadic C aggregate", .{});
            break :blk anonymous;
        } else fixed_shape;
        const val = try Expr.value(c, arg);
        switch (s.kind) {
            .scalar => {
                if (val.typeOfWip(c.w) != try c.ty(qt, arg)) return c.fail(arg, "unsupported C ABI argument conversion", .{});
                try args.append(comp.gpa, val);
            },
            .memory => try args.append(comp.gpa, val),
            .registers => for (0..s.count) |j| try args.append(comp.gpa, try c.w.load(.normal, s.lanes[j], try at(c, val, laneOffset(s.lanes[j], j)), .fromByteUnits(1), "")),
        }
    }
    const attrs = try callAttributes(c.b, callee, sig.attrs);
    const result = try c.w.call(.normal, .ccc, attrs, sig.ty, callee, args.items, "");
    if (rs.kind == .scalar) return if (sig.ty.functionReturn(c.b) == .void) .none else result;
    if (rs.kind == .registers) {
        var vals: [2]B.Value = undefined;
        for (0..rs.count) |i| vals[i] = if (rs.count == 1) result else try c.w.extractValue(result, &.{@intCast(i)}, "");
        try writeLanes(c, slot, vals[0..rs.count]);
    }
    return slot;
}

fn callAttributes(builder: *B, callee: B.Value, signature_attrs: B.FunctionAttributes) !B.FunctionAttributes {
    const constant = callee.toConst() orelse return signature_attrs;
    const global = switch (constant.unwrap()) {
        .global => |global| global,
        .constant => return signature_attrs,
    };
    const func = switch (global.ptrConst(builder).kind) {
        .function => |func| func,
        else => return signature_attrs,
    };
    for (func.getAttributes(builder).func(builder).slice(builder)) |attr| {
        if (attr.getKind(builder) != .returns_twice) continue;
        var attrs = try signature_attrs.toWip(builder);
        defer attrs.deinit(builder);
        try attrs.addFnAttr(.returns_twice, builder);
        return attrs.finish(builder);
    }
    return signature_attrs;
}

pub fn memberAddress(c: anytype, n: N, a: Tree.Node.MemberAccess, through_ptr: bool) Error!B.Value {
    const comp = c.tree.comp;
    const base = a.base.qt(c.tree);
    const qt = if (through_ptr) base.childType(comp) else base;
    _ = try recordType(c, qt, n);
    const r = qt.getRecord(comp).?;
    const ptr = if (through_ptr) try Expr.value(c, a.base) else if (c.tree.isLval(a.base)) try Expr.address(c, a.base) else try Expr.value(c, a.base);
    if (c.options.sanitize_undefined) {
        var origin = a.base;
        while (origin.get(c.tree) == .paren_expr) origin = origin.get(c.tree).paren_expr.operand;
        const checked_type: ?QT = if (through_ptr)
            qt
        else switch (origin.get(c.tree)) {
            .deref_expr => |un| un.operand.qt(c.tree).childType(comp),
            else => null,
        };
        if (checked_type) |ct| if (!ct.base(comp).qt.@"volatile")
            try Sanitize.pointerAccess(c, n, ct, ptr, .member_access);
    }
    if (try Bits.location(c, qt, a.member_index, n)) |loc| return at(c, ptr, @intCast(loc.byte));
    return at(c, ptr, @intCast(r.fields[a.member_index].layout.offset_bits / 8));
}

pub fn builtin(c: anytype, n: N, b: Tree.Node.BuiltinCall) Error!B.Value {
    const name = c.tree.tokSlice(b.builtin_tok);
    if (std.mem.eql(u8, name, "__builtin_va_arg")) {
        if (b.args.len != 1) return c.fail(n, "invalid C va_arg operands", .{});
        const fp = b.qt.get(c.tree.comp, .float);
        const scalar_x87 = fp != null and fp.?.bits(c.tree.comp) == 80;
        if (scalar_x87 or complexX87(b.qt, c.tree.comp)) {
            // In the SysV va_list tag, overflow_arg_area is the pointer at
            // offset eight. Both x87 types use the aligned overflow area,
            // independently of the remaining GP and SSE register slots.
            const overflow = try at(c, try Expr.value(c, b.args[0]), 8);
            const ptr = try c.w.load(.normal, .ptr, overflow, .fromByteUnits(8), "");
            const addr = try c.w.cast(.ptrtoint, ptr, .i64, "");
            const rounded = try c.w.bin(.add, addr, try c.b.intValue(.i64, 15), "");
            const base = try c.w.bin(.@"and", rounded, try c.b.intValue(.i64, @as(i64, -16)), "");
            const slot = try c.w.cast(.inttoptr, base, .ptr, "");
            _ = try c.w.store(.normal, try at(c, slot, @intCast(b.qt.sizeof(c.tree.comp))), overflow, .fromByteUnits(8));
            if (scalar_x87) return c.w.load(.normal, .x86_fp80, slot, .fromByteUnits(16), "");
            return spill(c, n, b.qt, slot);
        }
        if (b.qt.getRecord(c.tree.comp) != null) {
            const s = try shape(c, b.qt, n, null);
            if (s.kind != .registers or s.count != 1 or
                (s.lanes[0] != .i64 and s.lanes[0] != .i32 and s.lanes[0] != .double))
                return c.fail(n, "unsupported C va_arg record class", .{});
            const v = try c.w.vaArg(try Expr.value(c, b.args[0]), s.lanes[0], "");
            const tmp = try c.tempSlot(n, b.qt);
            try writeLanes(c, tmp, &.{v});
            return tmp;
        }
        const ty = try c.ty(b.qt, n);
        if ((!ty.isInteger(c.b) or ty.scalarBits(c.b) < 32 or ty.scalarBits(c.b) > 64) and !ty.isPointer(c.b) and ty != .double)
            return c.fail(n, "unsupported C va_arg result type", .{});
        return c.w.vaArg(try Expr.value(c, b.args[0]), ty, "");
    }
    const intr: B.Intrinsic = if (std.mem.eql(u8, name, "__builtin_va_start")) .va_start else if (std.mem.eql(u8, name, "__builtin_va_end")) .va_end else if (std.mem.eql(u8, name, "__builtin_va_copy")) .va_copy else return c.fail(n, "unsupported C builtin '{s}'", .{name});
    if (b.args.len == 0 or (intr == .va_copy and b.args.len != 2)) return c.fail(n, "invalid C variadic builtin operands", .{});
    var args: [2]B.Value = .{ try Expr.value(c, b.args[0]), .none };
    if (intr == .va_copy) args[1] = try Expr.value(c, b.args[1]);
    _ = try c.w.callIntrinsic(.normal, .none, intr, &.{.ptr}, args[0..if (intr == .va_copy) @as(usize, 2) else 1], "");
    return .none;
}

pub fn memberAt(c: anytype, ptr: B.Value, field: TS.Type.Record.Field) Error!B.Value {
    return at(c, ptr, @intCast(field.layout.offset_bits / 8));
}
pub fn literal(c: anytype, n: N, lit: Tree.Node.CompoundLiteral) Error!B.Value {
    if (lit.thread_local or lit.storage_class != .auto) return c.fail(n, "unsupported compound literal storage", .{});
    const ptr = try c.localSlot(n, lit.qt);
    try c.initialize(ptr, lit.qt, lit.initializer);
    return ptr;
}
