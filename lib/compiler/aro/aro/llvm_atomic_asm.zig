//! x86-64 GNU asm with an explicitly declared register result and memory
//! operand. Keep the compiler memory clobber alongside the hardware RMW.
const std = @import("std");
const B = std.zig.llvm.Builder;
const Tree = @import("Tree.zig");
const Expr = @import("llvm_expr.zig");
const Asm = @import("llvm_asm.zig");
const N = Tree.Node.Index;
const Error = @import("Compilation.zig").Error;

pub const Operation = enum { compare_exchange, exchange, fetch_add, bit_and, bit_or, increment32, decrement32, fenced_store32 };

pub fn parse(template: []const u8) ?Operation {
    if (std.mem.eql(u8, template, "mov %1, %0 ; lock ; orl $0,(%%rsp)")) return .fenced_store32;
    const space = " \t\r\n";
    var insn = template;
    const locked = std.mem.startsWith(u8, insn, "lock");
    if (locked) {
        insn = std.mem.trimStart(u8, insn[4..], space);
        if (insn.len == 0 or insn[0] != ';') return null;
        insn = std.mem.trimStart(u8, insn[1..], space);
    }
    const split = std.mem.findAny(u8, insn, space) orelse return null;
    const mnemonic = insn[0..split];
    const op: Operation = if (locked and std.mem.eql(u8, mnemonic, "cmpxchg"))
        .compare_exchange
    else if (locked and std.mem.eql(u8, mnemonic, "xadd"))
        .fetch_add
    else if (!locked and std.mem.eql(u8, mnemonic, "xchg"))
        .exchange
    else if (locked and std.mem.eql(u8, mnemonic, "and"))
        .bit_and
    else if (locked and std.mem.eql(u8, mnemonic, "or"))
        .bit_or
    else if (locked and std.mem.eql(u8, mnemonic, "incl"))
        .increment32
    else if (locked and std.mem.eql(u8, mnemonic, "decl"))
        .decrement32
    else
        return null;
    var operands = std.mem.splitScalar(u8, insn[split..], ',');
    const first = std.mem.trim(u8, operands.next().?, space);
    if (op == .increment32 or op == .decrement32)
        return if (std.mem.eql(u8, first, "%0") and operands.next() == null) op else null;
    const second = std.mem.trim(u8, operands.next() orelse return null, space);
    const logical = op == .bit_and or op == .bit_or;
    const src = if (logical) "%1" else if (op == .compare_exchange) "%3" else "%0";
    if (!std.mem.eql(u8, first, src) or !std.mem.eql(u8, second, if (logical) "%0" else "%1") or operands.next() != null) return null;
    return op;
}

fn requireConstraint(c: anytype, operand: anytype, expected: []const u8) Error!void {
    if (!std.mem.eql(u8, try Asm.literal(c, operand.constraint), expected))
        return c.fail(operand.constraint, "unsupported atomic GNU asm constraint; expected {s}", .{expected});
}

fn memoryClobber(c: anytype) Error!void {
    const ty = try c.b.fnType(.void, &.{}, .normal);
    _ = try c.w.callAsm(.none, ty, .{ .sideeffect = true }, try c.b.string(""), try c.b.string("~{memory},~{dirflag},~{fpsr},~{flags}"), &.{}, "");
}

fn naturallyAligned(c: anytype, n: N, bytes: u32) bool {
    if (n.qt(c.tree).alignof(c.tree.comp) < bytes or c.tree.bitfieldWidth(n, false) != null) return false;
    return switch (n.get(c.tree)) {
        .paren_expr => |p| naturallyAligned(c, p.operand, bytes),
        .member_access_expr, .member_access_ptr_expr => |member| blk: {
            const indirect = n.get(c.tree) == .member_access_ptr_expr;
            const base = member.base.qt(c.tree);
            const parent = if (indirect) base.childType(c.tree.comp) else base;
            const record = parent.getRecord(c.tree.comp) orelse break :blk false;
            if (parent.alignof(c.tree.comp) < bytes or
                record.fields[member.member_index].layout.offset_bits % (@as(u64, bytes) * 8) != 0) break :blk false;
            break :blk indirect or naturallyAligned(c, member.base, bytes);
        },
        .deref_expr, .decl_ref_expr, .array_access_expr => true,
        else => false,
    };
}

pub fn lower(c: anytype, n: N, asm_node: Tree.Node.AsmStmt, op: Operation) Error!void {
    var memory = false;
    var cc = false;
    for (asm_node.clobbers) |clobber| {
        const spelling = try Asm.literal(c, clobber);
        const flag = if (std.mem.eql(u8, spelling, "memory")) &memory else if (std.mem.eql(u8, spelling, "cc")) &cc else return c.fail(clobber, "unsupported atomic GNU asm clobber '{s}'", .{spelling});
        if (flag.*) return c.fail(clobber, "duplicate atomic GNU asm clobber", .{});
        flag.* = true;
    }
    if (!memory) return c.fail(n, "atomic GNU asm requires a memory clobber", .{});
    switch (op) {
        .bit_and, .bit_or, .increment32, .decrement32, .fenced_store32 => return memoryUpdate(c, n, asm_node, op),
        else => {},
    }
    const compare = op == .compare_exchange;
    if (asm_node.outputs.len != 2 or asm_node.inputs.len != (if (compare) @as(usize, 2) else 1))
        return c.fail(n, "atomic GNU asm requires matching register and memory operands", .{});
    const reg = asm_node.outputs[0];
    const mem = asm_node.outputs[1];
    try requireConstraint(c, reg, if (compare) "=a" else "=r");
    try requireConstraint(c, mem, "=m");
    try requireConstraint(c, asm_node.inputs[0], if (compare) "a" else "0");
    if (compare) try requireConstraint(c, asm_node.inputs[1], "r");
    const qt = mem.expr.qt(c.tree);
    const ty = try c.ty(qt, mem.expr);
    if (ty != .i32 and ty != .i64 and !(ty == .ptr and op != .fetch_add))
        return c.fail(mem.expr, "atomic GNU asm requires a 32/64-bit integer or pointer exchange", .{});
    const bytes: u32 = if (ty == .i32) 4 else 8;
    if (!naturallyAligned(c, mem.expr, bytes)) return c.fail(mem.expr, "unsupported unaligned or non-addressable atomic GNU asm memory operand", .{});
    if (try c.ty(reg.expr.qt(c.tree), reg.expr) != ty)
        return c.fail(reg.expr, "atomic GNU asm result and memory types must agree", .{});
    for (asm_node.inputs) |input| if (try c.ty(input.expr.qt(c.tree), input.expr) != ty)
        return c.fail(input.expr, "atomic GNU asm input and memory types must agree", .{});

    // Compute each C operand once, before any register output is written.
    const output = try Expr.address(c, reg.expr);
    const ptr = try Expr.address(c, mem.expr);
    const v = try Expr.value(c, asm_node.inputs[0].expr);
    const alignment = B.Alignment.fromByteUnits(bytes);
    const old = if (compare) old: {
        const desired = try Expr.value(c, asm_node.inputs[1].expr);
        try memoryClobber(c);
        const pair = try c.w.cmpxchg(.strong, .@"volatile", ptr, v, desired, .system, .seq_cst, .seq_cst, alignment, "");
        break :old try c.w.extractValue(pair, &.{0}, "");
    } else old: {
        try memoryClobber(c);
        break :old try c.w.atomicrmw(.@"volatile", if (op == .fetch_add) .add else .xchg, ptr, v, .system, .seq_cst, alignment, "");
    };
    try memoryClobber(c);
    try Expr.store(c, reg.expr, output, old);
}

fn memoryUpdate(c: anytype, n: N, asm_node: Tree.Node.AsmStmt, op: Operation) Error!void {
    if (asm_node.outputs.len != 1 or asm_node.inputs.len != 1)
        return c.fail(n, "atomic memory update requires one output and one input", .{});
    const output = asm_node.outputs[0];
    const input = asm_node.inputs[0];
    const unary = op == .increment32 or op == .decrement32;
    try requireConstraint(c, output, "=m");
    try requireConstraint(c, input, if (unary) "m" else "r");
    const ty = try c.ty(output.expr.qt(c.tree), output.expr);
    if ((ty != .i32 and (unary or op == .fenced_store32 or ty != .i64)) or try c.ty(input.expr.qt(c.tree), input.expr) != ty)
        return c.fail(n, "unsupported x86 atomic memory update operand width", .{});
    const bytes: u32 = if (ty == .i32) 4 else 8;
    if (!naturallyAligned(c, output.expr, bytes)) return c.fail(output.expr, "unsupported unaligned atomic memory update", .{});
    const ptr = try Expr.address(c, output.expr);
    const operand = if (unary) operand: {
        // The GNU "m" input supplies an address. Its C expression must be
        // evaluated, but this instruction reads the memory addressed by %0.
        const node = input.expr.get(c.tree);
        const source = if (node == .cast and node.cast.kind == .lval_to_rval) node.cast.operand else input.expr;
        _ = try Expr.address(c, source);
        break :operand try c.b.intValue(.i32, 1);
    } else try Expr.value(c, input.expr);
    try memoryClobber(c);
    if (op == .fenced_store32) {
        // Plain aligned MOV followed by the actual locked zero-OR on the
        // stack. Preserve both memory accesses and the compiler clobber.
        _ = try c.w.storeAtomic(.@"volatile", operand, ptr, .system, .monotonic, .fromByteUnits(4));
        const fn_ty = try c.b.fnType(.void, &.{}, .normal);
        _ = try c.w.callAsm(.none, fn_ty, .{ .sideeffect = true }, try c.b.string("lock; orl $$0,(%rsp)"), try c.b.string("~{memory},~{dirflag},~{fpsr},~{flags}"), &.{}, "");
        return;
    }
    _ = try c.w.atomicrmw(.@"volatile", switch (op) {
        .increment32 => .add,
        .decrement32 => .sub,
        .bit_and => .@"and",
        .bit_or => .@"or",
        else => unreachable,
    }, ptr, operand, .system, .seq_cst, .fromByteUnits(bytes), "");
    try memoryClobber(c);
}
