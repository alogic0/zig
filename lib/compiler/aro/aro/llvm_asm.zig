//! GNU assembly statements whose full typed operand contract can be carried
//! through the SDK's x86-64 object provider.
const std = @import("std");
const B = std.zig.llvm.Builder;
const Tree = @import("Tree.zig");
const Expr = @import("llvm_expr.zig");
const Error = @import("Compilation.zig").Error;
const N = Tree.Node.Index;

fn literal(c: anytype, n: N) Error![]const u8 {
    if (n.get(c.tree) != .string_literal_expr) return c.fail(n, "expected a narrow C string in GNU asm", .{});
    const v = c.tree.value_map.get(n) orelse return c.fail(n, "missing GNU asm string", .{});
    const bytes = v.toBytes(c.tree.comp);
    if (bytes.len == 0 or bytes[bytes.len - 1] != 0 or std.mem.indexOfScalar(u8, bytes[0 .. bytes.len - 1], 0) != null)
        return c.fail(n, "embedded NUL in GNU asm string", .{});
    return bytes[0 .. bytes.len - 1];
}

pub fn statement(c: anytype, n: N, asm_node: Tree.Node.AsmStmt) Error!void {
    const target = c.tree.comp.target;
    if (target.cpu.arch != .x86_64 or target.os.tag != .linux)
        return c.fail(n, "GNU asm requires the x86_64 Linux target", .{});
    if (asm_node.quals.goto or asm_node.labels.len != 0)
        return c.fail(n, "unsupported asm goto", .{});
    if (asm_node.quals.@"inline") return c.fail(n, "unsupported asm inline qualifier", .{});
    const template = std.mem.trim(u8, try literal(c, asm_node.asm_str), " \t\r\n");
    const is_syscall = std.mem.eql(u8, template, "syscall");
    if (!is_syscall and template.len != 0 and !std.mem.eql(u8, template, "pause"))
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
    if (!is_syscall) {
        if (asm_node.outputs.len != 0 or asm_node.inputs.len != 0)
            return c.fail(n, "GNU asm barrier or pause with operands is unsupported", .{});
        const constraints = if (memory) "~{memory}," ++ default_clobbers else default_clobbers;
        const ty = try c.b.fnType(.void, &.{}, .normal);
        _ = try c.w.callAsm(.none, ty, .{ .sideeffect = true }, try c.b.string(template), try c.b.string(constraints), &.{}, "");
        return;
    }

    if (!asm_node.quals.@"volatile" or !memory or !rcx or !r11)
        return c.fail(n, "GNU asm syscall requires volatile and the memory, rcx and r11 clobbers", .{});
    if (asm_node.outputs.len != 1 or asm_node.inputs.len < 1 or asm_node.inputs.len > 4)
        return c.fail(n, "GNU asm syscall supports one accumulator output and zero to three arguments", .{});
    const output = asm_node.outputs[0];
    if (!std.mem.eql(u8, try literal(c, output.constraint), "=a"))
        return c.fail(output.constraint, "GNU asm syscall requires the =a output constraint", .{});
    const qt = output.expr.qt(c.tree);
    if (!qt.isInt(c.tree.comp) or try c.ty(qt, output.expr) != .i64)
        return c.fail(output.expr, "GNU asm syscall output must be a 64-bit integer", .{});
    const out_ptr = try Expr.address(c, output.expr);
    const input_constraints = [_][]const u8{ "a", "D", "S", "d" };
    const regs = [_][]const u8{ "{rax}", "{rdi}", "{rsi}", "{rdx}" };
    var values: [4]B.Value = undefined;
    const gpa = c.tree.comp.gpa;
    var constraints: std.ArrayList(u8) = .empty;
    defer constraints.deinit(gpa);
    try constraints.appendSlice(gpa, "={rax}");
    for (asm_node.inputs, 0..) |input, i| {
        if (!std.mem.eql(u8, try literal(c, input.constraint), input_constraints[i]))
            return c.fail(input.constraint, "GNU asm syscall operand {d} requires constraint '{s}'", .{ i, input_constraints[i] });
        if (!input.expr.qt(c.tree).isInt(c.tree.comp) or try c.ty(input.expr.qt(c.tree), input.expr) != .i64)
            return c.fail(input.expr, "GNU asm syscall input must be a 64-bit integer", .{});
        try constraints.append(gpa, ',');
        try constraints.appendSlice(gpa, regs[i]);
        values[i] = try Expr.value(c, input.expr);
    }
    try constraints.appendSlice(gpa, ",~{memory},~{rcx},~{r11}," ++ default_clobbers);
    const types: [4]B.Type = @splat(.i64);
    const ty = try c.b.fnType(.i64, types[0..asm_node.inputs.len], .normal);
    const result = try c.w.callAsm(.none, ty, .{ .sideeffect = true }, try c.b.string("syscall"), try c.b.string(constraints.items), values[0..asm_node.inputs.len], "");
    try Expr.store(c, output.expr, out_ptr, result);
}
