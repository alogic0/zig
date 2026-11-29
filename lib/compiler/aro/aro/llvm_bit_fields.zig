//! Target-sized C bit-field locations and the corresponding LLVM storage.
//! Layout comes from Aro. x86-64 offsets count from the least-significant bit.
const std = @import("std");
const B = std.zig.llvm.Builder;
const TS = @import("TypeStore.zig");
const QT = TS.QualType;
const N = @import("Tree.zig").Node.Index;
const Field = TS.Type.Record.Field;
const Error = @import("Compilation.zig").Error;
const Expr = @import("llvm_expr.zig");
const Globals = @import("llvm_globals.zig");

pub fn has(r: TS.Type.Record) bool {
    for (r.fields) |f| if (f.bit_width != .null) return true;
    return false;
}

pub fn flexible(c: anytype, qt: QT) bool {
    const a = qt.get(c.tree.comp, .array) orelse return false;
    return a.len == .incomplete;
}

pub fn fieldType(c: anytype, f: Field, last: bool, n: N) Error!B.Type {
    if (flexible(c, f.qt)) {
        if (!last) return c.fail(n, "C flexible member must be last", .{});
        return c.b.arrayType(0, try c.ty(f.qt.childType(c.tree.comp), n));
    }
    return if (f.qt.is(c.tree.comp, .bool)) .i8 else c.ty(f.qt, n);
}

const Piece = struct { ty: B.Type, offset: u64, len: u64, field: ?usize = null };

fn storage(c: anytype, qt: QT, n: N, pieces: *std.ArrayList(Piece)) Error!void {
    const comp = c.tree.comp;
    const r = qt.get(comp, .@"struct").?;
    const size = qt.sizeof(comp);
    const align_bytes = qt.alignof(comp);
    const anchor: B.Type = switch (align_bytes) {
        1 => .i8,
        2 => .i16,
        4 => .i32,
        8 => .i64,
        16 => .i128,
        else => return c.fail(n, "unsupported C bit-field record alignment", .{}),
    };
    // A bit-field can supply the alignment of the entire C record, even if
    // every addressable portion of that run occupies only a byte.
    try pieces.append(comp.gpa, .{ .ty = try c.b.arrayType(0, anchor), .offset = 0, .len = 0 });
    var pos: u64 = 0;
    for (r.fields, 0..) |f, i| {
        if (f.bit_width.unpack()) |bits| {
            if (!f.qt.isRealInt(comp) or bits > 64)
                return c.fail(n, "unsupported C bit-field type or width", .{});
            if (f.name_tok != 0 and (f.layout.offset_bits > size * 8 or bits > size * 8 - f.layout.offset_bits))
                return c.fail(n, "invalid C bit-field offset", .{});
            continue;
        }
        const offset = f.layout.offset_bits / 8;
        const len = f.qt.sizeofOrNull(comp) orelse 0;
        if (f.layout.offset_bits % 8 != 0 or offset < pos or offset > size or len > size - offset or
            offset % f.qt.alignof(comp) != 0 or f.qt.alignof(comp) > align_bytes)
            return c.fail(n, "unsupported packed C bit-field record layout", .{});
        if (offset != pos) try pieces.append(comp.gpa, .{ .ty = try c.b.arrayType(offset - pos, .i8), .offset = pos, .len = offset - pos });
        try pieces.append(comp.gpa, .{ .ty = try fieldType(c, f, i + 1 == r.fields.len, n), .offset = offset, .len = len, .field = i });
        pos = offset + len;
    }
    if (pos < size) try pieces.append(comp.gpa, .{ .ty = try c.b.arrayType(size - pos, .i8), .offset = pos, .len = size - pos });
}

pub fn record(c: anytype, qt: QT, n: N) Error!B.Type {
    var pieces: std.ArrayList(Piece) = .empty;
    defer pieces.deinit(c.tree.comp.gpa);
    try storage(c, qt, n, &pieces);
    const fields = try c.tree.comp.gpa.alloc(B.Type, pieces.items.len);
    defer c.tree.comp.gpa.free(fields);
    for (pieces.items, fields) |piece, *ty| ty.* = piece.ty;
    return c.b.structType(.normal, fields);
}

fn low(bits: u16) u64 {
    return if (bits == 64) std.math.maxInt(u64) else (@as(u64, 1) << @intCast(bits)) - 1;
}

pub fn staticBits(c: anytype, n: N, bits: u16) Error!u64 {
    if (n.get(c.tree) == .default_init_expr) return 0;
    const v = c.tree.value_map.get(n) orelse return c.fail(n, "nonconstant C bit-field initializer", .{});
    const value = v.toInt(u64, c.tree.comp) orelse @as(u64, @bitCast(v.toInt(i64, c.tree.comp) orelse return c.fail(n, "unsupported wide C bit-field initializer", .{})));
    return value & low(bits);
}

pub fn constant(c: anytype, qt: QT, n: N, items: []const N) Error!B.Constant {
    const comp = c.tree.comp;
    const r = qt.get(comp, .@"struct").?;
    const data = try comp.gpa.alloc(u8, @intCast(qt.sizeof(comp)));
    defer comp.gpa.free(data);
    @memset(data, 0);
    for (r.fields, items) |f, item| {
        if (f.name_tok == 0) continue;
        const bits = f.bit_width.unpack() orelse continue;
        const value = try staticBits(c, item, @intCast(bits));
        for (0..bits) |j| {
            const pos = f.layout.offset_bits + j;
            data[@intCast(pos / 8)] |= @as(u8, @intCast((value >> @intCast(j)) & 1)) << @intCast(pos % 8);
        }
    }
    var pieces: std.ArrayList(Piece) = .empty;
    defer pieces.deinit(comp.gpa);
    try storage(c, qt, n, &pieces);
    const values = try comp.gpa.alloc(B.Constant, pieces.items.len);
    defer comp.gpa.free(values);
    for (pieces.items, values) |piece, *val| {
        if (piece.field) |i| {
            const member = r.fields[i].qt;
            const item = items[i];
            if (flexible(c, member)) {
                if (item.get(c.tree) != .default_init_expr) return c.fail(item, "unsupported initialized flexible array member", .{});
                val.* = try c.b.zeroInitConst(piece.ty);
            } else if (member.is(comp, .bool)) {
                val.* = try c.b.intConst(.i8, try staticBits(c, item, 1));
            } else val.* = try Globals.initializer(c, item, member);
        } else if (piece.len == 0) {
            val.* = try c.b.zeroInitConst(piece.ty);
        } else {
            const start: usize = @intCast(piece.offset);
            val.* = try c.b.stringConst(try c.b.string(data[start..][0..@intCast(piece.len)]));
        }
    }
    return c.b.structConst(try c.ty(qt, n), values);
}

pub const Location = struct {
    byte: u64,
    bits: u16,
    shift: u16,
    width: u16,
    qt: QT,
};

pub fn location(c: anytype, qt: QT, index: usize, n: N) Error!?Location {
    const comp = c.tree.comp;
    const r = qt.getRecord(comp).?;
    const field = r.fields[index];
    const width = field.bit_width.unpack() orelse return null;
    if (field.name_tok == 0 or width == 0 or width > 64) return c.fail(n, "unsupported C bit-field reference", .{});
    var first = index;
    var last = index + 1;
    if (!qt.is(comp, .@"union")) {
        while (first > 0 and (r.fields[first - 1].bit_width.unpack() orelse 0) != 0) first -= 1;
        while (last < r.fields.len and (r.fields[last].bit_width.unpack() orelse 0) != 0) last += 1;
    }
    var limit = qt.sizeof(comp);
    if (!qt.is(comp, .@"union")) for (r.fields[last..]) |next| {
        if (next.bit_width != .null and next.name_tok == 0) continue;
        limit = next.layout.offset_bits / 8;
        break;
    };
    // Fields sharing a byte must share their access unit. Combine complete
    // byte groups if a native-sized access fits without touching the next
    // field. Thus three occupied bytes followed immediately by a char may use
    // an i16 and an i8, whereas six bytes with two bytes of padding use i64.
    while (first <= index) {
        if (r.fields[first].name_tok == 0) {
            first += 1;
            continue;
        }
        const byte = r.fields[first].layout.offset_bits / 8;
        var best_end = first;
        var bytes: u64 = 0;
        var i = first;
        while (i < last) {
            const current = r.fields[i];
            const last_bit = current.layout.offset_bits + current.bit_width.unpack().?;
            i += 1;
            while (i < last and r.fields[i].name_tok == 0) i += 1;
            if (i < last and r.fields[i].layout.offset_bits % 8 != 0) continue;
            const span = (last_bit + 7) / 8 - byte;
            if (span > 8) break;
            const next = if (i < last) r.fields[i].layout.offset_bits / 8 else limit;
            const natural = std.math.ceilPowerOfTwoAssert(u64, span);
            if (natural <= next - byte) {
                bytes = natural;
                best_end = i;
            } else if (best_end == first) {
                bytes = span;
                best_end = i;
            }
        }
        if (best_end == first) return c.fail(n, "unsupported C bit-field access unit wider than 64 bits", .{});
        if (index < best_end) return .{ .byte = byte, .bits = @intCast(bytes * 8), .shift = @intCast(field.layout.offset_bits - byte * 8), .width = @intCast(width), .qt = field.qt };
        first = best_end;
    }
    unreachable;
}

pub fn fromNode(c: anytype, n: N) Error!?Location {
    const node = n.get(c.tree);
    const member = switch (node) {
        .member_access_expr, .member_access_ptr_expr => |m| m,
        else => return null,
    };
    const comp = c.tree.comp;
    const base = member.base.qt(c.tree);
    const parent = if (node == .member_access_ptr_expr) base.childType(comp) else base;
    var loc = (try location(c, parent, member.member_index, n)) orelse return null;
    loc.qt.@"volatile" = loc.qt.@"volatile" or parent.@"volatile" or parent.base(comp).qt.@"volatile";
    return loc;
}

fn cast(c: anytype, v: B.Value, dest: B.Type) Error!B.Value {
    const src = v.typeOfWip(c.w);
    if (src == dest) return v;
    return c.w.cast(if (src.scalarBits(c.b) > dest.scalarBits(c.b)) .trunc else .zext, v, dest, "");
}

fn narrow(c: anytype, loc: Location, n: N, v: B.Value) Error!B.Value {
    const ty = try c.ty(loc.qt, n);
    const result = try cast(c, v, ty);
    const full = ty.scalarBits(c.b);
    if (loc.width == full) return result;
    if ((if (loc.qt.get(c.tree.comp, .@"enum")) |en| en.tag.? else loc.qt).signedness(c.tree.comp) == .signed) {
        const s = try c.b.intValue(ty, full - loc.width);
        return c.w.bin(.ashr, try c.w.bin(.shl, result, s, ""), s, "");
    }
    return c.w.bin(.@"and", result, try c.b.intValue(ty, low(loc.width)), "");
}

pub fn load(c: anytype, loc: Location, n: N, ptr: B.Value, access: B.MemoryAccessKind) Error!B.Value {
    const ty = try c.b.intType(loc.bits);
    const raw = try c.w.load(if (loc.qt.@"volatile") .@"volatile" else access, ty, ptr, .fromByteUnits(1), "");
    const shifted = if (loc.shift == 0) raw else try c.w.bin(.lshr, raw, try c.b.intValue(ty, loc.shift), "");
    return narrow(c, loc, n, shifted);
}

fn position(c: anytype, loc: Location, value: B.Value) Error!B.Value {
    const ty = try c.b.intType(loc.bits);
    const v = try cast(c, value, ty);
    const masked = if (loc.width == loc.bits) v else try c.w.bin(.@"and", v, try c.b.intValue(ty, low(loc.width)), "");
    return if (loc.shift == 0) masked else c.w.bin(.shl, masked, try c.b.intValue(ty, loc.shift), "");
}

pub fn store(c: anytype, loc: Location, n: N, ptr: B.Value, value: B.Value, access: B.MemoryAccessKind) Error!B.Value {
    const ty = try c.b.intType(loc.bits);
    const kind = if (loc.qt.@"volatile") .@"volatile" else access;
    const bits = try position(c, loc, value);
    const result = if (loc.width == loc.bits) bits else blk: {
        const prior = try c.w.load(kind, ty, ptr, .fromByteUnits(1), "");
        const keep = low(loc.bits) & ~(low(loc.width) << @intCast(loc.shift));
        break :blk try c.w.bin(.@"or", try c.w.bin(.@"and", prior, try c.b.intValue(ty, keep), ""), bits, "");
    };
    _ = try c.w.store(kind, result, ptr, .fromByteUnits(1));
    return narrow(c, loc, n, value);
}

pub fn initializeUnion(c: anytype, loc: Location, item: N, slot: B.Value, access: B.MemoryAccessKind) Error!u64 {
    const raw = if (item.get(c.tree) == .default_init_expr or item.get(c.tree) == .array_filler_expr)
        try c.b.intValue(try c.b.intType(loc.bits), 0)
    else
        try position(c, loc, try Expr.value(c, item));
    _ = try c.w.store(if (loc.qt.@"volatile" or loc.qt.base(c.tree.comp).qt.@"volatile") .@"volatile" else access, raw, slot, .fromByteUnits(1));
    return loc.bits / 8;
}

/// Initialize the entire adjacent run once. Reading its prior value would read
/// uninitialized storage and would add an unnecessary volatile access.
pub fn initialize(c: anytype, qt: QT, fields: []const Field, items: ?[]const N, index: usize, slot: B.Value, access: B.MemoryAccessKind, n: N) Error!usize {
    var end = index;
    while (end < fields.len and (fields[end].bit_width.unpack() orelse 0) != 0) end += 1;
    if (end == index) return index + 1;
    var result: B.Value = .none;
    var dest: B.Value = .none;
    var first_byte: u64 = undefined;
    var op_access = access;
    for (index..end) |i| {
        const field = fields[i];
        if (field.name_tok == 0) continue;
        const loc = (try location(c, qt, i, n)).?;
        const ty = try c.b.intType(loc.bits);
        if (result == .none) {
            first_byte = loc.byte;
            result = try c.b.intValue(ty, 0);
            dest = if (loc.byte == 0) slot else try c.w.gep(.normal, .i8, slot, &.{try c.b.intValue(.i64, loc.byte)}, "");
        } else if (loc.byte != first_byte) {
            end = i;
            break;
        }
        if (field.qt.@"volatile" or field.qt.base(c.tree.comp).qt.@"volatile") op_access = .@"volatile";
        if (items) |values| {
            const item = values[i];
            if (item.get(c.tree) != .default_init_expr) result = try c.w.bin(.@"or", result, try position(c, loc, try Expr.value(c, item)), "");
        }
    }
    if (result != .none) _ = try c.w.store(op_access, result, dest, .fromByteUnits(1));
    return end;
}
