//! Exercise the typed C frontend at the same all-or-error boundary as the driver.
const std = @import("std");
const Compilation = @import("Compilation.zig");
const Diagnostics = @import("Diagnostics.zig");
const Preprocessor = @import("Preprocessor.zig");
const lower = @import("llvm_lower.zig");

fn emit(source: []const u8, diagnostics: *std.Io.Writer, output: *std.Io.Writer) !void {
    return emitWithOptions(source, diagnostics, output, .{});
}

fn emitWithOptions(source: []const u8, diagnostics: *std.Io.Writer, output: *std.Io.Writer, options: lower.Options) !void {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var messages: Diagnostics = .{ .output = .{ .to_writer = .{ .mode = .no_color, .writer = diagnostics } } };
    defer messages.deinit();
    var comp = try Compilation.init(.{
        .gpa = std.testing.allocator,
        .arena = arena.allocator(),
        .diagnostics = &messages,
        .io = std.testing.io,
        .environ_map = null,
    });
    defer comp.deinit();
    comp.strict_object_attributes = true;
    comp.code_gen_options.emit_llvm_aliases = true;
    comp.code_gen_options.emit_llvm_used = true;
    const file = try comp.addSourceFromBuffer("case.c", source);
    var pp = try Preprocessor.init(&comp, .{ .base_file = file.id });
    defer pp.deinit();
    _ = try pp.preprocess(try comp.generateBuiltinMacros(.no_system_defines));
    try pp.addToken(try pp.preprocess(file));
    var tree = try pp.parse();
    defer tree.deinit();
    try std.testing.expectEqual(0, messages.errors);
    var builder = try std.zig.llvm.Builder.init(.{ .allocator = std.testing.allocator, .name = "case.c" });
    defer builder.deinit();
    try lower.lowerWithOptions(&tree, &builder, options);
    try builder.print(output);
}

test "C function join after two returns has no fabricated return value" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\double choose(int first, double x, double y) { if (first) return x; else return y; }
        \\int main(void) {}
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, ir.written(), "ret double"));
    try std.testing.expect(std.mem.find(u8, ir.written(), "unreachable") != null);
    try std.testing.expect(std.mem.find(u8, ir.written(), "ret i32 0") != null);
}

test "strong C stack protection marks required definitions and preserves the C ABI" {
    const source =
        \\extern void escape(void *);
        \\struct Large { long a, b, c; };
        \\struct Large guarded(struct Large input) { char local[9]; escape(local); return input; }
        \\int taken(int x) { escape(&x); return x; }
        \\int *global(void) { static int x[2]; return &x[1]; }
        \\int *offset(int *x) { return &x[1]; }
    ;
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emitWithOptions(source, &diagnostics.writer, &ir.writer, .{ .stack_protector_strong = true, .emit_required_stack_guards = true });
    try std.testing.expectEqualStrings("", diagnostics.written());
    try std.testing.expect(std.mem.find(u8, ir.written(), "sspreq") != null);
    var lines = std.mem.tokenizeScalar(u8, ir.written(), '\n');
    var checked: usize = 0;
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "define ")) continue;
        const guarded = std.mem.find(u8, line, "@guarded(") != null;
        const taken = std.mem.find(u8, line, "@taken(") != null;
        if (guarded) {
            try std.testing.expect(std.mem.find(u8, line, "sret(") != null);
            try std.testing.expect(std.mem.find(u8, line, "byval(") != null);
        }
        try std.testing.expectEqual(guarded or taken, std.mem.find(u8, line, " #") != null);
        checked += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), checked);
}

test "C object lowering keeps an uncalled external definition and a switch over an initialized local array" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\extern int imported;
        \\_Static_assert(sizeof((int)1 << (unsigned long)1) == sizeof(int), "shift result is lhs");
        \\long shift_sign(int x, unsigned long n) { x >>= n; return x; }
        \\const unsigned char payload[3] = {2, 3, 4};
        \\__attribute__((visibility("hidden"))) int calculate(int n) {
        \\    int slots[6] = { n, [2] = n + 1 };
        \\    switch (n) { case 2: return slots[2]; default: return imported + slots[5]; }
        \\}
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    for ([_][]const u8{ "define hidden i32 @calculate(", "@payload = ", "@imported = external global", "switch i32 ", "ashr i32 " }) |needle| {
        try std.testing.expect(std.mem.find(u8, ir.written(), needle) != null);
    }
}

test "C object lowering publishes no partial IR when a later definition is unsupported" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try std.testing.expectError(error.FatalError, emit(
        \\int valid(int x) { return x + 1; }
        \\__attribute__((ms_abi)) int foreign(int value) { return value; }
    , &diagnostics.writer, &ir.writer));
    try std.testing.expect(std.mem.find(u8, diagnostics.written(), "case.c:2:") != null);
    try std.testing.expect(std.mem.find(u8, diagnostics.written(), "fatal error:") != null);
    try std.testing.expectEqualStrings("", ir.written());
}

test "C SysV lowering classifies register and memory records and promoted varargs" {
    const target = @import("builtin").target;
    if (target.cpu.arch != .x86_64 or target.os.tag != .linux) return error.SkipZigTest;
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\struct Small { int a, b; };
        \\struct Mixed { double a; long b; };
        \\struct Big { long a, b, c; };
        \\struct Small small(struct Small x) { return x; }
        \\struct Mixed mixed(struct Mixed x) { return x; }
        \\struct Big big(struct Big x) { return x; }
        \\double variadic(int fixed, ...);
        \\double promoted(signed char c, float f) { return variadic(1, c, f); }
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    for ([_][]const u8{
        "define i64 @small(i64",            "define { double, i64 } @mixed(double", "sret({ i64, i64, i64 })",
        "byval({ i64, i64, i64 })",         "sext i8",                              "fpext float",
        "call double (i32, ...) @variadic",
    }) |needle| try std.testing.expect(std.mem.find(u8, ir.written(), needle) != null);
}

test "C incomplete extern records keep external addresses and completed definitions" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\struct item;
        \\extern struct item opaque __attribute__((visibility("hidden")));
        \\union pending;
        \\extern union pending another;
        \\void *const address = &opaque;
        \\union pending *get(void) { return &another; }
        \\struct late;
        \\extern struct late defined;
        \\struct late { int value; };
        \\struct late defined = { 27 };
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    for ([_][]const u8{ "@opaque = external hidden global [0 x i8]", "@another = external global [0 x i8]", "@address = constant ptr @opaque", "@defined = global { i32 } { i32 27 }" }) |needle| {
        try std.testing.expect(std.mem.find(u8, ir.written(), needle) != null);
    }
}

test "C incomplete extern arrays preserve identities and composite bounds" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\union not_used { long value; double f; };
        \\extern union not_used unused;
        \\extern const int table[] __attribute__((visibility("hidden")));
        \\const int *source(void) { return table; }
        \\extern int early[3]; int early[];
        \\int late[]; extern int late[4];
        \\int single[];
        \\extern int initialized[]; int initialized[] = { 8, 9 };
        \\extern int seen[6]; extern int seen[]; _Static_assert(sizeof seen == 24, "composite bound");
    , &diagnostics.writer, &ir.writer);
    for ([_][]const u8{ "@table = external hidden constant [0 x i32]", "@early = global [3 x i32]", "@late = global [4 x i32]", "@single = global [1 x i32]", "@initialized = global [2 x i32]" }) |needle| {
        try std.testing.expect(std.mem.find(u8, ir.written(), needle) != null);
    }
    try std.testing.expect(std.mem.find(u8, ir.written(), "@unused") == null);
}

test "C SysV lowering diagnoses a packed aggregate before writing IR" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try std.testing.expectError(error.FatalError, emit(
        \\struct __attribute__((packed)) Odd { char a; long b; };
        \\struct Odd packed_value(struct Odd x) { return x; }
    , &diagnostics.writer, &ir.writer));
    try std.testing.expect(std.mem.find(u8, diagnostics.written(), "case.c:2:") != null);
    try std.testing.expectEqualStrings("", ir.written());
}

test "C header emission keeps referenced internal inline chains and aliases" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\static inline int unused_arch_body(void) { __asm__ __volatile__("pause"); return 7; }
        \\static inline int deep(int);
        \\static inline int helper(int i) { return deep(i) + 3; }
        \\static inline int deep(int i) { return i + 4; }
        \\int (*callback)(int) = helper;
        \\static inline int alias_body(int i) { return i + 5; }
        \\int public_alias(int) __attribute__((alias("alias_body")));
    , &diagnostics.writer, &ir.writer);
    for ([_][]const u8{ "define internal i32 @helper(", "define internal i32 @deep(", "define internal i32 @alias_body(", "@public_alias = ", "@callback = " }) |needle| {
        try std.testing.expect(std.mem.find(u8, ir.written(), needle) != null);
    }
    try std.testing.expect(std.mem.find(u8, ir.written(), "unused_arch_body") == null);
}

test "C header emission diagnoses a required unsupported internal inline definition" {
    for ([_][]const u8{
        "int entry(void) { return body(); }",
        "int (*published)(void) = body;",
        "int exported(void) __attribute__((alias(\"body\")));",
    }) |use| {
        var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer ir.deinit();
        var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer diagnostics.deinit();
        const source = try std.mem.concat(std.testing.allocator, u8, &.{
            "static inline int body(void) { __asm__ __volatile__(\"bswap %eax\"); return 7; }\n", use,
        });
        defer std.testing.allocator.free(source);
        try std.testing.expectError(error.FatalError, emit(source, &diagnostics.writer, &ir.writer));
        try std.testing.expect(std.mem.find(u8, diagnostics.written(), "fatal error:") != null);
        try std.testing.expectEqualStrings("", ir.written());
    }
}

test "C object lowering preserves GNU syscall registers and barrier memory effects" {
    if (@import("builtin").target.cpu.arch != .x86_64 or @import("builtin").target.os.tag != .linux)
        return error.SkipZigTest;
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\long send_bytes(long fd, long ptr, long len) {
        \\  unsigned long result;
        \\  __asm__ __volatile__ ("" ::: "memory");
        \\  __asm__("pause");
        \\  __asm__ __volatile__ ("syscall" : "=a"(result) : "a"(1L), "D"(fd), "S"(ptr), "d"(len) : "rcx", "r11", "memory");
        \\  return result;
        \\}
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    for ([_][]const u8{
        "asm sideeffect \"\", \"~{memory},~{dirflag},~{fpsr},~{flags}\"",
        "asm sideeffect \"pause\", \"~{dirflag},~{fpsr},~{flags}\"",
        "asm sideeffect \"syscall\", \"={rax},{rax},{rdi},{rsi},{rdx},~{memory},~{rcx},~{r11},~{dirflag},~{fpsr},~{flags}\"",
    }) |needle| try std.testing.expect(std.mem.find(u8, ir.written(), needle) != null);
}

test "C object lowering diagnoses unsupported GNU asm before writing IR" {
    if (@import("builtin").target.cpu.arch != .x86_64 or @import("builtin").target.os.tag != .linux)
        return error.SkipZigTest;
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try std.testing.expectError(error.FatalError, emit(
        \\int first(void) { return 7; }
        \\void unsupported(void) { __asm__ __volatile__("pause" ::: "rax"); }
    , &diagnostics.writer, &ir.writer));
    try std.testing.expect(std.mem.find(u8, diagnostics.written(), "case.c:2:") != null);
    try std.testing.expect(std.mem.find(u8, diagnostics.written(), "unsupported x86_64 GNU asm clobber 'rax'") != null);
    try std.testing.expectEqualStrings("", ir.written());
}

test "C object lowering admits empty-parameter non-prototype bodies and their direct calls" {
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    try emit(
        \\static int old();
        \\int call(void) { return old(); }
        \\static int old() { return 4; }
    , &diagnostics.writer, &ir.writer);
    try std.testing.expect(std.mem.find(u8, ir.written(), "call i32 @old()") != null);
    for ([_][]const u8{
        "extern int old(); int call(void) { return old(); }",
        "int call(int (*p)()) { return p(); }",
        "extern int old(); int call(void) { return old(3); }",
    }) |source| {
        ir.clearRetainingCapacity();
        diagnostics.clearRetainingCapacity();
        try emit(source, &diagnostics.writer, &ir.writer);
        try std.testing.expect(std.mem.find(u8, ir.written(), "call i32 (...)") != null);
    }
    ir.clearRetainingCapacity();
    diagnostics.clearRetainingCapacity();
    try std.testing.expectError(error.FatalError, emit("int old() { return 7; } int call(void) { return old(3); }", &diagnostics.writer, &ir.writer));
    try std.testing.expect(std.mem.find(u8, diagnostics.written(), "case.c:") != null);
    try std.testing.expectEqualStrings("", ir.written());
}

test "C object lowering binds local GNU register variables only at their matching syscall operands" {
    if (@import("builtin").target.cpu.arch != .x86_64 or @import("builtin").target.os.tag != .linux)
        return error.SkipZigTest;
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    try emit(
        \\long route(long n, long x) {
        \\  register long a __asm__("r10") = x, b __asm__("r8") = x, c __asm__("r9") = x;
        \\  long result;
        \\  __asm__ volatile("syscall" : "=a"(result) : "a"(n), "D"(x), "S"(x), "d"(x), "r"(a), "r"(b), "r"(c) : "r11", "memory", "rcx");
        \\  return result;
        \\}
    , &diagnostics.writer, &ir.writer);
    try std.testing.expect(std.mem.find(u8, ir.written(), "{rdx},{r10},{r8},{r9},~{memory}") != null);

    const open = "long route(long x) { ";
    const body = "long r; __asm__ volatile(\"syscall\" : \"=a\"(r) : \"a\"(x), \"D\"(x), \"S\"(x), \"d\"(x), \"r\"(a) : \"rcx\", \"r11\", \"memory\"); return r; }";
    for ([_][]const u8{
        open ++ "register long a __asm__(\"r8\") = x; " ++ body,
        open ++ "register long a = x; " ++ body,
        open ++ "long a = x; " ++ body,
        open ++ "register long a __asm__(\"r10\") = x; return a; }",
    }) |src| {
        ir.clearRetainingCapacity();
        diagnostics.clearRetainingCapacity();
        try std.testing.expectError(error.FatalError, emit(src, &diagnostics.writer, &ir.writer));
        try std.testing.expect(std.mem.find(u8, diagnostics.written(), "case.c:") != null);
        try std.testing.expect(std.mem.find(u8, diagnostics.written(), "register") != null);
        try std.testing.expectEqualStrings("", ir.written());
    }
}

test "C nested type queries retain unevaluated operands and declaration alignment" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\extern int called(void);
        \\int aligned_global __attribute__((aligned(64)));
        \\int boundary(unsigned name) {
        \\    static const short values[7] = {1};
        \\    return name >= sizeof(values)/sizeof(values[called()]) ||
        \\        name == __alignof__(aligned_global) / __alignof__(short);
        \\}
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    try std.testing.expect(std.mem.find(u8, ir.written(), "call i32 @called(") == null);
    try std.testing.expect(std.mem.find(u8, ir.written(), "define i32 @boundary(") != null);
}

test "C GNU header attributes preserve allocation declarations and machine-word types" {
    const target = @import("builtin").target;
    if (target.cpu.arch != .x86_64 or target.os.tag != .linux or target.ptrBitWidth() != 64) return error.SkipZigTest;
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\typedef int register_t __attribute__((__mode__(__word__)));
        \\typedef unsigned int uword_t __attribute__((mode(word)));
        \\_Static_assert(__builtin_types_compatible_p(register_t, long), "word rank");
        \\_Static_assert(__builtin_types_compatible_p(uword_t, unsigned long), "unsigned word rank");
        \\extern int probe(const char *) __attribute__((pure));
        \\extern void *allocate(unsigned long, unsigned long) __attribute__((alloc_size(1,2)));
        \\extern void *aligned(unsigned long, unsigned long) __attribute__((alloc_align(1),alloc_size(2)));
        \\void *pick(register_t n) { return probe("x") ? allocate(1, n) : aligned(16, n); }
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    for ([_][]const u8{ "@pick(i64 ", "@probe(", "@allocate(", "@aligned(" }) |needle| {
        try std.testing.expect(std.mem.find(u8, ir.written(), needle) != null);
    }
}

test "C GNU header attributes keep noreturn after redeclaration and accept const calls" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\extern _Noreturn void stop(int);
        \\extern void stop(int);
        \\extern int bit_count(unsigned) __attribute__((const));
        \\int answer(unsigned n) { if (!n) stop(7); return bit_count(n); }
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    for ([_][]const u8{ "@stop(i32", "noreturn", "@bit_count(i32", "define i32 @answer(" }) |needle|
        try std.testing.expect(std.mem.find(u8, ir.written(), needle) != null);
}

test "file-scope assembly preserves declaration order and an explicitly used static inline" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\static inline int retained(void) __attribute__((used));
        \\static inline int retained(void) { return 11; }
        \\static inline int unreferenced(void) { return 17; }
        \\__asm__(".text\nfirst: jmp retained");
        \\__asm__("second: jmp unreferenced");
    , &diagnostics.writer, &ir.writer);
    const text = ir.written();
    const first = std.mem.find(u8, text, "module asm \"first: jmp retained\"") orelse return error.TestUnexpectedResult;
    const second = std.mem.find(u8, text, "module asm \"second: jmp unreferenced\"") orelse return error.TestUnexpectedResult;
    try std.testing.expect(first < second);
    try std.testing.expect(std.mem.find(u8, text, "define internal i32 @retained(") != null);
    try std.testing.expect(std.mem.find(u8, text, "define internal i32 @unreferenced(") == null);
}

test "C SysV union initializers and overlapping integer and SSE members" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\union Bits { unsigned long bits; double value; };
        \\union Bits identity(union Bits b) { return b; }
        \\unsigned long vol(unsigned x) { volatile union Bits b = {.bits = x}; return b.bits; }
        \\unsigned long raw(double d) { return ((union Bits){.value = d}).bits; }
        \\const union Bits c = {.value = -1.25};
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    for ([_][]const u8{ "define i64 @identity(i64", "define i64 @raw(double", "@c = constant { i64 }", "store volatile i64" }) |needle| {
        try std.testing.expect(std.mem.find(u8, ir.written(), needle) != null);
    }
}

test "C x87 object layout uses target storage bytes for long double arrays and records" {
    const target = @import("builtin").target;
    if (target.cpu.arch != .x86_64 or target.os.tag != .linux) return error.SkipZigTest;
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\_Static_assert(sizeof(long double[2]) == 32, "array stride");
        \\_Static_assert(_Alignof(long double) == 16, "object alignment");
        \\struct Record { long double value; char tail; };
        \\_Static_assert(__builtin_offsetof(struct Record, tail) == 16, "member offset");
        \\long double table[2] = {0.0L, 1.5L};
        \\long stride(void) { return sizeof(table[1]); }
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    try std.testing.expect(std.mem.find(u8, ir.written(), "[2 x x86_fp80]") != null);
    try std.testing.expect(std.mem.find(u8, ir.written(), "ret i64 16") != null);
}

test "C x87 scalar signature keeps the physical SysV argument and result type" {
    const target = @import("builtin").target;
    if (target.cpu.arch != .x86_64 or target.os.tag != .linux) return error.SkipZigTest;
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\long double cross(long double v) { return v; }
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    try std.testing.expect(std.mem.find(u8, ir.written(), "define x86_fp80 @cross(x86_fp80") != null);
}

test "dynamic C rounding is preserved in scalar operations and conversions" {
    const source =
        \\double sum(double a,double b) { return a+b; }
        \\int less(double x,double y) { return x<y; }
        \\int different(double x,double y) { return x!=y; }
        \\float narrow(double x) { return (float)x; }
        \\double increment(double *x) { return ++*x; }
        \\long truncate_to_long(double x) { return (long)x; }
    ;
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emitWithOptions(source, &diagnostics.writer, &ir.writer, .{ .strict_fp = true });
    try std.testing.expectEqualStrings("", diagnostics.written());
    for ([_][]const u8{
        "@llvm.experimental.constrained.fadd.f64(",       "@llvm.experimental.constrained.fcmps.f64(",
        "@llvm.experimental.constrained.fcmp.f64(",       "@llvm.experimental.constrained.fptrunc.f32.f64(",
        "@llvm.experimental.constrained.fptosi.i64.f64(", "metadata !\"round.dynamic\"",
        "strictfp",
    }) |fragment| try std.testing.expect(std.mem.indexOf(u8, ir.written(), fragment) != null);
}
test "C complex keeps both components across conversions, volatile accesses and exhausted SSE arguments" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\typedef double _Complex Z;
        \\int truth(Z z) { _Bool b = z; return b && (_Bool)z; }
        \\Z add(Z z, double real) { return z + real; }
        \\Z exchange(volatile Z *p, Z replacement) { Z old = *p; *p = replacement; return old; }
        \\double one_lane(volatile Z *p){ __real__ *p=1.0; return __imag__ *p; }
        \\Z exhausted(double a,double b,double c,double d,double e,double f,double g,Z z) { return z; }
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    for ([_][]const u8{ "fcmp une double", "byval([2 x double])", "store volatile i64", "load volatile i64" }) |needle|
        try std.testing.expect(std.mem.find(u8, ir.written(), needle) != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, ir.written(), "fadd double"));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, ir.written(), "load volatile i64"));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, ir.written(), "store volatile i64"));
}

test "fixed C type queries select a conditional arm without losing evaluated effects" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emitWithOptions(
        \\extern long double wide(long double);
        \\extern int effect(void);
        \\int choose(double x) { return sizeof x == sizeof(double) ? effect() : (int)wide(x); }
        \\int dynamic(int x) { return (effect(), x) ? 10 : 20; }
    , &diagnostics.writer, &ir.writer, .{ .strict_fp = true });
    try std.testing.expectEqualStrings("", diagnostics.written());
    try std.testing.expect(std.mem.find(u8, ir.written(), "@wide") == null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, ir.written(), "call i32 @effect("));
}

test "C SysV bit-field volatile neighbors and flexible array layout" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\struct Header { char tag; unsigned char active:1; signed char code:3; int values[]; };
        \\_Static_assert(sizeof(struct Header) == 4, "header size");
        \\_Static_assert(__builtin_offsetof(struct Header, values) == 4, "tail offset");
        \\struct Header state = { .active = 1, .code = -2 };
        \\int update(volatile struct Header *p, int v) { p->active = v; return p->code; }
        \\int tail(struct Header *p, unsigned n) { return p->values[n]; }
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    for ([_][]const u8{ "[0 x i32]", "@state = ", "load volatile i8", "store volatile i8", "define i32 @update(", "define i32 @tail(" }) |needle| {
        try std.testing.expect(std.mem.find(u8, ir.written(), needle) != null);
    }
}
test "GNU atomic assembly keeps the full memory clobber and original register result" {
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    try emit(
        \\int exchange(int *p, int value) {
        \\    __asm__ volatile("xchg %0, %1" : "=r"(value), "=m"(*p) : "0"(value) : "memory");
        \\    return value;
        \\}
        \\int compare(int *p, int old, int desired) {
        \\    __asm__ volatile("lock ; cmpxchg %3, %1" : "=a"(old), "=m"(*p) : "a"(old), "r"(desired) : "memory");
        \\    return old;
        \\}
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    try std.testing.expectEqual(@as(usize, 4), std.mem.count(u8, ir.written(), "~{memory}"));
    for ([_][]const u8{ "atomicrmw volatile xchg", "cmpxchg volatile ptr", "extractvalue { i32, i1 }", "seq_cst seq_cst" }) |needle|
        try std.testing.expect(std.mem.find(u8, ir.written(), needle) != null);
}

test "GNU atomic assembly refuses mismatched constraints before publishing IR" {
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    try std.testing.expectError(error.FatalError, emit(
        \\int exchange(int *p, int value) {
        \\    __asm__ volatile("xchg %0, %1" : "=r"(value), "=m"(*p) : "r"(value) : "memory");
        \\    return value;
        \\}
    , &diagnostics.writer, &ir.writer));
    try std.testing.expect(std.mem.find(u8, diagnostics.written(), "expected 0") != null);
    try std.testing.expectEqual(@as(usize, 0), ir.written().len);
}

test "C GNU noinline survives prototypes and remains scoped to its function" {
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    try emit(
        \\static int kept(int) __attribute__((__noinline__));
        \\static int kept(int x) { return x + 1; }
        \\int caller(int x) { return kept(x); }
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    try std.testing.expect(std.mem.find(u8, ir.written(), "noinline") != null);
    try std.testing.expect(std.mem.find(u8, ir.written(), "call i32 @kept(") != null);
}
test "C GNU asm reads the x86-64 thread pointer into a word register" {
    if (@import("builtin").target.cpu.arch != .x86_64 or @import("builtin").target.os.tag != .linux)
        return error.SkipZigTest;
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    try emit(
        \\unsigned long tp(void) { unsigned long r; __asm__("mov %%fs:0,%0" : "=r"(r)); return r; }
    , &diagnostics.writer, &ir.writer);
    try std.testing.expect(std.mem.find(u8, ir.written(), "asm \" movq %fs:0, ${0}\", \"=r,~{dirflag},~{fpsr},~{flags}\"") != null);
    for ([_][]const u8{
        "long f(void) { long v; __asm__(\"mov %%gs:0,%0\" : \"=r\"(v)); return v; }",
        "long f(void) { long v; __asm__(\"mov %%fs:8,%0\" : \"=r\"(v)); return v; }",
        "int f(void) { int v; __asm__(\"mov %%fs:0,%0\" : \"=r\"(v)); return v; }",
        "long f(void) { long v; __asm__(\"mov %%fs:0,%0\" : \"=a\"(v)); return v; }",
        "long f(void) { long v; __asm__ volatile(\"mov %%fs:0,%0\" : \"=r\"(v)); return v; }",
    }) |source| {
        diagnostics.clearRetainingCapacity();
        ir.clearRetainingCapacity();
        try std.testing.expectError(error.FatalError, emit(source, &diagnostics.writer, &ir.writer));
        try std.testing.expect(std.mem.find(u8, diagnostics.written(), "case.c:") != null);
        try std.testing.expectEqualStrings("", ir.written());
    }
}

test "omitted fixed C arrays initialize only their own storage and preserve volatile element widths" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\struct Pair { int x; volatile short flags; };
        \\struct Record { int prefix; int plain[2][3]; volatile int lanes[4]; struct Pair pairs[3]; int empty[0]; int tail; };
        \\extern void inspect(struct Record *);
        \\void make(int x) { struct Record r = { .prefix = x, .tail = 71 }; inspect(&r); }
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    const out = ir.written();
    try std.testing.expect(std.mem.find(u8, out, "i64 24, i1 false") != null);
    try std.testing.expect(std.mem.find(u8, out, "store volatile i32 0") != null);
    try std.testing.expect(std.mem.find(u8, out, "store volatile i16 0") != null);
    try std.testing.expect(std.mem.find(u8, out, "store [0 x") == null);
    try std.testing.expect(std.mem.find(u8, out, "store [4 x") == null);
}

test "C x87 arithmetic preserves dynamic rounding through the typed function boundary" {
    const target = @import("builtin").target;
    if (target.cpu.arch != .x86_64 or target.os.tag != .linux) return error.SkipZigTest;
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emitWithOptions(
        \\long double step(long double a,long double b,long double c) { return a*b+c; }
    , &diagnostics.writer, &ir.writer, .{ .strict_fp = true });
    try std.testing.expectEqualStrings("", diagnostics.written());
    for ([_][]const u8{ "define x86_fp80 @step(x86_fp80", "@llvm.experimental.constrained.fmul.f80", "@llvm.experimental.constrained.fadd.f80", "metadata !\"round.dynamic\"", "metadata !\"fpexcept.ignore\"" }) |needle|
        try std.testing.expect(std.mem.find(u8, ir.written(), needle) != null);
}

test "C x87 quiet and signaling comparisons and rounded conversions use their typed overloads" {
    const target = @import("builtin").target;
    if (target.cpu.arch != .x86_64 or target.os.tag != .linux) return error.SkipZigTest;
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emitWithOptions(
        \\int eq(long double x,long double y){return x == y;}
        \\int lt(long double x,long double y){return x < y;}
        \\long double widen(float x){return x;}
        \\long double widen_d(double x){return x;}
        \\float narrow(long double x){return x;}
        \\double narrow_d(long double x){return x;}
        \\long double signed_word(int x){return x;}
    , &diagnostics.writer, &ir.writer, .{ .strict_fp = true });
    try std.testing.expectEqualStrings("", diagnostics.written());
    for ([_][]const u8{ "constrained.fcmp.f80", "constrained.fcmps.f80", "constrained.fpext.f80.f32", "constrained.fpext.f80.f64", "constrained.fptrunc.f32.f80", "constrained.fptrunc.f64.f80", "constrained.sitofp.f80.i32" }) |needle|
        try std.testing.expect(std.mem.find(u8, ir.written(), needle) != null);
}

test "static string pointer tables and alternate integer-array unions preserve bytes and relocations" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\struct Row { int x; const char *word; };
        \\const struct Row rows[] = { { -9, "a\0b" }, { 4, "" } };
        \\union U { signed char b[20]; unsigned w[4]; };
        \\const union U value = { .b = { [3]=1, [4]=-1, [19]=42 } };
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    for ([_][]const u8{ "@rows =", "ptr @.c.string.", "@value =", "i32 16777216", "i32 255" }) |s| {
        try std.testing.expect(std.mem.find(u8, ir.written(), s) != null);
    }
}

test "C non-prototype calls retain promotions and fixed weak aliases" {
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    try emit(
        \\static long zero() { return 3; }
        \\extern __typeof__(zero) weak_zero __attribute__((weak, alias("zero")));
        \\extern long promoted();
        \\long call(signed char c, float x, long (*ptr)()) { return promoted(c,x) + ptr(c,x) + weak_zero(); }
    , &diagnostics.writer, &ir.writer);
    for ([_][]const u8{ "@weak_zero = weak alias i64 ()", "call i64 @weak_zero()", "call i64 (...) @promoted", "sext i8", "fpext float" }) |needle|
        try std.testing.expect(std.mem.find(u8, ir.written(), needle) != null);
    for ([_][]const u8{
        "int old(a) short a; { return a; }",
        "struct S { long x; }; int ext(); int bad(struct S s) { return ext(s); }",
    }) |source| {
        diagnostics.clearRetainingCapacity();
        ir.clearRetainingCapacity();
        try std.testing.expectError(error.FatalError, emit(source, &diagnostics.writer, &ir.writer));
        try std.testing.expect(std.mem.find(u8, diagnostics.written(), "fatal error:") != null);
        try std.testing.expectEqualStrings("", ir.written());
    }
}

test "C long double complex preserves its memory stride and both x87 return lanes" {
    const target = @import("builtin").target;
    if (target.cpu.arch != .x86_64 or target.os.tag != .linux) return error.SkipZigTest;
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emitWithOptions(
        \\typedef _Complex long double complex_t;
        \\extern complex_t exchange(complex_t, int);
        \\complex_t value(complex_t x, long n) {
        \\    __real__ x = (long double)n;
        \\    return exchange(x, (int)__imag__ x);
        \\}
    , &diagnostics.writer, &ir.writer, .{ .strict_fp = true });
    try std.testing.expectEqualStrings("", diagnostics.written());
    for ([_][]const u8{ "{ x86_fp80, x86_fp80 }", "getelementptr", "i64 16", "constrained.sitofp.f80.i64", "constrained.fptosi.i32.f80" }) |needle| {
        try std.testing.expect(std.mem.find(u8, ir.written(), needle) != null);
    }
}

test "C VLA runtime dimensions and dynamic stack scopes" {
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    try emit(
        \\int linked(int n, int m, int *base) {
        \\    int (*p)[n] = (void*)base;
        \\    { int a[m]; a[m-1] = n; p[1][0] = a[m-1]; }
        \\    return sizeof *p + p[1][0];
        \\}
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    for ([_][]const u8{ "alloca i8,i64", "llvm.stacksave.p0", "llvm.stackrestore.p0", "mul i64", "getelementptr i8" }) |token| {
        try std.testing.expect(std.mem.find(u8, ir.written(), token) != null);
    }
}

test "SysV long double va_arg loads an aligned overflow slot" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emit(
        \\long double get(int first, ...) {
        \\    __builtin_va_list ap; __builtin_va_start(ap, first);
        \\    long double x = __builtin_va_arg(ap, long double);
        \\    __builtin_va_end(ap); return x;
        \\}
    , &diagnostics.writer, &ir.writer);
    try std.testing.expectEqualStrings("", diagnostics.written());
    for ([_][]const u8{ "load x86_fp80, ptr", "and i64", "i64 16", "llvm.va_start" }) |token| {
        try std.testing.expect(std.mem.find(u8, ir.written(), token) != null);
    }
}

test "SysV unsigned words convert to and from x87 without changing strict FP options" {
    var ir: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer ir.deinit();
    var diagnostics: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer diagnostics.deinit();
    try emitWithOptions(
        \\long double from_word(unsigned x) {return x;}
        \\unsigned to_word(long double x) {return x;}
    , &diagnostics.writer, &ir.writer, .{ .strict_fp = true, .trapping_math = true });
    try std.testing.expectEqualStrings("", diagnostics.written());
    for ([_][]const u8{ "zext i32", "trunc i64", "constrained.sitofp.f80.i64", "constrained.fptosi.i64.f80", "round.dynamic", "fpexcept.strict" }) |token| {
        try std.testing.expect(std.mem.find(u8, ir.written(), token) != null);
    }
}
