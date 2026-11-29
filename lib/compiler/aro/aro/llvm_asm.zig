//! GNU assembly statements whose full typed operand contract can be carried
//! through the SDK's x86-64 object provider.
const std = @import("std");
const B = std.zig.llvm.Builder;
const Tree = @import("Tree.zig");
const Expr = @import("llvm_expr.zig");
const Error = @import("Compilation.zig").Error;
const N = Tree.Node.Index;

pub fn literal(c: anytype, n: N) Error![]const u8 {
    if (n.get(c.tree) != .string_literal_expr) return c.fail(n, "expected a narrow C string in GNU asm", .{});
    const v = c.tree.value_map.get(n) orelse return c.fail(n, "missing GNU asm string", .{});
    const bytes = v.toBytes(c.tree.comp);
    if (bytes.len == 0 or bytes[bytes.len - 1] != 0 or std.mem.indexOfScalar(u8, bytes[0 .. bytes.len - 1], 0) != null)
        return c.fail(n, "embedded NUL in GNU asm string", .{});
    return bytes[0 .. bytes.len - 1];
}

/// A local register declaration only binds the hardware register when an
/// extended asm operand uses it. Keep its ordinary initialized C value in
/// a local slot until that point.
pub fn registerName(c: anytype, decl: N) ?[]const u8 {
    const v = switch (decl.get(c.tree)) {
        .variable => |v| v,
        else => return null,
    };
    if (v.storage_class != .register) return null;
    for (c.tree.attr_map.attrs(decl)) |ref| switch (c.tree.attr_map.get(ref).args) {
        .asm_label => |a| {
            const bytes = a.name.toBytes(c.tree.comp);
            return if (bytes.len > 0 and bytes[bytes.len - 1] == 0) bytes[0 .. bytes.len - 1] else bytes;
        },
        else => {},
    };
    return null;
}

fn fixedInput(c: anytype, input: N, name: []const u8) Error!B.Value {
    var n = input;
    while (true) switch (n.get(c.tree)) {
        .paren_expr => |p| n = p.operand,
        .cast => |p| if (p.kind == .lval_to_rval) {
            n = p.operand;
        } else break,
        .decl_ref_expr => |r| {
            if (registerName(c, r.decl)) |reg| if (std.mem.eql(u8, reg, name))
                return Expr.load(c, n, try c.lookup(r.decl));
            break;
        },
        else => break,
    };
    return c.fail(input, "GNU asm syscall requires a local register bound to {s}", .{name});
}

fn readsThreadPointer(template: []const u8) bool {
    const split = std.mem.indexOfAny(u8, template, " \t") orelse return false;
    const mnemonic = template[0..split];
    if (!std.mem.eql(u8, mnemonic, "mov") and !std.mem.eql(u8, mnemonic, "movq")) return false;
    var operands = std.mem.splitScalar(u8, template[split..], ',');
    const source = std.mem.trim(u8, operands.first(), " \t");
    const destination = std.mem.trim(u8, operands.next() orelse return false, " \t");
    return operands.next() == null and std.mem.eql(u8, source, "%%fs:0") and std.mem.eql(u8, destination, "%0");
}

pub fn statement(c: anytype, n: N, asm_node: Tree.Node.AsmStmt) Error!void {
    const target = c.tree.comp.target;
    if (target.cpu.arch != .x86_64 or target.os.tag != .linux)
        return c.fail(n, "GNU asm requires the x86_64 Linux target", .{});
    if (asm_node.quals.goto or asm_node.labels.len != 0)
        return c.fail(n, "unsupported asm goto", .{});
    if (asm_node.quals.@"inline") return c.fail(n, "unsupported asm inline qualifier", .{});
    const template = std.mem.trim(u8, try literal(c, asm_node.asm_str), " \t\r\n");
    const numeric = @import("llvm_numeric_asm.zig");
    if (numeric.parse(template)) |op| return numeric.lower(c, n, asm_node, op);
    const x87 = @import("llvm_x87_asm.zig");
    if (std.mem.eql(u8, template, "fistpll %0")) return x87.fistp(c, n, asm_node);
    if (std.mem.eql(u8, template, "fprem1; fnstsw %%ax")) return x87.remainderStep(c, n, asm_node);
    if (template.len == 0 and asm_node.outputs.len == 0 and asm_node.inputs.len == 2)
        return x87.addressInputs(c, n, asm_node);
    const atomic = @import("llvm_atomic_asm.zig");
    if (atomic.parse(template)) |op| return atomic.lower(c, n, asm_node, op);
    if (readsThreadPointer(template)) {
        if (asm_node.quals.@"volatile" or asm_node.clobbers.len != 0 or asm_node.inputs.len != 0 or asm_node.outputs.len != 1)
            return c.fail(n, "GNU asm thread-pointer read requires one output and no volatile qualifier, clobbers or inputs", .{});
        const output = asm_node.outputs[0];
        if (!std.mem.eql(u8, try literal(c, output.constraint), "=r"))
            return c.fail(output.constraint, "GNU asm thread-pointer read requires a register output", .{});
        const qt = output.expr.qt(c.tree);
        if (!qt.isInt(c.tree.comp) or try c.ty(qt, output.expr) != .i64)
            return c.fail(output.expr, "GNU asm thread-pointer read requires a 64-bit integer output", .{});
        const dest = try Expr.address(c, output.expr);
        const ty = try c.b.fnType(.i64, &.{}, .normal);
        const result = try c.w.callAsm(.none, ty, .{}, try c.b.string(" movq %fs:0, ${0}"), try c.b.string("=r,~{dirflag},~{fpsr},~{flags}"), &.{}, "");
        return Expr.store(c, output.expr, dest, result);
    }
    const is_syscall = std.mem.eql(u8, template, "syscall");
    const is_hlt = std.mem.eql(u8, template, "hlt");
    if (!is_syscall and template.len != 0 and !std.mem.eql(u8, template, "pause") and !is_hlt)
        return c.fail(n, "unsupported x86_64 GNU asm template '{s}'", .{template});

    var memory = false;
    var rcx = false;
    var r11 = false;
    for (asm_node.clobbers) |clobber| {
        const text = try literal(c, clobber);
        const flag = if (std.mem.eql(u8, text, "memory"))
            &memory
        else if (is_syscall and std.mem.eql(u8, text, "rcx"))
            &rcx
        else if (is_syscall and std.mem.eql(u8, text, "r11"))
            &r11
        else
            return c.fail(clobber, "unsupported x86_64 GNU asm clobber '{s}'", .{text});
        if (flag.*) return c.fail(clobber, "repeated x86_64 GNU asm clobber '{s}'", .{text});
        flag.* = true;
    }
    const default_clobbers = "~{dirflag},~{fpsr},~{flags}";
    if (template.len == 0 and memory and asm_node.outputs.len == 1 and asm_node.inputs.len == 0) {
        const out = asm_node.outputs[0];
        if (!std.mem.eql(u8, try literal(c, out.constraint), "+r"))
            return c.fail(out.constraint, "empty read/write register asm requires a +r output", .{});
        const qt = out.expr.qt(c.tree);
        const ty = try c.ty(qt, out.expr);
        if (!ty.isPointer(c.b) and !(ty == .i64 and qt.isInt(c.tree.comp)))
            return c.fail(out.expr, "empty read/write register asm requires a pointer or 64-bit integer", .{});
        const slot = try Expr.address(c, out.expr);
        const incoming = try Expr.load(c, out.expr, slot);
        const word = if (ty.isPointer(c.b)) try c.w.cast(.ptrtoint, incoming, .i64, "") else incoming;
        const function_ty = try c.b.fnType(.i64, &.{.i64}, .normal);
        const result = try c.w.callAsm(.none, function_ty, .{ .sideeffect = true }, try c.b.string(""), try c.b.string("=r,0,~{memory}," ++ default_clobbers), &.{word}, "");
        const value = if (ty.isPointer(c.b)) try c.w.cast(.inttoptr, result, ty, "") else result;
        return Expr.store(c, out.expr, slot, value);
    }
    if (!is_syscall) {
        if (asm_node.outputs.len != 0 or asm_node.inputs.len != 0)
            return c.fail(n, "GNU asm {s} with operands is unsupported", .{if (is_hlt) "hlt" else "barrier or pause"});
        const constraints = if (memory) "~{memory}," ++ default_clobbers else default_clobbers;
        const ty = try c.b.fnType(.void, &.{}, .normal);
        _ = try c.w.callAsm(.none, ty, .{ .sideeffect = true }, try c.b.string(template), try c.b.string(constraints), &.{}, "");
        return;
    }

    if (!asm_node.quals.@"volatile" or !memory or !rcx or !r11)
        return c.fail(n, "GNU asm syscall requires volatile and the memory, rcx and r11 clobbers", .{});
    if (asm_node.outputs.len != 1 or asm_node.inputs.len < 1 or asm_node.inputs.len > 7)
        return c.fail(n, "GNU asm syscall supports one accumulator output and zero to six arguments", .{});
    const output = asm_node.outputs[0];
    if (!std.mem.eql(u8, try literal(c, output.constraint), "=a"))
        return c.fail(output.constraint, "GNU asm syscall requires the =a output constraint", .{});
    const qt = output.expr.qt(c.tree);
    if (!qt.isInt(c.tree.comp) or try c.ty(qt, output.expr) != .i64)
        return c.fail(output.expr, "GNU asm syscall output must be a 64-bit integer", .{});
    const out_ptr = try Expr.address(c, output.expr);
    const input_constraints = [_][]const u8{ "a", "D", "S", "d", "r", "r", "r" };
    const extra_registers = [_][]const u8{ "r10", "r8", "r9" };
    var values: [7]B.Value = undefined;
    for (asm_node.inputs, 0..) |input, i| {
        if (!std.mem.eql(u8, try literal(c, input.constraint), input_constraints[i]))
            return c.fail(input.constraint, "GNU asm syscall operand {d} requires constraint '{s}'", .{ i, input_constraints[i] });
        if (!input.expr.qt(c.tree).isInt(c.tree.comp) or try c.ty(input.expr.qt(c.tree), input.expr) != .i64)
            return c.fail(input.expr, "GNU asm syscall input must be a 64-bit integer", .{});
        values[i] = if (i < 4) try Expr.value(c, input.expr) else try fixedInput(c, input.expr, extra_registers[i - 4]);
    }
    const clobbers = ",~{memory},~{rcx},~{r11}," ++ default_clobbers;
    const accumulator = "={rax},{rax}";
    const constraints: []const u8 = switch (asm_node.inputs.len) {
        1 => accumulator ++ clobbers,
        2 => accumulator ++ ",{rdi}" ++ clobbers,
        3 => accumulator ++ ",{rdi},{rsi}" ++ clobbers,
        4 => accumulator ++ ",{rdi},{rsi},{rdx}" ++ clobbers,
        5 => accumulator ++ ",{rdi},{rsi},{rdx},{r10}" ++ clobbers,
        6 => accumulator ++ ",{rdi},{rsi},{rdx},{r10},{r8}" ++ clobbers,
        7 => accumulator ++ ",{rdi},{rsi},{rdx},{r10},{r8},{r9}" ++ clobbers,

        else => unreachable,
    };
    const types: [7]B.Type = @splat(.i64);
    const ty = try c.b.fnType(.i64, types[0..asm_node.inputs.len], .normal);
    const result = try c.w.callAsm(.none, ty, .{ .sideeffect = true }, try c.b.string("syscall"), try c.b.string(constraints), values[0..asm_node.inputs.len], "");
    try Expr.store(c, output.expr, out_ptr, result);
}
