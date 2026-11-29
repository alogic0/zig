//! Variable array extents belong to the C declaration that evaluated them.
//! Dynamic stack storage lives until the declaration's scope is left.
const std = @import("std");
const B = std.zig.llvm.Builder;
const N = @import("Tree.zig").Node.Index;
const QT = @import("TypeStore.zig").QualType;
const Compilation = @import("Compilation.zig");
const Error = Compilation.Error;
const Expr = @import("llvm_expr.zig");
const Sanitize = @import("llvm_sanitize.zig");
const Block = @TypeOf(@as(B.WipFunction.Cursor, undefined).block);

const Active = struct { decl: N, saved: B.Value };
const Edge = struct { n: N, dest: Block, cleanup: ?Block, active: []const Active };
pub const State = struct {
    lengths: std.AutoHashMapUnmanaged(N, B.Value) = .empty,
    active: std.ArrayList(Active) = .empty,
    targets: std.AutoHashMapUnmanaged(Block, []const Active) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    break_depth: usize = 0,
    continue_depth: usize = 0,
    switch_depth: usize = 0,

    pub fn deinit(s: *State, gpa: std.mem.Allocator) void {
        for (s.edges.items) |edge| gpa.free(edge.active);
        s.edges.deinit(gpa);
        var vals = s.targets.valueIterator();
        while (vals.next()) |v| gpa.free(v.*);
        s.targets.deinit(gpa);
        s.active.deinit(gpa);
        s.lengths.deinit(gpa);
        s.* = .{};
    }
};

fn word(c: anytype) Error!B.Type {
    return c.b.intType(c.tree.comp.target.ptrBitWidth());
}

pub fn length(c: anytype, expr: N, capture: bool) Error!B.Value {
    if (c.vla.lengths.get(expr)) |saved| return saved;
    const v = try Expr.value(c, expr);
    const qt = expr.qt(c.tree);
    if (!qt.isRealInt(c.tree.comp)) return c.fail(expr, "non-integer C array bound", .{});
    const repr = if (qt.get(c.tree.comp, .@"enum")) |en| en.tag.? else qt;
    const sign = repr.signedness(c.tree.comp);
    if (c.options.sanitize_undefined) try Sanitize.vlaBound(c, expr, qt, v, sign);
    const converted = try Expr.intCast(c, v, try word(c), sign);
    if (capture) try c.vla.lengths.put(c.tree.comp.gpa, expr, converted);
    return converted;
}

pub fn captureType(c: anytype, qt: QT) Error!bool {
    const comp = c.tree.comp;
    if (qt.get(comp, .pointer)) |p| {
        if (p.decayed) |array| return captureType(c, array);
        return captureType(c, p.child);
    }
    if (qt.get(comp, .array)) |a| {
        const mine = a.len == .variable;
        if (mine) _ = try length(c, a.len.variable, true);
        const child = try captureType(c, a.elem);
        return mine or child;
    }
    return false;
}

pub fn dynamicArray(qt: QT, comp: *Compilation) bool {
    const a = qt.get(comp, .array) orelse return false;
    return a.len == .variable or dynamicArray(a.elem, comp);
}

/// A runtime dimension computed inside just one operand cannot dominate a
/// conditional pointer value at its join. Types from enclosing declarations
/// already have a dominating materialized bound.
pub fn needsConditionalBound(c: anytype, qt: QT) bool {
    if (qt.get(c.tree.comp, .pointer)) |p| return needsConditionalBound(c, p.child);
    const array = qt.get(c.tree.comp, .array) orelse return false;
    if (array.len == .variable and !c.vla.lengths.contains(array.len.variable)) return true;
    return needsConditionalBound(c, array.elem);
}

pub fn size(c: anytype, qt: QT, n: N) Error!B.Value {
    const comp = c.tree.comp;
    const t = try word(c);
    if (qt.sizeofOrNull(comp)) |bytes| return c.b.intValue(t, bytes);
    const a = qt.get(comp, .array) orelse return c.fail(n, "unsupported incomplete C object size", .{});
    const count = switch (a.len) {
        .fixed, .static => |v| try c.b.intValue(t, v),
        .variable => |expr| try length(c, expr, false),
        else => return c.fail(n, "C array requires a complete runtime bound", .{}),
    };
    if (a.elem.sizeofOrNull(comp) == 1) return count;
    return c.w.bin(.mul, count, try size(c, a.elem, n), "");
}

fn stackCall(c: anytype, n: N, saved: ?B.Value) Error!B.Value {
    const ptr = try c.b.ptrType(.default);
    const ty = if (saved != null) try c.b.fnType(.void, &.{ptr}, .normal) else try c.b.fnType(ptr, &.{}, .normal);
    const name = try c.b.strtabString(if (saved != null) "llvm.stackrestore.p0" else "llvm.stacksave.p0");
    const f = if (c.b.getGlobal(name)) |existing| blk: {
        if (existing.typeOf(c.b) != ty or existing.ptrConst(c.b).kind != .function) return c.fail(n, "conflicting C dynamic stack intrinsic", .{});
        break :blk existing.toValue();
    } else (try c.b.addFunction(ty, name, .default)).toValue(c.b);
    return c.w.call(.normal, .ccc, .none, ty, f, if (saved) |s| &.{s} else &.{}, "");
}

pub fn declaration(c: anytype, n: N, qt: QT, is_automatic: bool) Error!?B.Value {
    if (!try captureType(c, qt)) return null;
    var saved: B.Value = .none;
    var slot: ?B.Value = null;
    if (is_automatic and dynamicArray(qt, c.tree.comp)) {
        if (c.options.stack_protector_strong) try c.requireStackGuard(n, "automatic arrays");
        const bytes = try size(c, qt, n);
        const requested = c.tree.attr_map.requestedAlignment(n, c.tree.comp) orelse 0;
        // The x86-64 SysV ABI gives a VLA object at least 16-byte alignment.
        const align_bytes = @max(16, qt.alignof(c.tree.comp), requested);
        saved = try stackCall(c, n, null);
        slot = try c.w.alloca(.normal, .i8, bytes, .fromByteUnits(align_bytes), .default, "");
    }
    try c.vla.active.append(c.tree.comp.gpa, .{ .decl = n, .saved = saved });
    return slot;
}

fn restore(c: anytype, n: N, leaving: []const Active) Error!void {
    for (leaving) |entry| if (entry.saved != .none) {
        _ = try stackCall(c, n, entry.saved);
        return;
    };
}

pub fn leave(c: anytype, n: N, depth: usize) Error!void {
    if (!c.terminated) try restore(c, n, c.vla.active.items[depth..]);
}

pub fn label(c: anytype, dest: Block) Error!void {
    if (c.vla.active.items.len == 0) return;
    const active = try c.tree.comp.gpa.dupe(Active, c.vla.active.items);
    errdefer c.tree.comp.gpa.free(active);
    try c.vla.targets.putNoClobber(c.tree.comp.gpa, dest, active);
}

pub fn go(c: anytype, n: N, dest: Block) Error!void {
    const active = try c.tree.comp.gpa.dupe(Active, c.vla.active.items);
    errdefer c.tree.comp.gpa.free(active);
    const cleanup: ?Block = for (active) |entry| {
        if (entry.saved != .none) break try c.w.block(0, "goto.vla");
    } else null;
    _ = try c.w.br(cleanup orelse dest);
    try c.vla.edges.append(c.tree.comp.gpa, .{ .n = n, .dest = dest, .cleanup = cleanup, .active = active });
    c.terminated = true;
}

pub fn finish(c: anytype) Error!void {
    for (c.vla.edges.items) |edge| {
        const target = c.vla.targets.get(edge.dest) orelse &.{};
        if (target.len > edge.active.len) return c.fail(edge.n, "goto enters the scope of a variably modified C declaration", .{});
        for (target, edge.active[0..target.len]) |wanted, live| {
            if (wanted.decl != live.decl) return c.fail(edge.n, "goto enters the scope of a variably modified C declaration", .{});
        }
        if (edge.cleanup) |block| {
            c.enter(block);
            try restore(c, edge.n, edge.active[target.len..]);
            _ = try c.w.br(edge.dest);
        }
    }
}
