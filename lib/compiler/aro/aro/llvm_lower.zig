//! Lower a typed C translation unit into an LLVM Builder owned by the driver.
//! The caller publishes the module only after the entire unit has succeeded.
const std = @import("std");
const Builder = std.zig.llvm.Builder;
const Tree = @import("Tree.zig");
const Node = Tree.Node;
const QualType = @import("TypeStore.zig").QualType;
const Compilation = @import("Compilation.zig");
const Expr = @import("llvm_expr.zig");
const Abi = @import("llvm_abi.zig");
const Globals = @import("llvm_globals.zig");
const Bits = @import("llvm_bit_fields.zig");
const Vla = @import("llvm_vla.zig");
const Debug = @import("llvm_debug.zig");
const Aliases = @import("llvm_aliases.zig");
const Error = Compilation.Error;
const Wip = Builder.WipFunction;
const Block = @TypeOf(@as(Wip.Cursor, undefined).block);
const Switch = struct {
    const Case = struct { value: Builder.Constant, dest: Block };
    cases: std.ArrayList(Case) = .empty,
    default: ?Block = null,
    qt: QualType,
};

pub fn lower(tree: *const Tree, builder: *Builder) Error!void {
    return lowerWithOptions(tree, builder, .{});
}

pub const Options = struct {
    sanitize_undefined: bool = false,
    stack_protector_strong: bool = false,
    stack_protector_all: bool = false,
    emit_required_stack_guards: bool = false,
    strict_fp: bool = false,
    trapping_math: bool = false,
    debug_lines: bool = false,
    source_path: []const u8 = "",
    compilation_dir: []const u8 = "",
};

pub fn lowerWithOptions(tree: *const Tree, builder: *Builder, options: Options) Error!void {
    var c: Context = .{ .tree = tree, .b = builder, .options = options };
    if (options.debug_lines) try Debug.init(&c);
    defer c.bindings.deinit(tree.comp.gpa);
    defer c.labels.deinit(tree.comp.gpa);
    defer c.guarded_functions.deinit(tree.comp.gpa);
    defer c.inline_definitions.deinit(tree.comp.gpa);
    defer c.needed_inline.deinit(tree.comp.gpa);
    defer {
        var lists = c.file_declarations.valueIterator();
        while (lists.next()) |list| list.deinit(tree.comp.gpa);
        c.file_declarations.deinit(tree.comp.gpa);
    }
    // A declaration in a header may set linkage/visibility for a later
    // definition. A header can declare an extern object or function with a
    // type the translation unit never uses.
    for (tree.root_decls.items) |n| {
        const tok = switch (n.get(tree)) {
            .function => |f| f.name_tok,
            .variable => |v| if (v.storage_class == .@"extern") v.name_tok else continue,
            else => continue,
        };
        const item = try c.file_declarations.getOrPut(tree.comp.gpa, tree.tokSlice(tok));
        if (!item.found_existing) item.value_ptr.* = .empty;
        try item.value_ptr.append(tree.comp.gpa, n);
    }
    for (tree.root_decls.items) |n| {
        if (c.canDeferInline(n))
            try c.inline_definitions.put(tree.comp.gpa, tree.tokSlice(n.get(tree).function.name_tok), n);
    }
    for (tree.root_decls.items) |n| {
        const a = switch (n.get(tree)) {
            .global_asm => |asm_node| asm_node,
            else => continue,
        };
        const literal = tree.value_map.get(a.asm_str) orelse return c.fail(n, "invalid file-scope assembly string", .{});
        if (!literal.is(.bytes, tree.comp)) return c.fail(n, "expected a byte string for file-scope assembly", .{});
        const bytes = literal.toBytes(tree.comp);
        if (bytes.len == 0 or bytes[bytes.len - 1] != 0 or std.mem.findScalar(u8, bytes[0 .. bytes.len - 1], 0) != null)
            return c.fail(n, "embedded NUL in file-scope assembly", .{});
        try builder.module_asm.appendSlice(builder.gpa, bytes[0 .. bytes.len - 1]);
        try builder.module_asm.append(builder.gpa, 10);
    }
    try Aliases.declare(&c);
    for (tree.root_decls.items) |n| {
        // An alias refers to its target by assembler spelling, without a C
        // expression at which lookup() could request the definition.
        for (tree.attr_map.attrs(n)) |ref| switch (tree.attr_map.get(ref).args) {
            .alias => |target| try c.requireInline(target),
            else => {},
        };
        if (try Aliases.bindDeclaration(&c, n)) continue;
        switch (n.get(tree)) {
            .global_asm, .empty_decl, .static_assert, .typedef, .struct_decl, .union_decl, .enum_decl, .struct_forward_decl, .union_forward_decl, .enum_forward_decl => {},
            .variable => if (!Globals.canDeferExtern(tree, n)) try Globals.variable(&c, n, false),
            .function => |f| if (f.body) |body| {
                if (!c.canDeferInline(n)) try c.functionBody(n, body);
            },
            else => return c.unsupported(n),
        }
    }
    while (c.needed_inline.pop()) |n| try c.functionBody(n, n.get(tree).function.body.?);
    try Aliases.resolve(&c);
    // A reference or redeclaration can refresh the function's ABI attributes
    // during lowering. Add the guard after every definition has been resolved.
    var guarded = c.guarded_functions.keyIterator();
    while (guarded.next()) |idx| {
        var attrs = try idx.getAttributes(builder).toWip(builder);
        defer attrs.deinit(builder);
        try attrs.addFnAttr(.sspreq, builder);
        idx.setAttributes(try attrs.finish(builder), builder);
    }
}

const Context = struct {
    tree: *const Tree,
    b: *Builder,
    options: Options,
    debug_unit: ?Builder.Metadata = null,
    debug_scope: ?Builder.Metadata = null,
    debug_scope_path: []const u8 = "",
    w: *Wip = undefined,
    bindings: std.AutoHashMapUnmanaged(Node.Index, Builder.Value) = .empty,
    labels: std.StringHashMapUnmanaged(Block) = .empty,
    guarded_functions: std.AutoHashMapUnmanaged(Builder.Function.Index, void) = .empty,
    vla: Vla.State = .{},
    file_declarations: std.StringHashMapUnmanaged(std.ArrayList(Node.Index)) = .empty,
    inline_definitions: std.StringHashMapUnmanaged(Node.Index) = .empty,
    needed_inline: std.ArrayList(Node.Index) = .empty,
    compound_value: ?Builder.Value = null,
    terminated: bool = false,
    break_dest: ?Block = null,
    continue_dest: ?Block = null,
    current_switch: ?*Switch = null,

    pub fn fail(c: *Context, n: Node.Index, comptime fmt: []const u8, args: anytype) Error {
        const msg = std.fmt.allocPrint(c.tree.comp.gpa, fmt, args) catch return error.OutOfMemory;
        defer c.tree.comp.gpa.free(msg);
        const loc = c.tree.tokens.items(.loc)[n.tok(c.tree)];
        c.tree.comp.diagnostics.add(.{
            .text = msg,
            .kind = .@"fatal error",
            .location = loc.expand(c.tree.comp),
        }) catch |err| return err;
        return error.FatalError;
    }

    fn unsupported(c: *Context, n: Node.Index) Error {
        return c.fail(n, "C object emission does not support {s}", .{@tagName(n.get(c.tree))});
    }

    pub fn bind(c: *Context, n: Node.Index, ptr: Builder.Value) Error!void {
        try c.bindings.put(c.tree.comp.gpa, n, ptr);
    }

    pub fn lookup(c: *Context, n: Node.Index) Error!Builder.Value {
        if (c.bindings.get(n)) |v| return v;
        return switch (n.get(c.tree)) {
            .variable => |v| blk: {
                if (v.storage_class != .@"extern") return c.fail(n, "unbound C object in object emission", .{});
                try Globals.variable(c, n, false);
                break :blk c.bindings.get(n).?;
            },
            .function => |f| blk: {
                try c.requireInline(c.tree.tokSlice(f.name_tok));
                break :blk (try c.declareFunction(n)).toValue(c.b);
            },
            else => c.fail(n, "unbound C declaration in object emission: {s}", .{@tagName(n.get(c.tree))}),
        };
    }

    fn canDeferInline(c: *const Context, n: Node.Index) bool {
        const f = switch (n.get(c.tree)) {
            .function => |f| f,
            else => return false,
        };
        if (f.body == null or !f.static or !f.@"inline") return false;
        if (!c.onlyAdvisoryAttrs(n)) return false;
        if (c.file_declarations.get(c.tree.tokSlice(f.name_tok))) |prototypes| {
            for (prototypes.items) |p| if (!c.onlyAdvisoryAttrs(p)) return false;
        }
        return true;
    }

    // Retain declarations with emission-affecting attributes (for example,
    // used or constructor), including attributes on an earlier prototype.
    fn onlyAdvisoryAttrs(c: *const Context, n: Node.Index) bool {
        for (c.tree.attr_map.attrs(n)) |ref| switch (c.tree.attr_map.get(ref).args) {
            .unused, .deprecated, .warn_unused_result, .@"noinline" => {},
            else => return false,
        };
        return true;
    }

    fn requireInline(c: *Context, name: []const u8) Error!void {
        if (c.inline_definitions.fetchRemove(name)) |entry|
            try c.needed_inline.append(c.tree.comp.gpa, entry.value);
    }

    pub fn ty(c: *Context, qt: QualType, n: Node.Index) Error!Builder.Type {
        if (c.options.strict_fp) if (qt.get(c.tree.comp, .float)) |f| switch (f.bits(c.tree.comp)) {
            32, 64, 80 => {},
            else => return c.fail(n, "unsupported floating-point width in the requested rounding environment", .{}),
        };
        return switch (qt.base(c.tree.comp).type) {
            .void => .void,
            .bool => .i1,
            .complex => |element| blk: {
                const fp = element.get(c.tree.comp, .float) orelse return c.fail(n, "unsupported complex C element type", .{});
                if (fp != .float and fp != .double and fp.bits(c.tree.comp) != 80) return c.fail(n, "unsupported complex C element type", .{});
                break :blk try c.b.arrayType(2, try c.ty(element, n));
            },
            .int => |i| c.b.intType(i.bits(c.tree.comp)),
            .pointer => c.b.ptrType(.default),
            .float => |f| switch (f.bits(c.tree.comp)) {
                32 => .float,
                64 => .double,
                80 => .x86_fp80,
                else => c.fail(n, "unsupported C floating-point type", .{}),
            },
            .@"enum" => |e| c.ty(e.tag orelse return c.fail(n, "incomplete enum", .{}), n),
            .array => |a| switch (a.len) {
                .fixed, .static => |len| c.b.arrayType(len, try c.ty(a.elem, n)),
                else => c.fail(n, "unsupported incomplete or variably sized C array", .{}),
            },
            .@"struct", .@"union" => Abi.recordType(c, qt, n),
            .func => |f| (try Abi.signature(c, f, n)).ty,
            else => |t| c.fail(n, "unsupported C object type {s}", .{@tagName(t)}),
        };
    }

    fn declareFunction(c: *Context, n: Node.Index) Error!Builder.Function.Index {
        const f = n.get(c.tree).function;
        if (f.identifier_list) return c.fail(n, "unsupported named K&R function parameters", .{});
        const func = f.qt.base(c.tree.comp).type.func;
        const signature = try Abi.signature(c, func, n);
        const name = try c.b.strtabString(c.tree.tokSlice(f.name_tok));
        const idx = if (c.b.getGlobal(name)) |existing| switch (existing.ptrConst(c.b).kind) {
            .function => |idx| if (idx.typeOf(c.b) == signature.ty) idx else return c.fail(n, "incompatible C function redeclaration", .{}),
            else => return c.fail(n, "C function conflicts with an existing object", .{}),
        } else try c.b.addFunction(signature.ty, name, .default);
        // A later extern declaration inherits internal linkage from a visible static one.
        const g = idx.ptr(c.b).global;
        var no_return = c.tree.attr_map.hasAttribute(n, .noreturn);
        var no_inline = c.tree.attr_map.hasAttribute(n, .@"noinline");
        var returns_twice = c.tree.attr_map.hasAttribute(n, .returns_twice);
        for (idx.getAttributes(c.b).func(c.b).slice(c.b)) |attr| {
            if (attr.getKind(c.b) == .noreturn) no_return = true;
            if (attr.getKind(c.b) == .@"noinline") no_inline = true;
            if (attr.getKind(c.b) == .returns_twice) returns_twice = true;
        }
        if (c.file_declarations.get(c.tree.tokSlice(f.name_tok))) |decls| {
            for (decls.items) |decl| {
                const proto = decl.get(c.tree).function;
                no_return = no_return or c.tree.attr_map.hasAttribute(decl, .noreturn);
                no_inline = no_inline or c.tree.attr_map.hasAttribute(decl, .@"noinline");
                returns_twice = returns_twice or c.tree.attr_map.hasAttribute(decl, .returns_twice);
                try Globals.applySymbolAttrs(c, decl, g, proto.static, f.body != null);
            }
        }
        try Globals.applySymbolAttrs(c, n, g, f.static or g.ptrConst(c.b).linkage == .internal, f.body != null);
        if (no_return or no_inline or returns_twice or c.options.strict_fp) {
            var attrs = try signature.attrs.toWip(c.b);
            defer attrs.deinit(c.b);
            if (no_return) try attrs.addFnAttr(.noreturn, c.b);
            if (no_inline) try attrs.addFnAttr(.@"noinline", c.b);
            if (returns_twice) try attrs.addFnAttr(.returns_twice, c.b);
            if (c.options.strict_fp) try attrs.addFnAttr(.strictfp, c.b);
            idx.setAttributes(try attrs.finish(c.b), c.b);
        } else idx.setAttributes(signature.attrs, c.b);
        try c.bind(n, idx.toValue(c.b));
        return idx;
    }

    fn functionBody(c: *Context, n: Node.Index, body: Node.Index) Error!void {
        const f = n.get(c.tree).function;
        if (f.@"inline" and !f.static) return c.fail(n, "external inline definition is unsupported", .{});
        const idx = try c.declareFunction(n);
        var wip = try Wip.init(c.b, .{ .function = idx, .strip = !c.options.debug_lines });
        defer wip.deinit();
        c.w = &wip;
        defer c.vla.deinit(c.tree.comp.gpa);
        if (c.options.stack_protector_all) try c.requireStackGuard(n, "all function definitions");
        c.labels.clearRetainingCapacity();
        c.enter(try wip.block(0, "entry"));
        if (c.options.debug_lines) try Debug.function(c, n, idx);
        const signature = f.qt.base(c.tree.comp).type.func;
        try Abi.parameters(c, signature, n);
        for (signature.params) |p| _ = try Vla.captureType(c, p.qt);
        try c.statement(body);
        const end_cursor = c.w.cursor;
        const ended = c.terminated;
        try Vla.finish(c);
        c.w.cursor = end_cursor;
        c.terminated = ended;
        if (!c.terminated) {
            // Both branches of a final if/else may already have returned.
            // All targets, including backward gotos, are known at this point.
            const last = wip.cursor.block;
            if (last != .entry and last.ptr(&wip).branches == 0) {
                _ = try wip.@"unreachable"();
            } else if (idx.typeOf(c.b).functionReturn(c.b) == .void) {
                _ = try wip.retVoid();
            } else {
                _ = try wip.ret(try c.b.undefValue(idx.typeOf(c.b).functionReturn(c.b)));
            }
        }
        for (wip.blocks.items) |*bb| bb.incoming = bb.branches;
        try wip.finish();
    }

    pub fn localSlot(c: *Context, n: Node.Index, qt: QualType) Error!Builder.Value {
        const ptr = try c.tempSlot(n, qt);
        try c.bind(n, ptr);
        return ptr;
    }

    pub fn tempSlot(c: *Context, n: Node.Index, qt: QualType) Error!Builder.Value {
        if (c.options.stack_protector_strong and c.containsArray(qt))
            try c.requireStackGuard(n, "automatic arrays");
        // Hoist the storage to entry so a goto can bypass its initialization
        // without also bypassing the address definition.
        const saved = c.w.cursor;
        const alignment = c.tree.attr_map.requestedAlignment(n, c.tree.comp) orelse qt.alignof(c.tree.comp);
        c.w.cursor = .{ .block = .entry };
        const ptr = try c.w.alloca(.normal, try c.ty(qt, n), .none, .fromByteUnits(alignment), .default, "");
        c.w.cursor = saved;
        if (saved.block == .entry) c.w.cursor.instruction += 1;
        return ptr;
    }

    pub fn requireStackGuard(c: *Context, n: Node.Index, comptime reason: []const u8) Error!void {
        if (!c.options.emit_required_stack_guards)
            return c.fail(n, "strong stack protection for " ++ reason ++ " is unsupported", .{});
        try c.guarded_functions.put(c.tree.comp.gpa, c.w.function, {});
    }

    fn containsArray(c: *Context, qt: QualType) bool {
        switch (qt.base(c.tree.comp).type) {
            .array => return true,
            .@"struct", .@"union" => |record| for (record.fields) |field| {
                if (c.containsArray(field.qt)) return true;
            },
            else => {},
        }
        return false;
    }

    pub fn enter(c: *Context, block: Block) void {
        c.w.cursor = .{ .block = block };
        c.terminated = false;
    }

    fn jump(c: *Context, dest: Block) Error!void {
        if (!c.terminated) _ = try c.w.br(dest);
        c.terminated = true;
    }

    fn label(c: *Context, tok: Tree.TokenIndex) Error!Block {
        const name = c.tree.tokSlice(tok);
        const gop = try c.labels.getOrPut(c.tree.comp.gpa, name);
        if (!gop.found_existing) gop.value_ptr.* = try c.w.block(0, name);
        return gop.value_ptr.*;
    }

    pub fn condition(c: *Context, n: Node.Index, yes: Block, no: Block) Error!void {
        switch (n.get(c.tree)) {
            .paren_expr => |u| return c.condition(u.operand, yes, no),
            .bool_not_expr => |u| return c.condition(u.operand, no, yes),
            .bool_and_expr => |bin| {
                const rhs = try c.w.block(0, "and.rhs");
                try c.condition(bin.lhs, rhs, no);
                c.enter(rhs);
                try c.condition(bin.rhs, yes, no);
            },
            .bool_or_expr => |bin| {
                const rhs = try c.w.block(0, "or.rhs");
                try c.condition(bin.lhs, yes, rhs);
                c.enter(rhs);
                try c.condition(bin.rhs, yes, no);
            },
            else => _ = try c.w.brCond(try Expr.truth(c, n), yes, no, .none),
        }
        c.terminated = true;
    }

    fn statement(c: *Context, n: Node.Index) Error!void {
        const node = n.get(c.tree);
        if (c.terminated and node != .labeled_stmt) c.enter(try c.w.block(0, "unreachable.cont"));
        if (c.options.debug_lines) try Debug.location(c, n);
        switch (node) {
            .asm_stmt => |node_asm| try @import("llvm_asm.zig").statement(c, n, node_asm),
            .compound_stmt => |block| {
                const depth = c.vla.active.items.len;
                defer c.vla.active.shrinkRetainingCapacity(depth);
                for (block.body) |child| try c.statement(child);
                try Vla.leave(c, n, depth);
            },
            .decl_stmt => |decl| for (decl.decls) |child| try c.statement(child),
            .typedef => |td| _ = try Vla.declaration(c, n, td.qt, false),
            .empty_decl, .static_assert, .null_stmt, .struct_decl, .union_decl, .enum_decl, .struct_forward_decl, .union_forward_decl, .enum_forward_decl => {},
            .variable => |v| {
                const automatic = v.storage_class != .static and v.storage_class != .@"extern";
                const vla_slot = try Vla.declaration(c, n, v.qt, automatic);
                if (!automatic) {
                    return Globals.variable(c, n, v.storage_class == .static);
                }
                if (v.thread_local) return c.unsupported(n);
                for (c.tree.attr_map.attrs(n)) |ref| switch (c.tree.attr_map.get(ref).args) {
                    .alignment, .unused, .deprecated => {},
                    .asm_label => if (v.storage_class != .register) return c.fail(n, "GNU asm label on a local requires register storage", .{}),
                    else => |attr| return c.fail(n, "unsupported local variable attribute {s}", .{@tagName(attr)}),
                };
                const ptr = if (vla_slot) |dynamic| blk: {
                    if (v.initializer != null) return c.fail(n, "initialized variable length C array is unsupported", .{});
                    try c.bind(n, dynamic);
                    break :blk dynamic;
                } else try c.localSlot(n, v.qt);
                if (v.initializer) |init| try c.initialize(ptr, v.qt, init);
            },
            .return_stmt => |ret| {
                switch (ret.operand) {
                    .expr => |expr| {
                        const val = try Expr.value(c, expr);
                        if (ret.return_qt.base(c.tree.comp).type == .void) {
                            _ = try c.w.retVoid();
                        } else if (Abi.storedAggregate(ret.return_qt, c.tree.comp)) {
                            try Abi.ret(c, n, ret.return_qt, val);
                        } else _ = try c.w.ret(val);
                    },
                    .implicit => |is_main| {
                        const t = c.w.function.typeOf(c.b).functionReturn(c.b);
                        if (t == .void) {
                            _ = try c.w.retVoid();
                        } else _ = try c.w.ret(if (is_main) try c.b.zeroInitValue(t) else try c.b.undefValue(t));
                    },
                    .none => {
                        if (ret.return_qt.base(c.tree.comp).type != .void) return c.fail(n, "missing C return value", .{});
                        _ = try c.w.retVoid();
                    },
                }
                c.terminated = true;
            },
            .if_stmt => |s| {
                const yes = try c.w.block(0, "if.then");
                const end = try c.w.block(0, "if.end");
                const no = if (s.else_body != null) try c.w.block(0, "if.else") else end;
                try c.condition(s.cond, yes, no);
                c.enter(yes);
                try c.scopedStatement(s.then_body);
                try c.jump(end);
                if (s.else_body) |other| {
                    c.enter(no);
                    try c.scopedStatement(other);
                    try c.jump(end);
                }
                c.enter(end);
            },
            .labeled_stmt => |s| {
                const dest = try c.label(s.label_tok);
                try c.jump(dest);
                try Vla.label(c, dest);
                c.enter(dest);
                try c.statement(s.body);
            },
            .goto_stmt => |s| try Vla.go(c, n, try c.label(s.label_tok)),
            .switch_stmt => |s| try c.switchStatement(s),
            .case_stmt => |s| {
                const sw = c.current_switch orelse return c.unsupported(n);
                if (c.vla.active.items.len != c.vla.switch_depth) return c.fail(n, "case enters the scope of a variably modified C declaration", .{});
                if (s.end != null) return c.fail(n, "unsupported GNU case range", .{});
                const dest = try c.w.block(0, "switch.case");
                try sw.cases.append(c.tree.comp.gpa, .{
                    .value = try Globals.initializer(c, s.start, sw.qt),
                    .dest = dest,
                });
                try c.jump(dest);
                c.enter(dest);
                try c.statement(s.body);
            },
            .default_stmt => |s| {
                const sw = c.current_switch orelse return c.unsupported(n);
                if (c.vla.active.items.len != c.vla.switch_depth) return c.fail(n, "default enters the scope of a variably modified C declaration", .{});
                const dest = try c.w.block(0, "switch.default");
                sw.default = dest;
                try c.jump(dest);
                c.enter(dest);
                try c.statement(s.body);
            },
            .while_stmt => |s| try c.loop(s.cond, null, s.body, false),
            .do_while_stmt => |s| try c.loop(s.cond, null, s.body, true),
            .for_stmt => |s| {
                const depth = c.vla.active.items.len;
                defer c.vla.active.shrinkRetainingCapacity(depth);
                if (s.init) |init| try c.statement(init);
                try c.loop(s.cond, s.incr, s.body, false);
                try Vla.leave(c, n, depth);
            },
            .break_stmt => {
                try Vla.leave(c, n, c.vla.break_depth);
                try c.jump(c.break_dest orelse return c.unsupported(n));
            },
            .continue_stmt => {
                try Vla.leave(c, n, c.vla.continue_depth);
                try c.jump(c.continue_dest orelse return c.unsupported(n));
            },
            else => _ = try Expr.value(c, n),
        }
    }

    fn scopedStatement(c: *Context, n: Node.Index) Error!void {
        const depth = c.vla.active.items.len;
        defer c.vla.active.shrinkRetainingCapacity(depth);
        try c.statement(n);
        try Vla.leave(c, n, depth);
    }

    fn subobjectType(qt: QualType, access: Builder.MemoryAccessKind) QualType {
        var result = qt;
        result.@"volatile" = result.@"volatile" or access == .@"volatile";
        return result;
    }

    fn containsVolatile(c: *Context, qt: QualType) bool {
        const base = qt.base(c.tree.comp);
        if (qt.@"volatile" or base.qt.@"volatile") return true;
        switch (base.type) {
            .array => |a| return c.containsVolatile(a.elem),
            .@"struct", .@"union" => |r| for (r.fields) |field| {
                if (c.containsVolatile(field.qt)) return true;
            },
            else => {},
        }
        return false;
    }

    fn zeroElements(c: *Context, slot: Builder.Value, elem: QualType, count: u64, n: Node.Index, access: Builder.MemoryAccessKind) Error!void {
        const comp = c.tree.comp;
        const bytes = count * elem.sizeof(comp);
        if (bytes == 0) return;
        const elem_ty = try c.ty(elem, n);
        const elem_qt = subobjectType(elem, access);
        if (count == 1 and !elem_ty.isAggregate(c.b)) return c.initialize(slot, elem_qt, n);
        if (access == .normal and !c.containsVolatile(elem)) {
            _ = try c.w.callMemSet(slot, .fromByteUnits(elem.alignof(comp)), try c.b.intValue(.i8, 0), try c.b.intValue(.i64, bytes), .normal, false);
            return;
        }
        // A volatile subobject must be initialized at its C access width.
        // Keep emitted IR bounded even for large or nested volatile arrays.
        if (count == 1) return c.initialize(slot, elem_qt, n);
        const start = c.w.cursor.block;
        const body = try c.w.block(2, "array.init");
        const end = try c.w.block(0, "array.end");
        _ = try c.w.br(body);
        c.enter(body);
        const i = try c.w.phi(.i64, "");
        const ptr = try c.w.gep(.normal, elem_ty, slot, &.{i.toValue()}, "");
        try c.initialize(ptr, elem_qt, n);
        const next = try c.w.bin(.add, i.toValue(), try c.b.intValue(.i64, 1), "");
        const more = try c.w.icmp(.ne, next, try c.b.intValue(.i64, count), "");
        const back = c.w.cursor.block;
        _ = try c.w.brCond(more, body, end, .none);
        i.finish(&.{ try c.b.intValue(.i64, 0), next }, &.{ start, back }, c.w);
        c.enter(end);
    }

    pub fn initialize(c: *Context, slot: Builder.Value, qt: QualType, n: Node.Index) Error!void {
        const comp = c.tree.comp;
        const node = n.get(c.tree);
        const implicit = node == .default_init_expr or node == .array_filler_expr;
        const access: Builder.MemoryAccessKind = if (qt.@"volatile" or qt.base(comp).qt.@"volatile") .@"volatile" else .normal;
        const alignment = Builder.Alignment.fromByteUnits(qt.alignof(comp));
        if (qt.get(comp, .complex)) |elem| {
            const complex = @import("llvm_complex.zig");
            if (implicit) {
                const zero = try c.b.zeroInitValue(try c.ty(elem, n));
                try complex.write(c, n, qt, slot, .{ .real = zero, .imag = zero }, access);
            } else {
                const val = try Expr.value(c, n);
                try complex.write(c, n, qt, slot, try complex.read(c, n, qt, val, .normal), access);
            }
            return;
        }
        if (qt.getRecord(comp)) |r| {
            if (qt.is(comp, .@"union") and (node == .union_init_expr or implicit)) {
                var initialized: u64 = 0;
                const active = blk: {
                    if (node == .union_init_expr) break :blk if (node.union_init_expr.initializer != null) @as(?usize, node.union_init_expr.field_index) else null;
                    // Implicit union initialization selects the first named
                    // member, including its observable volatile accesses.
                    if (c.containsVolatile(qt)) for (r.fields, 0..) |field, i| {
                        if (field.bit_width == .null or field.name_tok != 0) break :blk i;
                    };
                    break :blk null;
                };
                if (active) |i| {
                    const child = if (node == .union_init_expr) node.union_init_expr.initializer.? else n;
                    const field = r.fields[i];
                    if (try Bits.location(c, qt, i, n)) |loc| {
                        initialized = try Bits.initializeUnion(c, loc, child, slot, access);
                    } else {
                        try c.initialize(slot, subobjectType(field.qt, access), child);
                        initialized = field.qt.sizeof(comp);
                    }
                }
                const size = qt.sizeof(comp);
                if (initialized < size) {
                    const tail = if (initialized == 0) slot else try c.w.gep(.normal, .i8, slot, &.{try c.b.intValue(.i64, initialized)}, "");
                    if (implicit and access == .@"volatile") {
                        try c.zeroElements(tail, .uchar, size - initialized, n, access);
                    } else {
                        _ = try c.w.callMemSet(tail, if (initialized == 0) alignment else .fromByteUnits(1), try c.b.intValue(.i8, 0), try c.b.intValue(.i64, size - initialized), access, false);
                    }
                }
            } else if (node == .struct_init_expr or implicit) {
                const items = if (node == .struct_init_expr) node.struct_init_expr.items else null;
                if (items) |list| if (r.fields.len != list.len) return c.fail(n, "invalid C struct initializer", .{});
                var i: usize = 0;
                while (i < r.fields.len) {
                    const field = r.fields[i];
                    if (field.bit_width != .null) {
                        i = try Bits.initialize(c, qt, r.fields, items, i, slot, access, n);
                        continue;
                    }
                    const item = if (items) |list| list[i] else n;
                    if (Bits.flexible(c, field.qt)) {
                        if (items != null and item.get(c.tree) != .default_init_expr) return c.fail(item, "unsupported initialized flexible array member", .{});
                    } else try c.initialize(try Abi.memberAt(c, slot, field), subobjectType(field.qt, access), item);
                    i += 1;
                }
            } else try Abi.copy(c, n, qt, slot, try Expr.value(c, n));
            return;
        }
        if (implicit) if (qt.get(comp, .array)) |array| {
            const count = qt.arrayLen(comp) orelse return c.fail(n, "implicit initialization requires a fixed-size C array", .{});
            return c.zeroElements(slot, array.elem, count, n, access);
        };
        if (node == .array_init_expr) {
            const array = qt.get(comp, .array) orelse return c.unsupported(n);
            const elem_ty = try c.ty(array.elem, n);
            const count = (try c.ty(qt, n)).aggregateLen(c.b);
            var index: u64 = 0;
            for (node.array_init_expr.items) |item| {
                const child = item.get(c.tree);
                const len = if (child == .array_filler_expr) child.array_filler_expr.count else 1;
                if (len > count - index) return c.fail(item, "invalid local C array initializer", .{});
                if (len == 0) continue;
                const ptr = try c.w.gep(.normal, elem_ty, slot, &.{try c.b.intValue(.i64, index)}, "");
                if (child == .array_filler_expr) {
                    try c.zeroElements(ptr, array.elem, len, item, access);
                } else try c.initialize(ptr, subobjectType(array.elem, access), item);
                index += len;
            }
            if (index != count) return c.fail(n, "incomplete local C array initializer", .{});
            return;
        }
        if (node == .string_literal_expr and qt.is(comp, .array)) {
            const init = try Globals.initializer(c, n, qt);
            const name = try c.b.strtabStringFmt(".aro.array.init.{d}", .{@backingInt(n)});
            const obj = try c.b.addVariable(name, init.typeOf(c.b), .default);
            obj.ptr(c.b).global.setLinkage(.private, c.b);
            obj.setMutability(.constant, c.b);
            try obj.setInitializer(init, c.b);
            _ = try c.w.callMemCpy(slot, alignment, obj.toValue(c.b), .fromByteUnits(1), try c.b.intValue(.i64, qt.sizeof(comp)), access, false);
            return;
        }
        const val = if (implicit)
            try c.b.zeroInitValue(try c.ty(qt, n))
        else
            try Expr.value(c, n);
        const stored = if (qt.is(comp, .bool)) try c.w.cast(.zext, val, .i8, "") else val;
        _ = try c.w.store(access, stored, slot, alignment);
    }

    fn switchStatement(c: *Context, s: Node.SwitchStmt) Error!void {
        const val = try Expr.value(c, s.cond);
        const from = c.w.cursor.block;
        const end = try c.w.block(0, "switch.end");
        const saved_break = c.break_dest;
        const saved_switch = c.current_switch;
        const break_depth = c.vla.break_depth;
        const switch_depth = c.vla.switch_depth;
        var sw: Switch = .{ .qt = s.cond.qt(c.tree) };
        defer sw.cases.deinit(c.tree.comp.gpa);
        defer {
            c.break_dest = saved_break;
            c.current_switch = saved_switch;
            c.vla.break_depth = break_depth;
            c.vla.switch_depth = switch_depth;
        }
        c.current_switch = &sw;
        c.break_dest = end;
        c.vla.break_depth = c.vla.active.items.len;
        c.vla.switch_depth = c.vla.active.items.len;
        // Code before the first case can only be entered through a C label.
        // Discover the cases as we lower the body (nested switches own theirs).
        c.enter(try c.w.block(0, "switch.preamble"));
        try c.scopedStatement(s.body);
        try c.jump(end);
        c.w.cursor = .{ .block = from, .instruction = @intCast(from.ptrConst(c.w).instructions.items.len) };
        if (c.options.debug_lines) try Debug.location(c, s.cond);
        var inst = try c.w.@"switch"(val, sw.default orelse end, @intCast(sw.cases.items.len), .none);
        for (sw.cases.items) |case| try inst.addCase(case.value, case.dest, c.w);
        inst.finish(c.w);
        c.enter(end);
    }

    fn loop(c: *Context, cond: ?Node.Index, incr: ?Node.Index, body: Node.Index, do_first: bool) Error!void {
        const test_block = try c.w.block(0, "loop.cond");
        const body_block = try c.w.block(0, "loop.body");
        const end = try c.w.block(0, "loop.end");
        const advance = if (incr != null) try c.w.block(0, "loop.incr") else test_block;
        const saved_break = c.break_dest;
        const saved_continue = c.continue_dest;
        const break_depth = c.vla.break_depth;
        const continue_depth = c.vla.continue_depth;
        defer {
            c.break_dest = saved_break;
            c.continue_dest = saved_continue;
            c.vla.break_depth = break_depth;
            c.vla.continue_depth = continue_depth;
        }
        c.break_dest = end;
        c.continue_dest = advance;
        c.vla.break_depth = c.vla.active.items.len;
        c.vla.continue_depth = c.vla.active.items.len;
        try c.jump(if (do_first) body_block else test_block);
        c.enter(test_block);
        if (cond) |expr| try c.condition(expr, body_block, end) else try c.jump(body_block);
        c.enter(body_block);
        try c.scopedStatement(body);
        try c.jump(advance);
        if (incr) |expr| {
            c.enter(advance);
            _ = try Expr.value(c, expr);
            try c.jump(test_block);
        }
        c.enter(end);
    }
};
