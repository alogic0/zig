const std = @import("std");
const Builder = std.zig.llvm.Builder;
const Tree = @import("Tree.zig");
const Error = @import("Compilation.zig").Error;
const Globals = @import("llvm_globals.zig");

/// Reserve names before lowering bodies so a call through the alias remains a
/// reference to that symbol, including when its own declaration precedes the
/// alias attribute or the target is defined later.
pub fn declare(c: anytype) Error!void {
    for (c.tree.root_decls.items) |n| {
        const am = &c.tree.attr_map;
        if (!am.hasAttribute(n, .alias)) continue;
        const node = n.get(c.tree);
        const tok, const internal = switch (node) {
            .function => |f| .{ f.name_tok, f.static },
            .variable => |v| .{ v.name_tok, v.storage_class == .static },
            else => return c.fail(n, "C alias must name a function or object", .{}),
        };
        const name = try c.b.strtabString(c.tree.tokSlice(tok));
        const ty = try c.ty(n.qt(c.tree), n);
        const g = if (c.b.getGlobal(name)) |existing| blk: {
            if (existing.ptrConst(c.b).kind != .alias or existing.typeOf(c.b) != ty)
                return c.fail(n, "incompatible C alias declaration", .{});
            break :blk existing;
        } else (try c.b.addAlias(name, ty, .default, .no_init)).ptrConst(c.b).global;
        try Globals.applySymbolAttrs(c, n, g, internal, true);
    }
}

/// Apply each declaration to the reserved symbol. A definition on that name
/// (even a tentative data definition) conflicts with its alias definition.
pub fn bindDeclaration(c: anytype, n: Tree.Node.Index) Error!bool {
    if (c.b.aliases.items.len == 0) return false;
    const node = n.get(c.tree);
    const tok = switch (node) {
        .function => |f| f.name_tok,
        .variable => |v| v.name_tok,
        else => return false,
    };
    const name = c.b.strtabStringIfExists(c.tree.tokSlice(tok)) orelse return false;
    const g = c.b.getGlobal(name) orelse return false;
    if (g.ptrConst(c.b).kind != .alias) return false;
    const is_definition = switch (node) {
        .function => |f| f.body != null,
        .variable => |v| v.initializer != null or v.storage_class != .@"extern" or v.thread_local,
        else => unreachable,
    };
    if (is_definition or try c.ty(n.qt(c.tree), n) != g.typeOf(c.b))
        return c.fail(n, "C alias conflicts with another declaration or definition", .{});
    try Globals.applySymbolAttrs(c, n, g, g.ptrConst(c.b).linkage == .internal, true);
    try c.bind(n, g.toValue());
    return true;
}

pub fn resolve(c: anytype) Error!void {
    const count = c.b.aliases.items.len;
    if (count == 0) return;
    const am = &c.tree.attr_map;
    for (c.tree.root_decls.items) |n| {
        for (am.attrs(n)) |ref| {
            const attr = am.get(ref);
            if (attr.args != .alias) continue;
            const name = attr.args.alias;
            const a = c.b.getGlobal(c.b.strtabStringIfExists(c.tree.tokSlice(n.tok(c.tree))).?).?.ptrConst(c.b).kind.alias;
            const target = if (c.b.strtabStringIfExists(name)) |s| c.b.getGlobal(s) else null;
            const g = target orelse return c.fail(n, "C alias target '{s}' is undefined", .{name});
            if (a.typeOf(c.b) != g.typeOf(c.b)) return c.fail(n, "incompatible type for C alias target '{s}'", .{name});
            switch (g.ptrConst(c.b).kind) {
                .function => |f| if (f.ptrConst(c.b).blocks.len == 0)
                    return c.fail(n, "C alias target '{s}' requires a function definition", .{name}),
                .variable => |v| if (v.ptrConst(c.b).init == .no_init)
                    return c.fail(n, "C alias target '{s}' requires an object definition", .{name}),
                .alias => {},
                .replaced => unreachable,
            }
            if (a.ptrConst(c.b).aliasee != .no_init and a.ptrConst(c.b).aliasee.unwrap().global != g)
                return c.fail(n, "conflicting target names on a C alias", .{});
            a.setAliasee(g.toConst(), c.b);
        }
    }

    const State = enum { new, visiting, complete };
    const state = try c.tree.comp.gpa.alloc(State, count);
    defer c.tree.comp.gpa.free(state);
    @memset(state, .new);
    for (c.tree.root_decls.items) |n| {
        if (!am.hasAttribute(n, .alias)) continue;
        const start = c.b.getGlobal(c.b.strtabStringIfExists(c.tree.tokSlice(n.tok(c.tree))).?).?;
        var g = start;
        while (g.ptrConst(c.b).kind == .alias) {
            const a = g.ptrConst(c.b).kind.alias;
            switch (state[@backingInt(a)]) {
                .new => state[@backingInt(a)] = .visiting,
                .visiting => return c.fail(n, "cyclic C alias", .{}),
                .complete => break,
            }
            g = a.ptrConst(c.b).aliasee.unwrap().global;
        }
        g = start;
        while (g.ptrConst(c.b).kind == .alias) {
            const a = g.ptrConst(c.b).kind.alias;
            if (state[@backingInt(a)] == .complete) break;
            state[@backingInt(a)] = .complete;
            g = a.ptrConst(c.b).aliasee.unwrap().global;
        }
    }
}
