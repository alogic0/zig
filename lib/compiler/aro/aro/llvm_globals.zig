const std = @import("std");
const Builder = std.zig.llvm.Builder;
const Compilation = @import("Compilation.zig");
const Tree = @import("Tree.zig");
const QualType = @import("TypeStore.zig").QualType;
const Interner = @import("../backend.zig").Interner;
const Bits = @import("llvm_bit_fields.zig");
const Node = Tree.Node.Index;
const Error = Compilation.Error;

pub fn canDeferExtern(tree: *const Tree, n: Node) bool {
    const decl = n.get(tree).variable;
    if (decl.storage_class != .@"extern" or decl.thread_local) return false;
    for (tree.attr_map.attrs(n)) |ref| switch (tree.attr_map.get(ref).args) {
        .visibility, .weak, .alignment, .unused, .deprecated, .unavailable => {},
        else => return false,
    };
    return true;
}

/// Merge redeclarations onto the same LLVM global. A block-scope static has a
/// separate identity even when an outer variable has the same C spelling.
pub fn variable(c: anytype, n: Node, local_static: bool) Error!void {
    const decl = n.get(c.tree).variable;
    if (decl.thread_local or decl.storage_class == .register)
        return c.fail(n, "unsupported C object storage class", .{});
    const name = if (local_static)
        try c.b.strtabStringFmt(".aro.static.{d}", .{@backingInt(n)})
    else
        try c.b.strtabString(c.tree.tokSlice(decl.name_tok));

    // A tentative/incomplete array can be completed by another declaration.
    const qt = if (decl.definition) |d| d.get(c.tree).variable.qt else decl.qt;
    // A declaration can refer to an object completed in another unit. Its
    // address has no local storage. Keep a known definition's actual layout.
    const ty = if (decl.storage_class == .@"extern" and decl.definition == null)
        switch (qt.base(c.tree.comp).type) {
            .@"struct", .@"union" => |r| if (r.layout == null) try c.b.arrayType(0, .i8) else try c.ty(qt, n),
            .array => |a| if (a.len == .incomplete) try c.b.arrayType(0, try c.ty(a.elem, n)) else try c.ty(qt, n),
            else => try c.ty(qt, n),
        }
    else
        try c.ty(qt, n);
    const object = if (c.b.getGlobal(name)) |existing| blk: {
        const info = existing.ptrConst(c.b);
        if (info.kind != .variable or info.type != ty)
            return c.fail(n, "incompatible redeclaration of C object '{s}'", .{c.tree.tokSlice(decl.name_tok)});
        break :blk info.kind.variable;
    } else try c.b.addVariable(name, ty, .default);
    const g = object.ptrConst(c.b).global;
    const defines = decl.storage_class != .@"extern" and decl.definition == null;
    var alignment = @max(object.getAlignment(c.b).toByteUnits() orelse 0, objectAlignment(c.tree, n, qt));
    if (!local_static) {
        if (c.file_declarations.get(c.tree.tokSlice(decl.name_tok))) |externs| {
            for (externs.items) |other| {
                if (other == n) continue;
                try applySymbolAttrs(c, other, g, decl.storage_class == .static, defines);
                alignment = @max(alignment, c.tree.attr_map.requestedAlignment(other, c.tree.comp) orelse 0);
                try c.bind(other, g.toValue());
            }
        }
    }
    try applySymbolAttrs(c, n, g, local_static or decl.storage_class == .static, defines);
    object.setMutability(if (readOnly(qt, c.tree.comp)) .constant else .global, c.b);
    object.setAlignment(.fromByteUnits(alignment), c.b);
    try c.bind(n, g.toValue());
    if (decl.initializer) |init| {
        try object.setInitializer(try initializer(c, init, qt), c.b);
    } else if (defines and object.ptrConst(c.b).init == .no_init) {
        try object.setInitializer(try c.b.zeroInitConst(ty), c.b);
    }
}

/// Apply attributes at the declaration, where diagnostics can name the C
/// construct. Preserve prior internal linkage across a later extern prototype.
pub fn applySymbolAttrs(c: anytype, n: Node, g: Builder.Global.Index, internal: bool, definition: bool) Error!void {
    const am = &c.tree.attr_map;
    if (internal or am.hasAttribute(n, .internal_linkage))
        g.setLinkage(.internal, c.b);
    for (am.attrs(n)) |ref| {
        const attr = am.get(ref);
        switch (attr.args) {
            .visibility => |visibility| {
                if (g.ptrConst(c.b).linkage != .internal)
                    g.setVisibility(switch (visibility) {
                        .default => .default,
                        .hidden => .hidden,
                        .protected => .protected,
                    }, c.b);
            },
            .weak => {
                if (g.ptrConst(c.b).kind == .alias) {
                    if (g.ptrConst(c.b).linkage == .internal) return c.fail(n, "C weak alias requires external linkage", .{});
                    g.setLinkage(.weak, c.b);
                } else if (definition or g.ptrConst(c.b).linkage == .internal) {
                    return c.fail(n, "unsupported C weak definition", .{});
                } else g.setLinkage(.extern_weak, c.b);
            },
            .alias => if (g.ptrConst(c.b).kind != .alias)
                return c.fail(n, "unexpected C alias attribute on a definition", .{}),
            .alignment => if (g.ptrConst(c.b).kind != .variable)
                return c.fail(n, "unsupported C function alignment", .{}),
            // Opaque module assembly conservatively roots every IR definition.
            .used => if (c.b.module_asm.items.len == 0)
                return c.fail(n, "unsupported C declaration attribute used", .{}),
            .internal_linkage, .unused, .deprecated, .unavailable, .warn_unused_result => {},
            // These declarations promise optimization opportunities or give
            // format diagnostics. They do not alter a C call's ABI.
            .leaf, .nothrow, .malloc, .format, .format_arg, .pure, .alloc_align, .alloc_size => {},
            .@"const", .noreturn, .@"noinline", .returns_twice => if (!n.qt(c.tree).is(c.tree.comp, .func))
                return c.fail(n, "C function attribute applies to an object", .{}),
            .asm_label => return c.fail(n, "unsupported asm label in C object declaration", .{}),
            else => return c.fail(n, "unsupported C declaration attribute '{s}'", .{@tagName(attr.args)}),
        }
    }
}

fn objectAlignment(tree: *const Tree, n: Node, qt: QualType) u64 {
    const comp = tree.comp;
    const requested = tree.attr_map.requestedAlignment(n, comp) orelse 0;
    const natural = qt.alignof(comp);
    // The x86-64 SysV ABI raises alignment for standalone arrays of at
    // least 16 bytes. This is an object requirement, not element alignment.
    if (comp.target.cpu.arch == .x86_64 and comp.target.os.tag == .linux and
        qt.is(comp, .array) and (qt.sizeofOrNull(comp) orelse 0) >= 16)
        return @max(16, natural, requested);
    return @max(natural, requested);
}

fn readOnly(qt: QualType, comp: *const Compilation) bool {
    var cur = qt;
    var immutable = false;
    while (true) {
        if (cur.@"volatile") return false;
        immutable = immutable or cur.@"const";
        cur = switch (cur.type(comp)) {
            .array => |a| a.elem,
            .typedef => |t| t.base,
            .typeof => |t| t.base,
            else => return immutable,
        };
    }
}

pub fn stringAddress(c: anytype, n: Node) Error!Builder.Constant {
    const literal = n.get(c.tree).string_literal_expr;
    const name = try c.b.strtabStringFmt(".c.string.{d}", .{@backingInt(n)});
    if (c.b.getGlobal(name)) |existing| return existing.toConst();
    const init = try initializer(c, n, literal.qt);
    const obj = try c.b.addVariable(name, init.typeOf(c.b), .default);
    obj.ptr(c.b).global.setLinkage(.private, c.b);
    obj.setMutability(.constant, c.b);
    try obj.setInitializer(init, c.b);
    return obj.toConst(c.b);
}

fn stringArray(c: anytype, n: Node, ty: Builder.Type, len: usize) Error!Builder.Constant {
    const comp = c.tree.comp;
    const literal = c.tree.value_map.get(n) orelse return c.fail(n, "missing C string initializer", .{});
    if (!literal.is(.bytes, comp)) return c.fail(n, "invalid C string initializer", .{});
    const bytes = literal.toBytes(comp);
    const elem = ty.childType(c.b);
    const width: usize = switch (elem) {
        .i8 => 1,
        .i16 => 2,
        .i32 => 4,
        else => return c.fail(n, "unsupported C string element type", .{}),
    };
    if (bytes.len % width != 0) return c.fail(n, "incomplete C string code unit", .{});
    const count = bytes.len / width;
    // C permits an exactly sized array to omit the final terminator.
    if (count > len and (count - len != 1 or !std.mem.allEqual(u8, bytes[len * width ..], 0)))
        return c.fail(n, "C string exceeds its destination array", .{});
    if (width == 1) {
        if (len == count) return c.b.stringConst(try c.b.string(bytes));
        const padded = try comp.gpa.alloc(u8, len);
        defer comp.gpa.free(padded);
        const copied = @min(count, len);
        @memcpy(padded[0..copied], bytes[0..copied]);
        @memset(padded[copied..], 0);
        return c.b.stringConst(try c.b.string(padded));
    }
    const elements = try comp.gpa.alloc(Builder.Constant, len);
    defer comp.gpa.free(elements);
    for (elements, 0..) |*unit, i| {
        const value: u32 = if (i >= count) 0 else if (width == 2)
            std.mem.readInt(u16, bytes[i * 2 ..][0..2], .little)
        else
            std.mem.readInt(u32, bytes[i * 4 ..][0..4], .little);
        unit.* = try c.b.intConst(elem, value);
    }
    return c.b.arrayConst(ty, elements);
}

fn stringBase(tree: *const Tree, n: Node) ?Node {
    var cur = n;
    while (true) switch (cur.get(tree)) {
        .string_literal_expr => return cur,
        .paren_expr => |p| cur = p.operand,
        .cast => |cast| switch (cast.kind) {
            .array_to_pointer, .bitcast, .no_op => cur = cast.operand,
            else => return null,
        },
        else => return null,
    };
}

// A union has one fixed LLVM storage type, even when a different C member
// supplies its initializer. Preserve the bytes of each source element and the
// complete tail of the union after a smaller, more strictly aligned carrier.
fn integerArrayUnion(c: anytype, n: Node, field: QualType, qt: QualType, ty: Builder.Type) Error!?Builder.Constant {
    const comp = c.tree.comp;
    const array = field.get(comp, .array) orelse return null;
    if (!array.elem.isRealInt(comp)) return null;
    const width = std.math.cast(usize, array.elem.sizeof(comp)) orelse return null;
    if (width != 1 and width != 2 and width != 4 and width != 8) return null;
    const storage = ty.structFields(c.b);
    const head = storage[0];
    const head_array = switch (head.tag(c.b)) {
        .array, .small_array => true,
        else => false,
    };
    const word = if (head_array) head.childType(c.b) else head;
    if (!word.isInteger(c.b)) return null;
    const word_bytes: usize = switch (word.scalarBits(c.b)) {
        8 => 1,
        16 => 2,
        32 => 4,
        64 => 8,
        else => return null,
    };
    const data = try comp.gpa.alloc(u8, @intCast(qt.sizeof(comp)));
    defer comp.gpa.free(data);
    @memset(data, 0);
    const count = std.math.cast(usize, field.arrayLen(comp) orelse return null) orelse return null;
    const endian = comp.target.cpu.arch.endian();
    switch (n.get(c.tree)) {
        .array_init_expr => |init| {
            var idx: usize = 0;
            for (init.items) |item| {
                const child = item.get(c.tree);
                if (child == .array_filler_expr) {
                    if (child.array_filler_expr.count > count - idx) return c.fail(item, "invalid C union array initializer length", .{});
                    idx += @intCast(child.array_filler_expr.count);
                    continue;
                }
                if (idx == count) return c.fail(item, "too many elements in C union array initializer", .{});
                var raw: [8]u8 = undefined;
                std.mem.writeInt(u64, &raw, try Bits.staticBits(c, item, @intCast(8 * width)), endian);
                const from: usize = if (endian == .little) 0 else 8 - width;
                @memcpy(data[idx * width ..][0..width], raw[from..][0..width]);
                idx += 1;
            }
            if (idx != count) return c.fail(n, "incomplete C union array initializer", .{});
        },
        .string_literal_expr => {
            const literal = c.tree.value_map.get(n) orelse return c.fail(n, "missing C string initializer", .{});
            if (width != 1 or !literal.is(.bytes, comp)) return null;
            const str = literal.toBytes(comp);
            if (str.len > count and (str.len != count + 1 or str[count] != 0)) return c.fail(n, "C string exceeds its union member", .{});
            const len = @min(str.len, count);
            @memcpy(data[0..len], str[0..len]);
        },
        else => return null,
    }
    const word_count = if (head_array) head.aggregateLen(c.b) else 1;
    const words = try comp.gpa.alloc(Builder.Constant, word_count);
    defer comp.gpa.free(words);
    for (words, 0..) |*val, i| val.* = try c.b.intConst(word, std.mem.readVarInt(u64, data[i * word_bytes ..][0..word_bytes], endian));
    const first = if (head_array) try c.b.arrayConst(head, words) else words[0];
    if (storage.len == 1) return try c.b.structConst(ty, &.{first});
    const tail = try c.b.stringConst(try c.b.string(data[word_count * word_bytes ..]));
    return try c.b.structConst(ty, &.{ first, tail });
}

pub fn initializer(c: anytype, n: Node, qt: QualType) Error!Builder.Constant {
    const comp = c.tree.comp;
    const ty = try c.ty(qt, n);
    const node = n.get(c.tree);
    if (ty.isPointer(c.b)) if (stringBase(c.tree, n)) |literal| return stringAddress(c, literal);
    switch (node) {
        .default_init_expr => return c.b.zeroInitConst(ty),
        .union_init_expr => |init| {
            const r = qt.get(comp, .@"union") orelse return c.fail(n, "invalid C union initializer", .{});
            const item = init.initializer orelse return c.b.zeroInitConst(ty);
            const field = r.fields[init.field_index].qt;
            const bit_width = r.fields[init.field_index].bit_width.unpack();
            const storage = ty.structFields(c.b);
            const head_ty = storage[0];
            const tail_ty = if (storage.len == 2) storage[1] else Builder.Type.void;
            if (field.is(comp, .array) and (try c.ty(field, item)) != head_ty) {
                if (try integerArrayUnion(c, item, field, qt, ty)) |packed_value| return packed_value;
            }
            const val = if (bit_width) |width|
                try c.b.intConst(if (field.is(comp, .bool)) .i8 else try c.ty(field, item), try Bits.staticBits(c, item, @intCast(width)))
            else
                try initializer(c, item, field);
            if (val.isZeroInit(c.b)) return c.b.zeroInitConst(ty);
            const head = if (val.typeOf(c.b) == head_ty) val else blk: {
                // Reinterpret an alternate scalar member into the chosen storage
                // on this little-endian target. Preserve negative integer and FP
                // bit patterns and clear any bytes following a shorter member.
                const value = c.tree.value_map.get(item) orelse return c.fail(item, "unsupported alternate C union initializer", .{});
                const bits: u64 = if (bit_width) |width| try Bits.staticBits(c, item, @intCast(width)) else if (field.is(comp, .bool)) @intFromBool(value.toBool(comp)) else if (value.is(.int, comp)) int: {
                    const raw = value.toInt(u64, comp) orelse @as(u64, @bitCast(value.toInt(i64, comp) orelse return c.fail(item, "unsupported wide C union initializer", .{})));
                    const width = field.sizeof(comp) * 8;
                    if (width > 64) return c.fail(item, "unsupported wide C union initializer", .{});
                    break :int if (width == 64) raw else raw & ((@as(u64, 1) << @intCast(width)) - 1);
                } else if (val.typeOf(c.b) == .float)
                    @as(u32, @bitCast(value.toFloat(f32, comp)))
                else if (val.typeOf(c.b) == .double)
                    @bitCast(value.toFloat(f64, comp))
                else
                    return c.fail(item, "unsupported alternate C union initializer", .{});
                if (head_ty.isInteger(c.b) and head_ty.scalarBits(c.b) >= field.sizeof(comp) * 8)
                    break :blk try c.b.intConst(head_ty, bits);
                if (head_ty == .float and field.sizeof(comp) <= 4)
                    break :blk try c.b.floatConst(@bitCast(@as(u32, @truncate(bits))));
                if (head_ty == .double and field.sizeof(comp) <= 8)
                    break :blk try c.b.doubleConst(@bitCast(bits));
                return c.fail(item, "unsupported alternate C union storage", .{});
            };
            if (tail_ty == .void) return c.b.structConst(ty, &.{head});
            return c.b.structConst(ty, &.{ head, try c.b.zeroInitConst(tail_ty) });
        },
        .struct_init_expr => |init| {
            const r = qt.get(comp, .@"struct") orelse return c.fail(n, "invalid C struct initializer", .{});
            if (init.items.len != r.fields.len) return c.fail(n, "invalid C struct initializer length", .{});
            if (Bits.has(r)) return Bits.constant(c, qt, n, init.items);
            const fields = try comp.gpa.alloc(Builder.Constant, r.fields.len);
            defer comp.gpa.free(fields);
            for (r.fields, init.items, fields) |field, item, *out| {
                if (field.qt.is(comp, .bool)) {
                    const value = c.tree.value_map.get(item) orelse {
                        if (item.get(c.tree) != .default_init_expr) return c.fail(item, "invalid C boolean initializer", .{});
                        out.* = try c.b.intConst(.i8, 0);
                        continue;
                    };
                    if (!value.is(.int, comp)) return c.fail(item, "invalid C boolean initializer", .{});
                    out.* = try c.b.intConst(.i8, @intFromBool(value.toBool(comp)));
                } else if (Bits.flexible(c, field.qt)) {
                    if (item.get(c.tree) != .default_init_expr) return c.fail(item, "unsupported initialized flexible array member", .{});
                    out.* = try c.b.zeroInitConst(try Bits.fieldType(c, field, true, n));
                } else out.* = try initializer(c, item, field.qt);
            }
            return c.b.structConst(ty, fields);
        },
        .array_init_expr, .string_literal_expr => {
            const array = qt.get(comp, .array) orelse return c.fail(n, "unsupported C string or array initializer", .{});
            const len = switch (array.len) {
                .fixed, .static => |length| std.math.cast(usize, length) orelse return error.OutOfMemory,
                else => return c.fail(n, "C array requires a constant bound", .{}),
            };
            if (node == .string_literal_expr) return stringArray(c, n, ty, len);
            const elements = try comp.gpa.alloc(Builder.Constant, len);
            defer comp.gpa.free(elements);
            var offset: usize = 0;
            for (node.array_init_expr.items) |item| {
                const child = item.get(c.tree);
                if (child == .array_filler_expr) {
                    const count = child.array_filler_expr.count;
                    if (count > elements.len - offset) return c.fail(item, "invalid C array initializer length", .{});
                    const end = offset + @as(usize, @intCast(count));
                    @memset(elements[offset..end], try c.b.zeroInitConst(ty.childType(c.b)));
                    offset = end;
                } else {
                    if (offset == elements.len) return c.fail(item, "too many C array initializers", .{});
                    elements[offset] = try initializer(c, item, array.elem);
                    offset += 1;
                }
            }
            if (offset != elements.len) return c.fail(n, "incomplete C array initializer", .{});
            return c.b.arrayConst(ty, elements);
        },
        else => {},
    }
    if (c.tree.value_map.get(n)) |v| {
        if (ty.isPointer(c.b) and v.is(.pointer, comp)) {
            const ref = comp.interner.get(v.ref()).pointer;
            const base: Node = @fromBackingInt(ref.node);
            const ptr = if (stringBase(c.tree, base)) |literal| try stringAddress(c, literal) else (try c.lookup(base)).toConst() orelse
                return c.fail(n, "C static initializer requires a constant address", .{});
            var storage: Interner.Tag.Int.BigIntSpace = undefined;
            const offset = comp.interner.get(ref.offset).toBigInt(&storage);
            if (!offset.fitsInTwosComp(.signed, 64))
                return c.fail(n, "C address offset exceeds pointer size", .{});
            if (offset.eqlZero()) return ptr;
            return c.b.gepConst(.normal, .i8, ptr, null, &.{try c.b.bigIntConst(.i64, offset)});
        }
        if (ty.isInteger(c.b) and v.is(.int, comp)) {
            var storage: Interner.Tag.Int.BigIntSpace = undefined;
            const integer = comp.interner.get(v.ref()).toBigInt(&storage);
            const bits = ty.scalarBits(c.b);
            if (!integer.fitsInTwosComp(.signed, bits) and !integer.fitsInTwosComp(.unsigned, bits))
                return c.fail(n, "C initializer exceeds its integer representation", .{});
            return c.b.bigIntConst(ty, integer);
        }
        if (v.is(.float, comp) or v.is(.int, comp)) switch (ty) {
            .float => return c.b.floatConst(v.toFloat(f32, comp)),
            .double => return c.b.doubleConst(v.toFloat(f64, comp)),
            .x86_fp80 => return c.b.x86_fp80Const(v.toFloat(f80, comp)),
            else => {},
        };
    }
    // Aro deliberately omits null pointer values from its constant map.
    if (ty.isPointer(c.b) and ((node == .cast and node.cast.kind == .null_to_pointer) or node == .nullptr_literal))
        return c.b.nullConst(ty);
    return c.fail(n, "unsupported C static initializer '{s}'", .{@tagName(node)});
}
