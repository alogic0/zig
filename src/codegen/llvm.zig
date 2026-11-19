const std = @import("std");
const Io = std.Io;
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const DW = std.dwarf;
const Builder = std.zig.llvm.Builder;
const builtin = @import("builtin");
const build_options = @import("build_options");

const Air = @import("../Air.zig");
const codegen = @import("../codegen.zig");
const Compilation = @import("../Compilation.zig");
const InternPool = @import("../InternPool.zig");
const link = @import("../link.zig");
const Module = @import("../Module.zig");
const target_util = @import("../target.zig");
const Type = @import("../Type.zig");
const Value = @import("../Value.zig");
const Zcu = @import("../Zcu.zig");
const aarch64_c_abi = @import("aarch64/abi.zig");
const FuncGen = @import("llvm/FuncGen.zig");
const isByRef = FuncGen.isByRef;
const fnReturnStrat = FuncGen.fnReturnStrat;
const iterateParamTypes = FuncGen.iterateParamTypes;
const ccAbiPromoteInt = FuncGen.ccAbiPromoteInt;

const log = std.log.scoped(.codegen);
const bindings = if (build_options.have_llvm)
    @import("llvm/bindings.zig")
else
    @compileError("LLVM unavailable");

pub fn legalizeFeatures(target: *const std.Target) ?*const Air.Legalize.Features {
    return switch (target.cpu.arch.endian()) {
        inline else => |endian| comptime &.init(.{
            .expand_int_from_float_safe = true,
            .expand_int_from_float_optimized_safe = true,

            .scalarize_bit_cast_array = true,
            // LLVM's `bitcast` on vectors places element 0 in the least significant bits on
            // little-endian targets, which matches our semantics; but it does the opposite on
            // big-endian targets, so in that case we need to scalarize.
            .scalarize_bit_cast_vector_non_elementwise = endian != .little,
        }),
    };
}

pub fn supportsTailCall(target: *const std.Target) bool {
    return switch (target.cpu.arch) {
        .wasm32, .wasm64 => target.cpu.has(.wasm, .tail_call),
        // Although these ISAs support tail calls, LLVM does not support tail calls on them.
        .mips, .mipsel, .mips64, .mips64el => false,
        .powerpc, .powerpcle, .powerpc64, .powerpc64le => false,
        else => true,
    };
}

// Avoid depending on `bindings.CodeModel` in the bitcode-only case.
const CodeModel = enum {
    default,
    tiny,
    small,
    kernel,
    medium,
    large,
};

fn codeModel(model: std.lang.CodeModel, target: *const std.Target) CodeModel {
    // Roughly match Clang's mapping of GCC code models to LLVM code models.
    return switch (model) {
        .default => .default,
        .extreme, .large => .large,
        .kernel => .kernel,
        .medany => if (target.cpu.arch.isRISCV()) .medium else .large,
        .medium => .medium,
        .medmid => .medium,
        .normal, .medlow, .small => .small,
        .tiny => .tiny,
    };
}

pub const Object = struct {
    gpa: Allocator,
    builder: Builder,

    /// The basename of the object file which will emitted by LLVM for the ZCU. Once it it emitted,
    /// this object file is passed to the active linker implementation as an ordinary link input.
    ///
    /// For the full path, use `Compilation.resolveEmitPath` with `kind == .temp`.
    out_bin_basename: []const u8,

    /// This pool contains only types (and not `@as(type, undefined)`). It has two purposes:
    ///
    /// * Lazily tracking ABI alignment of types, so that `@"align"` attributes can be set to a
    ///   type's ABI alignment before that type is fully resolved. Each type in the pool has a
    ///   corresponding entry in `lazy_abi_aligns`.
    ///
    /// * If `!Object.builder.strip`, lazily tracking debug information types, so that debug
    ///   information can handle indirect self-reference (and so that debug information works
    ///   correctly across incremental updates). Each type has a corresponding entry in
    ///   `debug_types`, provided that `Object.builder.strip` is `false`.
    type_pool: link.ConstPool,

    /// Keyed on `link.ConstPool.Index`.
    lazy_abi_aligns: std.ArrayList(Builder.Alignment.Lazy),

    debug_compile_unit: Builder.Metadata.Optional,

    debug_enums_fwd_ref: Builder.Metadata.Optional,
    debug_globals_fwd_ref: Builder.Metadata.Optional,

    debug_enums: std.ArrayList(Builder.Metadata),
    debug_globals: std.ArrayList(Builder.Metadata),

    debug_file_map: std.AutoHashMapUnmanaged(Zcu.File.Index, Builder.Metadata),

    /// Keyed on `link.ConstPool.Index`.
    debug_types: std.ArrayList(Builder.Metadata),
    /// Initially `.none`, set if the type `anyerror` is lowered to a debug type. The type will not
    /// actually be created until `emit`, which must resolve this reference with an appropriate enum
    /// type from the global error set.
    debug_anyerror_fwd_ref: Builder.Metadata.Optional,

    zcu: *Zcu,
    /// Maps a `Nav` to the corresponding LLVM global.
    nav_map: std.AutoHashMapUnmanaged(InternPool.Nav.Index, Builder.Global.Index),
    /// Same as `nav_map` but for UAVs (which are always global constants).
    uav_map: std.AutoHashMapUnmanaged(struct {
        val: InternPool.Index,
        @"addrspace": std.lang.AddressSpace,
    }, Builder.Variable.Index),
    /// Same as `uav_map` but for llvm values not originating from the frontend.
    const_map: std.AutoHashMapUnmanaged(Builder.Constant, Builder.Variable.Index),
    /// Maps enum types to their corresponding LLVM functions for implementing the `tag_name` instruction.
    enum_tag_name_map: std.AutoHashMapUnmanaged(InternPool.Index, Builder.Function.Index),
    /// Serves the same purpose as `enum_tag_name_map` but for the `is_named_enum_value` instruction.
    named_enum_map: std.AutoHashMapUnmanaged(InternPool.Index, Builder.Function.Index),
    /// Maps Zig types to LLVM types. The table memory is backed by the GPA of
    /// the compiler.
    /// TODO when InternPool garbage collection is implemented, this map needs
    /// to be garbage collected as well.
    type_map: TypeMap,
    /// The LLVM global table which holds the names corresponding to Zig errors.
    /// Note that the values are not added until `emit`, when all errors in
    /// the compilation are known.
    error_name_table: Builder.Variable.Index,
    /// Constant variable whose value is the number of errors in the Zcu.
    ///
    /// Initially `.none`---populated lazily by `getErrorsLen`.
    ///
    /// If this is not `.none`, the variable's initializer is set in `emit`.
    errors_len_variable: Builder.Variable.Index,

    /// Values for `@llvm.used`.
    used: std.ArrayList(Builder.Constant),

    /// Versioned compiler-owned AIR records captured while `updateFunc` still
    /// has access to AIR and Liveness. Emitted only when
    /// `ZLLVM_AIR_EXPORT_PATH` is set.
    zllvm_air_export: std.Io.Writer.Allocating,
    zllvm_air_function_count: usize,
    zllvm_aggregate_layout_facts: std.Io.Writer.Allocating,
    zllvm_aggregate_layout_fact_types: std.AutoHashMapUnmanaged(InternPool.Index, void),
    zllvm_error_union_call_facts: std.Io.Writer.Allocating,

    pub const Ptr = if (@import("../dev.zig").env.supports(.llvm_backend)) *Object else noreturn;

    const TypeMap = std.AutoHashMapUnmanaged(InternPool.Index, Builder.Type);

    pub fn create(arena: Allocator, zcu: *Zcu) !Ptr {
        const comp = zcu.comp;
        const gpa = comp.gpa;
        const target = zcu.getTarget();

        var builder = try Builder.init(.{
            .allocator = gpa,
            .strip = comp.config.debug_format == .strip,
            .name = comp.root_name,
            .target = target,
        });
        errdefer builder.deinit();

        const debug_compile_unit, const debug_enums_fwd_ref, const debug_globals_fwd_ref =
            if (!builder.strip) debug_info: {
                // We fully resolve all paths at this point to avoid lack of
                // source line info in stack traces or lack of debugging
                // information which, if relative paths were used, would be
                // very location dependent.
                // TODO: the only concern I have with this is WASI as either host or target, should
                // we leave the paths as relative then?
                // TODO: This is totally wrong. In dwarf, paths are encoded as relative to
                // a particular directory, and then the directory path is specified elsewhere.
                // In the compiler frontend we have it stored correctly in this
                // way already, but here we throw all that sweet information
                // into the garbage can by converting into absolute paths. What
                // a terrible tragedy.
                const compile_unit_dir = try zcu.main_mod.root.toAbsolute(&comp.dirs, arena);

                const debug_file = try builder.debugFile(
                    try builder.metadataString(comp.root_name),
                    try builder.metadataString(compile_unit_dir),
                );

                const debug_enums_fwd_ref = try builder.debugForwardReference();
                const debug_globals_fwd_ref = try builder.debugForwardReference();

                const debug_compile_unit = try builder.debugCompileUnit(
                    debug_file,
                    // Don't use the version string here; LLVM misparses it when it
                    // includes the git revision.
                    try builder.metadataStringFmt("zig {d}.{d}.{d}", .{
                        build_options.semver.major,
                        build_options.semver.minor,
                        build_options.semver.patch,
                    }),
                    debug_enums_fwd_ref,
                    debug_globals_fwd_ref,
                    .{ .optimized = comp.root_mod.optimize_mode != .debug },
                );

                try builder.addNamedMetadata(try builder.string("llvm.dbg.cu"), &.{debug_compile_unit});
                break :debug_info .{
                    debug_compile_unit.toOptional(),
                    debug_enums_fwd_ref.toOptional(),
                    debug_globals_fwd_ref.toOptional(),
                };
            } else .{
                Builder.Metadata.Optional.none,
                Builder.Metadata.Optional.none,
                Builder.Metadata.Optional.none,
            };

        const obj = try arena.create(Object);
        obj.* = .{
            .gpa = gpa,
            .builder = builder,
            .out_bin_basename = try std.zig.binNameAlloc(arena, .{
                .root_name = try std.fmt.allocPrint(arena, "{s}_zcu", .{comp.root_name}),
                .cpu_arch = target.cpu.arch,
                .os_tag = target.os.tag,
                .ofmt = target.ofmt,
                .abi = target.abi,
                .output_mode = .Obj,
            }),
            .type_pool = .empty,
            .lazy_abi_aligns = .empty,
            .debug_compile_unit = debug_compile_unit,
            .debug_enums_fwd_ref = debug_enums_fwd_ref,
            .debug_globals_fwd_ref = debug_globals_fwd_ref,
            .debug_enums = .empty,
            .debug_globals = .empty,
            .debug_file_map = .empty,
            .debug_types = .empty,
            .debug_anyerror_fwd_ref = .none,
            .zcu = zcu,
            .nav_map = .empty,
            .uav_map = .empty,
            .const_map = .empty,
            .enum_tag_name_map = .empty,
            .named_enum_map = .empty,
            .type_map = .empty,
            .error_name_table = .none,
            .errors_len_variable = .none,
            .used = .empty,
            .zllvm_air_export = .init(gpa),
            .zllvm_air_function_count = 0,
            .zllvm_aggregate_layout_facts = .init(gpa),
            .zllvm_aggregate_layout_fact_types = .empty,
            .zllvm_error_union_call_facts = .init(gpa),
        };
        return obj;
    }

    pub fn deinit(o: *Object) void {
        const gpa = o.gpa;
        o.type_pool.deinit(gpa);
        o.lazy_abi_aligns.deinit(gpa);
        o.debug_enums.deinit(gpa);
        o.debug_globals.deinit(gpa);
        o.debug_file_map.deinit(gpa);
        o.debug_types.deinit(gpa);
        o.nav_map.deinit(gpa);
        o.uav_map.deinit(gpa);
        o.const_map.deinit(gpa);
        o.enum_tag_name_map.deinit(gpa);
        o.named_enum_map.deinit(gpa);
        o.type_map.deinit(gpa);
        o.zllvm_air_export.deinit();
        o.zllvm_aggregate_layout_facts.deinit();
        o.zllvm_aggregate_layout_fact_types.deinit(o.gpa);
        o.zllvm_error_union_call_facts.deinit();
        o.builder.deinit();
        o.* = undefined;
    }

    fn genErrorNameTable(o: *Object) Allocator.Error!void {
        // If o.error_name_table is null, then it was not referenced by any instructions.
        if (o.error_name_table == .none) return;

        const zcu = o.zcu;
        const ip = &zcu.intern_pool;

        const error_name_list = ip.global_error_set.getNamesFromMainThread();
        const llvm_errors = try zcu.gpa.alloc(Builder.Constant, 1 + error_name_list.len);
        defer zcu.gpa.free(llvm_errors);

        // TODO: Address space
        const slice_ty = Type.slice_const_u8_sentinel_0;
        const llvm_usize_ty = try o.lowerType(.usize, .in_memory);
        const llvm_slice_ty = try o.lowerType(slice_ty, .in_memory);
        const llvm_table_ty = try o.builder.arrayType(1 + error_name_list.len, llvm_slice_ty);

        llvm_errors[0] = try o.builder.undefConst(llvm_slice_ty);
        for (llvm_errors[1..], error_name_list) |*llvm_error, name| {
            const name_string = try o.builder.stringNull(name.toSlice(ip));
            const name_init = try o.builder.stringConst(name_string);
            const name_llvm_variable = try o.builder.addVariable(.empty, name_init.typeOf(&o.builder), .default);
            try name_llvm_variable.setInitializer(name_init, &o.builder);
            name_llvm_variable.setMutability(.constant, &o.builder);
            name_llvm_variable.setAlignment(comptime .fromByteUnits(1), &o.builder);
            const llvm_global = name_llvm_variable.ptrConst(&o.builder).global;
            llvm_global.setLinkage(.private, &o.builder);
            llvm_global.setUnnamedAddr(.unnamed_addr, &o.builder);

            llvm_error.* = try o.builder.structConst(llvm_slice_ty, &.{
                name_llvm_variable.toConst(&o.builder),
                try o.builder.intConst(llvm_usize_ty, name_string.slice(&o.builder).?.len - 1),
            });
        }

        try o.error_name_table.setInitializer(
            try o.builder.arrayConst(llvm_table_ty, llvm_errors),
            &o.builder,
        );
    }

    fn genModuleLevelAssembly(object: *Object) Allocator.Error!void {
        const b = &object.builder;
        const gpa = b.gpa;
        b.module_asm.clearRetainingCapacity();
        for (object.zcu.global_assembly.values()) |assembly| {
            try b.module_asm.ensureUnusedCapacity(gpa, assembly.len + 1);
            b.module_asm.appendSliceAssumeCapacity(assembly);
            b.module_asm.appendAssumeCapacity('\n');
        }
        if (b.module_asm.last()) |last| {
            if (last != '\n') try b.module_asm.append(gpa, '\n');
        }
    }

    pub const EmitOptions = struct {
        pre_ir_path: ?[]const u8,
        pre_bc_path: ?[]const u8,
        bin_path: ?[:0]const u8,
        asm_path: ?[:0]const u8,
        post_ir_path: ?[:0]const u8,
        post_bc_path: ?[]const u8,

        is_debug: bool,
        is_small: bool,
        time_report: ?*Compilation.TimeReport,
        sanitize_thread: bool,
        fuzz: bool,
        lto: std.zig.LtoMode,
    };

    pub fn emit(o: *Object, pt: Zcu.PerThread, options: EmitOptions) link.Error!void {
        const zcu = o.zcu;
        const comp = zcu.comp;
        const io = comp.io;
        const diags = &comp.link_diags;

        try o.writeZllvmAirExport(io);
        if (comp.config.zllvm_provider == null and try o.emitZllvmIrWriterObject(io, options)) return;
        if (options.bin_path == null and
            options.asm_path == null and
            options.post_ir_path == null and
            options.post_bc_path == null and
            options.pre_ir_path == null and
            options.pre_bc_path == null)
        {
            return;
        }

        {
            if (o.errors_len_variable != .none) {
                const errors_len = zcu.intern_pool.global_error_set.getNamesFromMainThread().len;
                const init_val = try o.builder.intConst(try o.errorIntType(.in_memory), errors_len);
                try o.errors_len_variable.setInitializer(init_val, &o.builder);
            }
            try o.genErrorNameTable();
            try o.genModuleLevelAssembly();

            if (o.used.items.len > 0) {
                const array_llvm_ty = try o.builder.arrayType(o.used.items.len, .ptr);
                const init_val = try o.builder.arrayConst(array_llvm_ty, o.used.items);
                const compiler_used_variable = try o.builder.addVariable(
                    try o.builder.strtabString("llvm.used"),
                    array_llvm_ty,
                    .default,
                );
                try compiler_used_variable.setInitializer(init_val, &o.builder);
                compiler_used_variable.setSection(try o.builder.string("llvm.metadata"), &o.builder);
                compiler_used_variable.ptrConst(&o.builder).global.setLinkage(.appending, &o.builder);
            }

            if (!o.builder.strip) {
                if (o.debug_anyerror_fwd_ref.unwrap()) |fwd_ref| {
                    const debug_anyerror_type = try o.lowerDebugAnyerrorType();
                    o.builder.resolveDebugForwardReference(fwd_ref, debug_anyerror_type);
                }

                try o.flushTypePool(pt);

                o.builder.resolveDebugForwardReference(
                    o.debug_enums_fwd_ref.unwrap().?,
                    try o.builder.metadataTuple(o.debug_enums.items),
                );

                o.builder.resolveDebugForwardReference(
                    o.debug_globals_fwd_ref.unwrap().?,
                    try o.builder.metadataTuple(o.debug_globals.items),
                );
            }
        }

        {
            var module_flags = try std.array_list.Managed(Builder.Metadata).initCapacity(o.gpa, 11);
            defer module_flags.deinit();

            const behavior_error = try o.builder.metadataConstant(try o.builder.intConst(.i32, 1));
            const behavior_warning = try o.builder.metadataConstant(try o.builder.intConst(.i32, 2));
            const behavior_max = try o.builder.metadataConstant(try o.builder.intConst(.i32, 7));
            const behavior_min = try o.builder.metadataConstant(try o.builder.intConst(.i32, 8));

            if (target_util.llvmMachineAbi(&comp.root_mod.resolved_target.result)) |abi| {
                module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                    behavior_error,
                    (try o.builder.metadataString("target-abi")).toMetadata(),
                    (try o.builder.metadataString(abi)).toMetadata(),
                }));
            }

            const pic_level = target_util.picLevel(&comp.root_mod.resolved_target.result);
            if (comp.root_mod.pic) {
                module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                    behavior_min,
                    (try o.builder.metadataString("PIC Level")).toMetadata(),
                    try o.builder.metadataConstant(try o.builder.intConst(.i32, pic_level)),
                }));
            }

            if (comp.config.pie) {
                module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                    behavior_max,
                    (try o.builder.metadataString("PIE Level")).toMetadata(),
                    try o.builder.metadataConstant(try o.builder.intConst(.i32, pic_level)),
                }));
            }

            if (comp.root_mod.code_model != .default) {
                module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                    behavior_error,
                    (try o.builder.metadataString("Code Model")).toMetadata(),
                    try o.builder.metadataConstant(try o.builder.intConst(.i32, @as(
                        i32,
                        switch (codeModel(comp.root_mod.code_model, &comp.root_mod.resolved_target.result)) {
                            .default => unreachable,
                            .tiny => 0,
                            .small => 1,
                            .kernel => 2,
                            .medium => 3,
                            .large => 4,
                        },
                    ))),
                }));
            }

            if (!o.builder.strip) {
                module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                    behavior_warning,
                    (try o.builder.metadataString("Debug Info Version")).toMetadata(),
                    try o.builder.metadataConstant(try o.builder.intConst(.i32, 3)),
                }));

                switch (comp.config.debug_format) {
                    .strip => unreachable,
                    .dwarf => |f| {
                        module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                            behavior_max,
                            (try o.builder.metadataString("Dwarf Version")).toMetadata(),
                            try o.builder.metadataConstant(try o.builder.intConst(.i32, 4)),
                        }));

                        if (f == .@"64") {
                            module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                                behavior_max,
                                (try o.builder.metadataString("DWARF64")).toMetadata(),
                                try o.builder.metadataConstant(.@"1"),
                            }));
                        }
                    },
                    .code_view => {
                        module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                            behavior_warning,
                            (try o.builder.metadataString("CodeView")).toMetadata(),
                            try o.builder.metadataConstant(.@"1"),
                        }));
                    },
                }
            }

            const target = &comp.root_mod.resolved_target.result;
            if (target.os.tag == .windows and (target.cpu.arch == .x86_64 or target.cpu.arch == .x86)) {
                // Add the "RegCallv4" flag so that any functions using `x86_regcallcc` use regcall
                // v4, which is essentially a requirement on Windows. See corresponding logic in
                // `toLlvmCallConvTag`.
                module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                    behavior_max,
                    (try o.builder.metadataString("RegCallv4")).toMetadata(),
                    try o.builder.metadataConstant(.@"1"),
                }));
            }

            // The frontend should eventually offer options to control these.
            if (target.cpu.arch.isAarch64() and (target.os.tag == .openbsd or target.abi.isAndroid())) {
                module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                    behavior_min,
                    (try o.builder.metadataString("branch-target-enforcement")).toMetadata(),
                    try o.builder.metadataConstant(try o.builder.intConst(.i32, 2)),
                }));
                module_flags.appendAssumeCapacity(try o.builder.metadataTuple(&.{
                    behavior_min,
                    (try o.builder.metadataString("sign-return-address")).toMetadata(),
                    try o.builder.metadataConstant(try o.builder.intConst(.i32, 2)),
                }));
            }

            try o.builder.addNamedMetadata(try o.builder.string("llvm.module.flags"), module_flags.items);
        }

        if (comp.config.zllvm_provider) |provider| {
            if (options.asm_path != null or options.pre_bc_path != null or options.post_bc_path != null)
                return diags.fail("z_llvm object emission does not support assembly or bitcode output", .{});
            const bin = options.bin_path orelse return diags.fail("z_llvm object emission requires a binary output", .{});
            return provider.emit(comp, &o.builder, bin, options.pre_ir_path, options.post_ir_path);
        }

        const target_triple_sentinel =
            try o.gpa.dupeSentinel(u8, o.builder.target_triple.slice(&o.builder).?, 0);
        defer o.gpa.free(target_triple_sentinel);

        const emit_asm_msg = options.asm_path orelse "(none)";
        const emit_bin_msg = options.bin_path orelse "(none)";
        const post_llvm_ir_msg = options.post_ir_path orelse "(none)";
        const post_llvm_bc_msg = options.post_bc_path orelse "(none)";
        log.debug("emit LLVM object asm={s} bin={s} ir={s} bc={s}", .{
            emit_asm_msg, emit_bin_msg, post_llvm_ir_msg, post_llvm_bc_msg,
        });

        const context, const module = emit: {
            if (options.pre_ir_path) |path| {
                if (std.mem.eql(u8, path, "-")) {
                    o.builder.dump(io);
                } else {
                    o.builder.printToFilePath(io, Io.Dir.cwd(), path) catch |err| {
                        log.err("failed printing LLVM module to \"{s}\": {t}", .{ path, err });
                    };
                }
            }

            const bitcode = try o.builder.toBitcode(o.gpa, .{
                .name = "zig",
                .version = build_options.semver,
            });
            defer o.gpa.free(bitcode);

            if (options.pre_bc_path) |path| {
                var file = Io.Dir.cwd().createFile(io, path, .{}) catch |err|
                    return diags.fail("failed to create '{s}': {t}", .{ path, err });
                defer file.close(io);

                const ptr: [*]const u8 = @ptrCast(bitcode.ptr);
                file.writeStreamingAll(io, ptr[0..(bitcode.len * 4)]) catch |err|
                    return diags.fail("failed to write to '{s}': {t}", .{ path, err });
            }

            if (options.asm_path == null and options.bin_path == null and
                options.post_ir_path == null and options.post_bc_path == null) return;

            if (options.post_bc_path) |path| {
                var file = Io.Dir.cwd().createFile(io, path, .{}) catch |err|
                    return diags.fail("failed to create '{s}': {t}", .{ path, err });
                defer file.close(io);

                const ptr: [*]const u8 = @ptrCast(bitcode.ptr);
                file.writeStreamingAll(io, ptr[0..(bitcode.len * 4)]) catch |err|
                    return diags.fail("failed to write to '{s}': {t}", .{ path, err });
            }

            if (!build_options.have_llvm or !comp.config.use_lib_llvm) {
                return diags.fail("emitting without libllvm not implemented", .{});
            }

            initializeLLVMTarget(io, comp.root_mod.resolved_target.result.cpu.arch);

            const context: *bindings.Context = .create();
            errdefer context.dispose();

            const bitcode_memory_buffer = bindings.MemoryBuffer.createMemoryBufferWithMemoryRange(
                @ptrCast(bitcode.ptr),
                bitcode.len * 4,
                "BitcodeBuffer",
                bindings.Bool.False,
            );
            defer bitcode_memory_buffer.dispose();

            context.enableBrokenDebugInfoCheck();

            var module: *bindings.Module = undefined;
            if (context.parseBitcodeInContext2(bitcode_memory_buffer, &module).toBool() or context.getBrokenDebugInfo()) {
                return diags.fail("Failed to parse bitcode", .{});
            }
            break :emit .{ context, module };
        };
        defer context.dispose();

        var target: *bindings.Target = undefined;
        var error_message: [*:0]const u8 = undefined;
        if (bindings.Target.getFromTriple(target_triple_sentinel, &target, &error_message).toBool()) {
            defer bindings.disposeMessage(error_message);
            return diags.fail("LLVM failed to parse '{s}': {s}", .{ target_triple_sentinel, error_message });
        }

        const optimize_mode = comp.root_mod.optimize_mode;

        const opt_level: bindings.CodeGenOptLevel = if (optimize_mode == .debug)
            .None
        else
            .Aggressive;

        const reloc_mode: bindings.RelocMode = if (comp.root_mod.pic)
            .PIC
        else if (comp.config.link_mode == .dynamic)
            bindings.RelocMode.DynamicNoPIC
        else
            .Static;

        const code_model: bindings.CodeModel = switch (codeModel(comp.root_mod.code_model, &comp.root_mod.resolved_target.result)) {
            .default => .Default,
            .tiny => .Tiny,
            .small => .Small,
            .kernel => .Kernel,
            .medium => .Medium,
            .large => .Large,
        };

        const float_abi: bindings.TargetMachine.FloatABI = if (comp.root_mod.resolved_target.result.abi.float() == .hard)
            .Hard
        else
            .Soft;

        var target_machine = bindings.TargetMachine.create(
            target,
            target_triple_sentinel,
            if (comp.root_mod.resolved_target.result.cpu.model.llvm_name) |s| s.ptr else null,
            comp.root_mod.resolved_target.llvm_cpu_features.?,
            opt_level,
            reloc_mode,
            code_model,
            comp.function_sections,
            comp.data_sections,
            float_abi,
            if (target_util.llvmMachineAbi(&comp.root_mod.resolved_target.result)) |s| s.ptr else null,
            target_util.useEmulatedTls(&comp.root_mod.resolved_target.result),
        );
        errdefer target_machine.dispose();

        if (comp.llvm_opt_bisect_limit >= 0) {
            context.setOptBisectLimit(comp.llvm_opt_bisect_limit);
        }

        // Unfortunately, LLVM shits the bed when we ask for both binary and assembly.
        // So we call the entire pipeline multiple times if this is requested.
        // var error_message: [*:0]const u8 = undefined;
        var lowered_options: bindings.TargetMachine.EmitOptions = .{
            .is_debug = options.is_debug,
            .is_small = options.is_small,
            .time_report_out = null, // set below to make sure it's only set for a single `emitToFile`
            .tsan = options.sanitize_thread,
            .lto = switch (options.lto) {
                .none => .None,
                .thin => .ThinPreLink,
                .full => .FullPreLink,
            },
            .allow_fast_isel = true,
            // LLVM's RISC-V backend for some reason enables the machine outliner by default even
            // though it's clearly not ready and produces multiple miscompilations in our std tests.
            .allow_machine_outliner = !comp.root_mod.resolved_target.result.cpu.arch.isRISCV(),
            .asm_filename = null,
            .bin_filename = if (options.bin_path) |x| x.ptr else null,
            .llvm_ir_filename = if (options.post_ir_path) |x| x.ptr else null,
            .bitcode_filename = null,

            // `.coverage` value is only used when `.sancov` is enabled.
            .sancov = options.fuzz or comp.config.san_cov_trace_pc_guard,
            .coverage = .{
                .CoverageType = .Edge,
                // Works in tandem with Inline8bitCounters or InlineBoolFlag.
                // Zig does not yet implement its own version of this but it
                // needs to for better fuzzing logic.
                .IndirectCalls = false,
                .TraceBB = false,
                .TraceCmp = false,
                .TraceDiv = false,
                .TraceGep = false,
                .Use8bitCounters = false,
                .TracePC = false,
                .TracePCGuard = comp.config.san_cov_trace_pc_guard,
                // Zig emits its own inline 8-bit counters instrumentation.
                .Inline8bitCounters = false,
                .InlineBoolFlag = false,
                // Zig emits its own PC table instrumentation.
                .PCTable = false,
                .NoPrune = false,
                // Workaround for https://github.com/llvm/llvm-project/pull/106464
                .StackDepth = true,
                .TraceLoads = false,
                .TraceStores = false,
                .CollectControlFlow = false,
            },
        };
        if (options.asm_path != null and options.bin_path != null) {
            if (target_machine.emitToFile(module, &error_message, &lowered_options)) {
                defer bindings.disposeMessage(error_message);
                return diags.fail("LLVM failed to emit bin={s} ir={s}: {s}", .{
                    emit_bin_msg, post_llvm_ir_msg, error_message,
                });
            }
            lowered_options.bin_filename = null;
            lowered_options.llvm_ir_filename = null;
        }

        var time_report_c_str: [*:0]u8 = undefined;
        if (options.time_report != null) {
            lowered_options.time_report_out = &time_report_c_str;
        }

        lowered_options.asm_filename = if (options.asm_path) |x| x.ptr else null;
        if (target_machine.emitToFile(module, &error_message, &lowered_options)) {
            defer bindings.disposeMessage(error_message);
            return diags.fail("LLVM failed to emit asm={s} bin={s} ir={s} bc={s}: {s}", .{
                emit_asm_msg, emit_bin_msg, post_llvm_ir_msg, post_llvm_bc_msg, error_message,
            });
        }
        if (options.time_report) |tr| {
            defer std.c.free(time_report_c_str);
            const time_report_data = std.mem.span(time_report_c_str);
            assert(tr.llvm_pass_timings.len == 0);
            tr.llvm_pass_timings = try comp.gpa.dupe(u8, time_report_data);
        }
    }

    fn emitZllvmIrWriterObject(
        o: *Object,
        io: std.Io,
        options: EmitOptions,
    ) link.Error!bool {
        const zcu = o.zcu;
        const comp = zcu.comp;
        const diags = &comp.link_diags;
        const environ = comp.environ_map;
        if (!envFlag(environ, "ZIG_USE_ZLLVM_IR_WRITER")) return false;

        const bin_path = options.bin_path orelse
            return diags.fail("ZIG_USE_ZLLVM_IR_WRITER=1 requires object emission", .{});
        if (options.asm_path != null)
            return diags.fail("ZIG_USE_ZLLVM_IR_WRITER=1 does not support simultaneous assembly emission", .{});
        if (options.lto != .none)
            return diags.fail("ZIG_USE_ZLLVM_IR_WRITER=1 does not support LTO object emission", .{});

        const target = &comp.root_mod.resolved_target.result;
        if (target.cpu.arch != .x86_64 or target.os.tag != .linux) {
            return diags.fail("ZIG_USE_ZLLVM_IR_WRITER=1 only supports x86_64 Linux object emission; target={s}", .{
                o.builder.target_triple.slice(&o.builder).?,
            });
        }

        const pipeline = environ.get("ZLLVM_PIPELINE") orelse "preopt";
        if (!std.mem.eql(u8, pipeline, "preopt")) {
            return diags.fail("ZIG_USE_ZLLVM_IR_WRITER=1 requires ZLLVM_PIPELINE=preopt", .{});
        }
        const writer_mode = environ.get("ZLLVM_IR_WRITER_MODE") orelse
            return diags.fail("ZIG_USE_ZLLVM_IR_WRITER=1 requires ZLLVM_IR_WRITER_MODE=external", .{});
        if (!std.mem.eql(u8, writer_mode, "external")) {
            return diags.fail("ZIG_USE_ZLLVM_IR_WRITER=1 supports only ZLLVM_IR_WRITER_MODE=external; got {s}", .{writer_mode});
        }
        const mode = environ.get("ZLLVM_ZIG_MODE") orelse
            return diags.fail("ZIG_USE_ZLLVM_IR_WRITER=1 requires ZLLVM_ZIG_MODE", .{});
        const passes = zllvmAcceptedPipelineForMode(mode) orelse
            return diags.fail("ZIG_USE_ZLLVM_IR_WRITER=1 unsupported Zig mode: {s}", .{mode});
        const case_id = environ.get("ZLLVM_CASE_ID") orelse
            return diags.fail("ZIG_USE_ZLLVM_IR_WRITER=1 requires ZLLVM_CASE_ID", .{});
        const wrapper = environ.get("ZLLVM_WRAPPER") orelse
            return diags.fail("ZIG_USE_ZLLVM_IR_WRITER=1 requires ZLLVM_WRAPPER", .{});
        const ir_path = environ.get("ZLLVM_IR_PATH") orelse
            return diags.fail("ZIG_USE_ZLLVM_IR_WRITER=1 requires ZLLVM_IR_PATH", .{});
        const zllvm_exe = environ.get("ZLLVM_EXE") orelse
            return diags.fail("ZIG_USE_ZLLVM_IR_WRITER=1 requires ZLLVM_EXE=/path/to/z_llvm", .{});

        const gpa = comp.gpa;
        const optimized_ir_path = try std.fmt.allocPrint(gpa, "{s}.zllvm.writer.optimized.ll", .{bin_path});
        defer gpa.free(optimized_ir_path);

        if (isZllvmSourceOwnedDispatch(environ)) {
            try o.writeZllvmSourceOwnedSemanticDescriptor(io, wrapper, mode);
        }
        try runZllvmIrWriterEmitIr(comp, io, zllvm_exe, case_id, wrapper, mode);
        try runZllvmIrWriterCommand(comp, io, zllvm_exe, passes, ir_path, optimized_ir_path, "optimizer", case_id, wrapper, mode);
        try runZllvmIrWriterCommand(comp, io, zllvm_exe, null, optimized_ir_path, bin_path, "object", case_id, wrapper, mode);
        try o.writeZllvmIrWriterMarker(io, ir_path, bin_path, case_id, wrapper, mode, passes, writer_mode);
        return true;
    }

    fn writeZllvmIrWriterMarker(
        o: *Object,
        io: std.Io,
        ir_path: []const u8,
        object_path: []const u8,
        case_id: []const u8,
        wrapper: []const u8,
        mode: []const u8,
        passes: []const u8,
        writer_mode: []const u8,
    ) link.Error!void {
        const comp = o.zcu.comp;
        const diags = &comp.link_diags;
        const marker_path = comp.environ_map.get("ZLLVM_MARKER_PATH") orelse return;
        var file = Io.Dir.cwd().createFile(io, marker_path, .{}) catch |err|
            return diags.fail("failed to create z_llvm IR writer marker '{s}': {t}", .{ marker_path, err });
        defer file.close(io);

        var buffer: [1024]u8 = undefined;
        var writer = file.writer(io, &buffer);
        writer.interface.print(
            "pipeline=preopt zllvm_passes={s} target=x86_64-unknown-linux-gnu zig_target={s} object={s} ir={s} case_id={s} wrapper={s} mode={s} ir_writer=external ir_writer_mode={s}\n",
            .{
                passes,
                o.builder.target_triple.slice(&o.builder).?,
                object_path,
                ir_path,
                case_id,
                wrapper,
                mode,
                writer_mode,
            },
        ) catch |err|
            return diags.fail("failed to write z_llvm IR writer marker '{s}': {t}", .{ marker_path, err });
        writer.interface.flush() catch |err|
            return diags.fail("failed to flush z_llvm IR writer marker '{s}': {t}", .{ marker_path, err });
    }

    fn isZllvmSourceOwnedDispatch(environ: *const std.process.Environ.Map) bool {
        const dispatch = environ.get("ZLLVM_IR_WRITER_DISPATCH") orelse return false;
        return std.mem.eql(u8, dispatch, "source-owned");
    }

    fn writeZllvmSourceOwnedSemanticDescriptor(
        o: *Object,
        io: std.Io,
        wrapper: []const u8,
        mode: []const u8,
    ) link.Error!void {
        const comp = o.zcu.comp;
        const diags = &comp.link_diags;
        const environ = comp.environ_map;
        const descriptor_path = environ.get("ZLLVM_SEMANTIC_DESCRIPTOR_PATH") orelse
            return diags.fail("ZLLVM_IR_WRITER_DISPATCH=source-owned requires ZLLVM_SEMANTIC_DESCRIPTOR_PATH", .{});
        const source_fixture = environ.get("ZLLVM_SOURCE_FIXTURE") orelse "-";
        const source_tag_env_present = environ.get("ZLLVM_SOURCE_TAG") != null;
        const target = o.builder.target_triple.slice(&o.builder) orelse "-";
        const source_facts = collectZllvmCompilerFacts(o);

        var file = Io.Dir.cwd().createFile(io, descriptor_path, .{}) catch |err|
            return diags.fail("failed to create z_llvm source fact stream '{s}': {t}", .{ descriptor_path, err });
        defer file.close(io);

        var buffer: [4096]u8 = undefined;
        var writer = file.writer(io, &buffer);
        writer.interface.print(
            \\zllvm-source-facts-v1
            \\facts_contract_version=1
            \\facts_source=zig-compile-context
            \\facts_emitter=patched-zig-hook
            \\facts_payload=generic-compiler-facts
            \\root_source={s}
            \\wrapper={s}
            \\mode={s}
            \\target={s}
            \\fixture={s}
            \\source_tag={s}
            \\source_tag_env_present={s}
            \\fact=module|root_source|{s}
            \\fact=module|mode|{s}
            \\fact=module|target|{s}
            \\fact=function_count|{}
            \\fact=block_count|{}
            \\fact=instruction_count|{}
            \\fact=global_count|{}
            \\fact=tls_global_count|{}
            \\fact=main_function_name|{s}
            \\fact=main_return_type|{f}
            \\fact=main_param_count|{}
            \\fact=capability|functions|compiler-context
            \\fact=capability|params|compiler-context-llvm-builder
            \\fact=capability|return-types|compiler-context-llvm-builder
            \\fact=capability|blocks|compiler-context-llvm-builder
            \\fact=capability|instruction-categories|compiler-context-llvm-builder
            \\fact=capability|globals|compiler-context-llvm-builder
            \\fact=capability|tls|compiler-context-llvm-builder
            \\fact=capability|calls|compiler-context-llvm-builder
            \\fact=capability|atomics|compiler-context-llvm-builder
            \\fact=capability|inline-asm|unavailable-at-object-emit
            \\
        , .{
            o.zcu.main_mod.root_src_path,
            wrapper,
            mode,
            target,
            source_fixture,
            "-",
            if (source_tag_env_present) "present" else "not-present",
            o.zcu.main_mod.root_src_path,
            mode,
            target,
            source_facts.function_count,
            source_facts.block_count,
            source_facts.instruction_count,
            source_facts.global_count,
            source_facts.tls_global_count,
            source_facts.main_function_name,
            source_facts.main_return_type.fmt(&o.builder, .percent),
            source_facts.main_param_count,
        }) catch |err|
            return diags.fail("failed to write z_llvm source fact stream '{s}': {t}", .{ descriptor_path, err });
        writeZllvmFunctionFacts(&writer.interface, o) catch |err|
            return diags.fail("failed to write z_llvm function facts '{s}': {t}", .{ descriptor_path, err });
        writeZllvmInstructionCategoryFacts(&writer.interface, source_facts) catch |err|
            return diags.fail("failed to write z_llvm instruction category facts '{s}': {t}", .{ descriptor_path, err });
        writer.interface.flush() catch |err|
            return diags.fail("failed to flush z_llvm source fact stream '{s}': {t}", .{ descriptor_path, err });
    }

    fn writeZllvmAirExport(
        o: *Object,
        io: std.Io,
    ) link.Error!void {
        const comp = o.zcu.comp;
        const diags = &comp.link_diags;
        const export_path = comp.environ_map.get("ZLLVM_AIR_EXPORT_PATH") orelse return;
        if (!build_options.enable_debug_extensions)
            return diags.fail("ZLLVM_AIR_EXPORT_PATH requires a compiler built with debug extensions", .{});
        const target = o.builder.target_triple.slice(&o.builder) orelse "-";
        const root_source = o.zcu.main_mod.root_src_path;
        const wrapper = comp.environ_map.get("ZLLVM_WRAPPER") orelse root_source;
        const mode = switch (comp.root_mod.optimize_mode) {
            .debug => "Debug",
            .fast => "ReleaseFast",
            .safe => "ReleaseSafe",
            .small => "ReleaseSmall",
        };

        var file = Io.Dir.cwd().createFile(io, export_path, .{}) catch |err|
            return diags.fail("failed to create z_llvm AIR export '{s}': {t}", .{ export_path, err });
        defer file.close(io);

        var buffer: [4096]u8 = undefined;
        var writer = file.writer(io, &buffer);
        writer.interface.print(
            \\zllvm-air-export-v1
            \\contract_version=1
            \\payload=zig-air-print-v1
            \\producer=patched-zig-llvm-update-func
            \\root_source={s}
            \\wrapper={s}
            \\mode={s}
            \\target={s}
            \\function_count={}
            \\global_count={}
            \\
        , .{
            root_source,
            wrapper,
            mode,
            target,
            o.zllvm_air_function_count,
            o.builder.variables.items.len,
        }) catch |err|
            return diags.fail("failed to write z_llvm AIR export header '{s}': {t}", .{ export_path, err });

        for (o.builder.variables.items, 0..) |variable, variable_i| {
            const variable_index: Builder.Variable.Index = @enumFromInt(variable_i);
            const global_index = variable_index.ptrConst(&o.builder).global;
            const name = global_index.name(&o.builder).slice(&o.builder) orelse "";
            var type_buffer: std.Io.Writer.Allocating = .init(o.gpa);
            defer type_buffer.deinit();
            type_buffer.writer.print("{f}", .{variable_index.typeOf(&o.builder).fmt(&o.builder, .percent)}) catch
                return error.OutOfMemory;
            const type_text = type_buffer.written();
            var initializer_buffer: std.Io.Writer.Allocating = .init(o.gpa);
            defer initializer_buffer.deinit();
            if (variable.init == .no_init) {
                initializer_buffer.writer.writeAll("-") catch return error.OutOfMemory;
            } else {
                initializer_buffer.writer.print("{f}", .{
                    variable.init.fmt(&o.builder, .{}),
                }) catch return error.OutOfMemory;
            }
            const initializer_text = initializer_buffer.written();
            writer.interface.print(
                "global_begin\nname_bytes={}\n{s}\ntype_bytes={}\n{s}\nthread_local={s}\nconstant={s}\ninitializer_bytes={}\n{s}\nglobal_end\n",
                .{
                    name.len,
                    name,
                    type_text.len,
                    type_text,
                    @tagName(variable.thread_local),
                    if (variable.mutability == .constant) "true" else "false",
                    initializer_text.len,
                    initializer_text,
                },
            ) catch |err|
                return diags.fail("failed to write z_llvm AIR export global '{s}': {t}", .{ export_path, err });
        }

        const aggregate_layout_facts = o.zllvm_aggregate_layout_facts.written();
        if (aggregate_layout_facts.len != 0) {
            writer.interface.print(
                "aggregate_layout_facts_bytes={}\n{s}\n",
                .{ aggregate_layout_facts.len, aggregate_layout_facts },
            ) catch |err|
                return diags.fail("failed to write z_llvm aggregate layout facts '{s}': {t}", .{ export_path, err });
        }
        const error_union_call_facts = o.zllvm_error_union_call_facts.written();
        if (error_union_call_facts.len != 0) {
            writer.interface.print(
                "error_union_call_facts_bytes={}\n{s}\n",
                .{ error_union_call_facts.len, error_union_call_facts },
            ) catch |err|
                return diags.fail("failed to write z_llvm error-union call facts '{s}': {t}", .{ export_path, err });
        }

        writer.interface.writeAll(o.zllvm_air_export.written()) catch |err|
            return diags.fail("failed to write z_llvm AIR function records '{s}': {t}", .{ export_path, err });
        writer.interface.flush() catch |err|
            return diags.fail("failed to flush z_llvm AIR export '{s}': {t}", .{ export_path, err });
    }

    fn captureZllvmAirFunction(
        o: *Object,
        pt: Zcu.PerThread,
        function_name: []const u8,
        function_type: Type,
        air: *const Air,
        liveness: *const ?Air.Liveness,
    ) error{OutOfMemory}!void {
        if (!build_options.enable_debug_extensions) return;
        if (o.zcu.comp.environ_map.get("ZLLVM_AIR_EXPORT_PATH") == null) return;

        if (o.zcu.comp.environ_map.get("ZLLVM_DISABLE_AGGREGATE_LAYOUT_FACTS") == null) {
            try o.captureZllvmAggregateLayoutFacts(pt, function_type, air);
        }
        try o.captureZllvmErrorUnionCallFacts(pt, function_name, function_type, air);

        var type_buffer: std.Io.Writer.Allocating = .init(o.gpa);
        defer type_buffer.deinit();
        type_buffer.writer.print("{f}", .{function_type.fmt(pt.zcu)}) catch return error.OutOfMemory;

        var air_buffer: std.Io.Writer.Allocating = .init(o.gpa);
        defer air_buffer.deinit();
        air.write(&air_buffer.writer, pt.zcu, liveness.*) catch return error.OutOfMemory;

        var structured_air_buffer: std.Io.Writer.Allocating = .init(o.gpa);
        defer structured_air_buffer.deinit();
        try writeZllvmStructuredAir(&structured_air_buffer.writer, pt, air);

        var structured_air_v2_buffer: std.Io.Writer.Allocating = .init(o.gpa);
        defer structured_air_v2_buffer.deinit();
        try writeZllvmStructuredAirV2(&structured_air_v2_buffer.writer, pt, air);

        const type_text = type_buffer.written();
        const air_text = air_buffer.written();
        const structured_air_text = structured_air_buffer.written();
        const structured_air_v2_text = structured_air_v2_buffer.written();
        o.zllvm_air_export.writer.print(
            "function_begin\nname_bytes={}\n{s}\ntype_bytes={}\n{s}\ninstruction_count={}\nmain_body_count={}\nliveness={s}\nair_bytes={}\n{s}\nstructured_air_bytes={}\n{s}\nstructured_air_v2_bytes={}\n{s}\nfunction_end\n",
            .{
                function_name.len,
                function_name,
                type_text.len,
                type_text,
                air.instructions.len,
                air.getMainBody().len,
                if (liveness.* != null) "present" else "absent",
                air_text.len,
                air_text,
                structured_air_text.len,
                structured_air_text,
                structured_air_v2_text.len,
                structured_air_v2_text,
            },
        ) catch return error.OutOfMemory;
        o.zllvm_air_function_count += 1;
    }

    fn writeZllvmStructuredAir(
        writer: *std.Io.Writer,
        pt: Zcu.PerThread,
        air: *const Air,
    ) error{OutOfMemory}!void {
        _ = pt;
        writer.print("structured_air-v1\n", .{}) catch return error.OutOfMemory;
        const main_body = air.getMainBody();
        try writeZllvmAirBody(writer, "main", null, main_body);

        const tags = air.instructions.items(.tag);
        for (tags, 0..) |tag, raw_index| {
            const type_text = "-";
            writer.print(
                "inst|{}|{s}|{}|{s}\n",
                .{ raw_index, @tagName(tag), type_text.len, type_text },
            ) catch return error.OutOfMemory;
        }
        try writeZllvmReachableAirBodies(writer, air, main_body);
        writer.print("structured_air_end\n", .{}) catch return error.OutOfMemory;
    }

    fn writeZllvmStructuredAirV2(
        writer: *std.Io.Writer,
        pt: Zcu.PerThread,
        air: *const Air,
    ) error{OutOfMemory}!void {
        writer.print("structured_air-v2\n", .{}) catch return error.OutOfMemory;
        const tags = air.instructions.items(.tag);
        const datas = air.instructions.items(.data);
        for (tags, 0..) |tag, raw_index| {
            const inst: Air.Inst.Index = @enumFromInt(raw_index);
            const ip = &pt.zcu.intern_pool;
            var result_type_buffer: std.Io.Writer.Allocating = .init(pt.zcu.gpa);
            defer result_type_buffer.deinit();
            if (zllvmStaticAirResultType(tag)) |static_result_type| {
                result_type_buffer.writer.writeAll(static_result_type) catch return error.OutOfMemory;
            } else if (tag == .shuffle_one) {
                if (zllvmTryUnwrapShuffleOne(pt, air, inst)) |shuffle| {
                    result_type_buffer.writer.print("{f}", .{shuffle.result_ty.fmt(pt.zcu)}) catch return error.OutOfMemory;
                } else {
                    result_type_buffer.writer.writeAll("typed-result") catch return error.OutOfMemory;
                }
            } else if (zllvmTypedResultAirTag(tag)) {
                result_type_buffer.writer.print("{f}", .{air.typeOfIndex(inst, ip).fmt(pt.zcu)}) catch return error.OutOfMemory;
            } else {
                result_type_buffer.writer.writeAll("typed-result") catch return error.OutOfMemory;
            }
            const result_type = result_type_buffer.written();
            writer.print(
                "typed_inst|{}|{s}|{}|{s}|",
                .{ raw_index, @tagName(tag), result_type.len, result_type },
            ) catch return error.OutOfMemory;
            if (zllvmAirBinOpTag(tag)) {
                const bin_op = datas[raw_index].bin_op;
                writer.print("bin_op|2", .{}) catch return error.OutOfMemory;
                try writeZllvmAirTypedOperand(writer, pt, air, "ref", bin_op.lhs);
                try writeZllvmAirTypedOperand(writer, pt, air, "ref", bin_op.rhs);
                writer.print("|2", .{}) catch return error.OutOfMemory;
                try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", bin_op.lhs);
                try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand1_text", bin_op.rhs);
            } else switch (tag) {
                .arg => writer.print("arg|0", .{}) catch return error.OutOfMemory,
                .alloc => {
                    const pointer_ty = air.typeOfIndex(inst, ip);
                    if (pointer_ty.zigTypeTag(pt.zcu) == .pointer) {
                        const allocated_ty = pointer_ty.childType(pt.zcu);
                        writer.print("alloc|0|1", .{}) catch return error.OutOfMemory;
                        var allocated_type_buffer: std.Io.Writer.Allocating = .init(pt.zcu.gpa);
                        defer allocated_type_buffer.deinit();
                        allocated_type_buffer.writer.print("{f}", .{allocated_ty.fmt(pt.zcu)}) catch return error.OutOfMemory;
                        try writeZllvmAirStringDetail(writer, "allocated_type", allocated_type_buffer.written());
                    } else {
                        writer.print("alloc|0|0", .{}) catch return error.OutOfMemory;
                    }
                },
                .br => {
                    const br = datas[raw_index].br;
                    writer.print("br|2", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirControlOperand(writer, "block", @intFromEnum(br.block_inst), "block");
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", br.operand);
                    writer.print("|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand1_text", br.operand);
                },
                .cond_br => {
                    const cond_br = air.unwrapCondBr(inst);
                    writer.print("cond_br|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", cond_br.condition);
                    writer.print("|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", cond_br.condition);
                },
                .repeat => {
                    const repeat = datas[raw_index].repeat;
                    writer.print("repeat|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirControlOperand(writer, "loop", @intFromEnum(repeat.loop_inst), "loop");
                },
                .call,
                .call_always_tail,
                .call_never_tail,
                .call_never_inline,
                => {
                    const air_call = air.unwrapCall(inst);
                    writer.print("call|{}", .{air_call.args.len + 1}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "callee", air_call.callee);
                    for (air_call.args) |arg| try writeZllvmAirTypedOperand(writer, pt, air, "arg", arg);
                    writer.print("|{}", .{air_call.args.len + 2}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "callee_text", air_call.callee);
                    for (air_call.args, 0..) |arg, arg_index| {
                        var key_buffer: [32]u8 = undefined;
                        const key = std.fmt.bufPrint(&key_buffer, "operand{}_text", .{arg_index + 1}) catch return error.OutOfMemory;
                        try writeZllvmAirTypedOperandTextDetail(writer, pt, key, arg);
                    }
                    try writeZllvmAirCallSignatureDetail(writer, pt, air, air_call.callee);
                },
                .ret, .ret_safe => {
                    writer.print("un_op|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", datas[raw_index].un_op);
                    writer.print("|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", datas[raw_index].un_op);
                },
                .store, .store_safe => {
                    const bin_op = datas[raw_index].bin_op;
                    writer.print("store|2", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", bin_op.lhs);
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", bin_op.rhs);
                    writer.print("|2", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", bin_op.lhs);
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand1_text", bin_op.rhs);
                },
                .set_union_tag => {
                    const bin_op = datas[raw_index].bin_op;
                    const tag_index = zllvmUnionTagFieldIndex(pt, air, bin_op.lhs, bin_op.rhs);
                    writer.print("bin_op|2", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", bin_op.lhs);
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", bin_op.rhs);
                    writer.print("|{}", .{4 + @as(usize, @intFromBool(tag_index != null))}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", bin_op.lhs);
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand1_text", bin_op.rhs);
                    try writeZllvmAirStringDetail(writer, "union_tag_contract", "zllvm-union-tag-facts-v1");
                    try writeZllvmAirU32Detail(writer, "bit_width", @intCast(air.typeOf(bin_op.rhs, ip).bitSize(pt.zcu)));
                    if (tag_index) |index| try writeZllvmAirU32Detail(writer, "tag_index", index);
                },
                .union_init => {
                    const ty_pl = datas[raw_index].ty_pl;
                    const union_init = air.extraData(Air.UnionInit, ty_pl.payload).data;
                    const union_ty = ty_pl.ty;
                    const bit_width: u32 = if (union_ty.unionTagTypeRuntime(pt.zcu)) |tag_ty|
                        @intCast(tag_ty.bitSize(pt.zcu))
                    else
                        0;
                    writer.print("ty_pl|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", union_init.init);
                    writer.print("|4", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", union_init.init);
                    try writeZllvmAirStringDetail(writer, "union_tag_contract", "zllvm-union-tag-facts-v1");
                    try writeZllvmAirU32Detail(writer, "field_index", union_init.field_index);
                    try writeZllvmAirU32Detail(writer, "bit_width", bit_width);
                },
                .load,
                .int_cast,
                .int_cast_safe,
                .trunc,
                .bit_cast,
                .bit_cast_safe,
                .fpext,
                .fptrunc,
                .float_from_int,
                .int_from_float,
                .int_from_float_safe,
                .addrspace_cast,
                .optional_payload,
                .optional_payload_ptr,
                .wrap_optional,
                .unwrap_errunion_payload,
                .unwrap_errunion_err,
                .unwrap_errunion_payload_ptr,
                .unwrap_errunion_err_ptr,
                .wrap_errunion_payload,
                .wrap_errunion_err,
                .slice_len,
                .slice_ptr,
                .ptr_slice_len_ptr,
                .ptr_slice_ptr_ptr,
                .array_to_slice,
                => {
                    const ty_op = datas[raw_index].ty_op;
                    writer.print("ty_op|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", ty_op.operand);
                    writer.print("|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", ty_op.operand);
                },
                .get_union_tag => {
                    const ty_op = datas[raw_index].ty_op;
                    writer.print("ty_op|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", ty_op.operand);
                    writer.print("|3", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", ty_op.operand);
                    try writeZllvmAirStringDetail(writer, "union_tag_contract", "zllvm-union-tag-facts-v1");
                    try writeZllvmAirU32Detail(writer, "bit_width", @intCast(ty_op.ty.bitSize(pt.zcu)));
                },
                .byte_swap => {
                    const ty_op = datas[raw_index].ty_op;
                    writer.print("ty_op|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", ty_op.operand);
                    writer.print("|3", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", ty_op.operand);
                    try writeZllvmAirStringDetail(writer, "byte_swap_contract", "zllvm-byte-swap-v1");
                    try writeZllvmAirU32Detail(writer, "bit_width", @intCast(ty_op.ty.bitSize(pt.zcu)));
                },
                .clz => {
                    const ty_op = datas[raw_index].ty_op;
                    const operand_ty = air.typeOf(ty_op.operand, ip);
                    writer.print("ty_op|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", ty_op.operand);
                    const is_integer_operand = operand_ty.isAbiInt(pt.zcu);
                    const detail_count: usize = if (is_integer_operand) 4 else 5;
                    writer.print("|{}", .{detail_count}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", ty_op.operand);
                    try writeZllvmAirStringDetail(writer, "clz_contract", "zllvm-clz-v1");
                    if (is_integer_operand) {
                        const operand_info = operand_ty.intInfo(pt.zcu);
                        try writeZllvmAirU32Detail(writer, "bit_width", @intCast(operand_ty.bitSize(pt.zcu)));
                        try writeZllvmAirU32Detail(writer, "operand_signed", @intFromBool(operand_info.signedness == .signed));
                    } else {
                        try writeZllvmAirStringDetail(writer, "operand_kind", "non-integer");
                        try writeZllvmAirU32Detail(writer, "unsupported_non_integer", 1);
                        try writeZllvmAirStringDetail(writer, "result_type", @tagName(ty_op.ty.zigTypeTag(pt.zcu)));
                    }
                },
                .ctz => {
                    const ty_op = datas[raw_index].ty_op;
                    const operand_ty = air.typeOf(ty_op.operand, ip);
                    writer.print("ty_op|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", ty_op.operand);
                    const is_integer_operand = operand_ty.isAbiInt(pt.zcu);
                    const detail_count: usize = if (is_integer_operand) 4 else 5;
                    writer.print("|{}", .{detail_count}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", ty_op.operand);
                    try writeZllvmAirStringDetail(writer, "ctz_contract", "zllvm-ctz-v1");
                    if (is_integer_operand) {
                        const operand_info = operand_ty.intInfo(pt.zcu);
                        try writeZllvmAirU32Detail(writer, "bit_width", @intCast(operand_ty.bitSize(pt.zcu)));
                        try writeZllvmAirU32Detail(writer, "operand_signed", @intFromBool(operand_info.signedness == .signed));
                    } else {
                        try writeZllvmAirStringDetail(writer, "operand_kind", "non-integer");
                        try writeZllvmAirU32Detail(writer, "unsupported_non_integer", 1);
                        try writeZllvmAirStringDetail(writer, "result_type", @tagName(ty_op.ty.zigTypeTag(pt.zcu)));
                    }
                },
                .popcount => {
                    const ty_op = datas[raw_index].ty_op;
                    const operand_ty = air.typeOf(ty_op.operand, ip);
                    writer.print("ty_op|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", ty_op.operand);
                    const is_integer_operand = operand_ty.isAbiInt(pt.zcu);
                    const detail_count: usize = if (is_integer_operand) 4 else 5;
                    writer.print("|{}", .{detail_count}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", ty_op.operand);
                    try writeZllvmAirStringDetail(writer, "popcount_contract", "zllvm-popcount-v1");
                    if (is_integer_operand) {
                        const operand_info = operand_ty.intInfo(pt.zcu);
                        try writeZllvmAirU32Detail(writer, "bit_width", @intCast(operand_ty.bitSize(pt.zcu)));
                        try writeZllvmAirU32Detail(writer, "operand_signed", @intFromBool(operand_info.signedness == .signed));
                    } else {
                        try writeZllvmAirStringDetail(writer, "operand_kind", "non-integer");
                        try writeZllvmAirU32Detail(writer, "unsupported_non_integer", 1);
                        try writeZllvmAirStringDetail(writer, "result_type", @tagName(ty_op.ty.zigTypeTag(pt.zcu)));
                    }
                },
                .bit_reverse => {
                    const ty_op = datas[raw_index].ty_op;
                    const operand_ty = air.typeOf(ty_op.operand, ip);
                    writer.print("ty_op|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", ty_op.operand);
                    const is_integer_operand = operand_ty.isAbiInt(pt.zcu);
                    const detail_count: usize = if (is_integer_operand) 4 else 5;
                    writer.print("|{}", .{detail_count}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", ty_op.operand);
                    try writeZllvmAirStringDetail(writer, "bit_reverse_contract", "zllvm-bit-reverse-v1");
                    if (is_integer_operand) {
                        const operand_info = operand_ty.intInfo(pt.zcu);
                        try writeZllvmAirU32Detail(writer, "bit_width", @intCast(operand_ty.bitSize(pt.zcu)));
                        try writeZllvmAirU32Detail(writer, "operand_signed", @intFromBool(operand_info.signedness == .signed));
                    } else {
                        try writeZllvmAirStringDetail(writer, "operand_kind", "non-integer");
                        try writeZllvmAirU32Detail(writer, "unsupported_non_integer", 1);
                        try writeZllvmAirStringDetail(writer, "result_type", @tagName(ty_op.ty.zigTypeTag(pt.zcu)));
                    }
                },
                .abs => {
                    const ty_op = datas[raw_index].ty_op;
                    const operand_ty = air.typeOf(ty_op.operand, ip);
                    writer.print("ty_op|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", ty_op.operand);
                    const is_integer_operand = operand_ty.isAbiInt(pt.zcu);
                    const detail_count: usize = if (is_integer_operand) 4 else 5;
                    writer.print("|{}", .{detail_count}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", ty_op.operand);
                    try writeZllvmAirStringDetail(writer, "abs_contract", "zllvm-abs-v1");
                    if (is_integer_operand) {
                        const operand_info = operand_ty.intInfo(pt.zcu);
                        try writeZllvmAirU32Detail(writer, "bit_width", @intCast(ty_op.ty.bitSize(pt.zcu)));
                        try writeZllvmAirU32Detail(writer, "operand_signed", @intFromBool(operand_info.signedness == .signed));
                    } else {
                        try writeZllvmAirStringDetail(writer, "operand_kind", "non-integer");
                        try writeZllvmAirU32Detail(writer, "unsupported_non_integer", 1);
                        try writeZllvmAirStringDetail(writer, "result_type", @tagName(ty_op.ty.zigTypeTag(pt.zcu)));
                    }
                },
                .neg => {
                    const operand = datas[raw_index].un_op;
                    const operand_ty = air.typeOf(operand, ip);
                    const result_ty = air.typeOfIndex(inst, ip);
                    writer.print("un_op|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", operand);
                    const operand_tag = operand_ty.zigTypeTag(pt.zcu);
                    const is_integer_operand = operand_ty.isAbiInt(pt.zcu);
                    const is_float_operand = operand_tag == .float;
                    const detail_count: usize = if (is_integer_operand) 5 else if (is_float_operand) 4 else 5;
                    writer.print("|{}", .{detail_count}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", operand);
                    try writeZllvmAirStringDetail(writer, "neg_contract", "zllvm-neg-v1");
                    if (is_integer_operand) {
                        const operand_info = operand_ty.intInfo(pt.zcu);
                        try writeZllvmAirStringDetail(writer, "operand_kind", "integer");
                        try writeZllvmAirU32Detail(writer, "bit_width", @intCast(operand_ty.bitSize(pt.zcu)));
                        try writeZllvmAirU32Detail(writer, "operand_signed", @intFromBool(operand_info.signedness == .signed));
                    } else if (is_float_operand) {
                        try writeZllvmAirStringDetail(writer, "operand_kind", "float");
                        try writeZllvmAirU32Detail(writer, "bit_width", @intCast(operand_ty.bitSize(pt.zcu)));
                    } else {
                        try writeZllvmAirStringDetail(writer, "operand_kind", "unsupported");
                        try writeZllvmAirU32Detail(writer, "unsupported_operand", 1);
                        try writeZllvmAirStringDetail(writer, "result_type", @tagName(result_ty.zigTypeTag(pt.zcu)));
                    }
                },
                .error_set_has_value => {
                    const ty_op = datas[raw_index].ty_op;
                    writer.print("ty_op|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", ty_op.operand);
                    writer.print("|3", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", ty_op.operand);
                    try writeZllvmAirStringDetail(writer, "error_set_has_value_contract", "zllvm-error-set-has-value-v1");
                    var error_set_type_buffer: std.Io.Writer.Allocating = .init(pt.zcu.gpa);
                    defer error_set_type_buffer.deinit();
                    error_set_type_buffer.writer.print("{f}", .{ty_op.ty.fmt(pt.zcu)}) catch return error.OutOfMemory;
                    try writeZllvmAirStringDetail(writer, "error_set_type", error_set_type_buffer.written());
                },
                .splat => {
                    const ty_op = datas[raw_index].ty_op;
                    const result_ty = ty_op.ty;
                    const operand_ty = air.typeOf(ty_op.operand, ip);
                    const is_vector_result = result_ty.zigTypeTag(pt.zcu) == .vector;
                    writer.print("ty_op|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", ty_op.operand);
                    writer.print("|{}", .{if (is_vector_result) @as(usize, 6) else @as(usize, 3)}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", ty_op.operand);
                    try writeZllvmAirStringDetail(writer, "splat_contract", "zllvm-splat-v1");
                    if (is_vector_result) {
                        const elem_ty = result_ty.childType(pt.zcu);
                        try writeZllvmAirU32Detail(writer, "vector_len", @intCast(result_ty.vectorLen(pt.zcu)));
                        try writeZllvmAirU32Detail(writer, "elem_bit_width", @intCast(elem_ty.bitSize(pt.zcu)));
                        try writeZllvmAirStringDetail(writer, "elem_type", @tagName(elem_ty.zigTypeTag(pt.zcu)));
                        try writeZllvmAirStringDetail(writer, "operand_type", @tagName(operand_ty.zigTypeTag(pt.zcu)));
                    } else {
                        try writeZllvmAirU32Detail(writer, "unsupported_non_vector", 1);
                    }
                },
                .reduce, .reduce_optimized => {
                    const reduce = datas[raw_index].reduce;
                    const operand_ty = air.typeOf(reduce.operand, ip);
                    const is_vector_operand = operand_ty.zigTypeTag(pt.zcu) == .vector;
                    writer.print("reduce|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", reduce.operand);
                    writer.print("|{}", .{if (is_vector_operand) @as(usize, 7) else @as(usize, 4)}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", reduce.operand);
                    try writeZllvmAirStringDetail(writer, "reduce_contract", "zllvm-reduce-v1");
                    try writeZllvmAirStringDetail(writer, "reduce_operation", @tagName(reduce.operation));
                    if (is_vector_operand) {
                        const elem_ty = operand_ty.childType(pt.zcu);
                        try writeZllvmAirU32Detail(writer, "vector_len", @intCast(operand_ty.vectorLen(pt.zcu)));
                        try writeZllvmAirU32Detail(writer, "elem_bit_width", @intCast(elem_ty.bitSize(pt.zcu)));
                        try writeZllvmAirStringDetail(writer, "elem_type", @tagName(elem_ty.zigTypeTag(pt.zcu)));
                        try writeZllvmAirStringDetail(writer, "result_type", @tagName(air.typeOfIndex(inst, ip).zigTypeTag(pt.zcu)));
                    } else {
                        try writeZllvmAirStringDetail(writer, "operand_type", @tagName(operand_ty.zigTypeTag(pt.zcu)));
                        try writeZllvmAirU32Detail(writer, "unsupported_non_vector", 1);
                    }
                },
                .shuffle_one => {
                    if (zllvmTryUnwrapShuffleOne(pt, air, inst)) |shuffle| {
                        const result_ty = shuffle.result_ty;
                        const elem_ty = result_ty.childType(pt.zcu);
                        var details_count: usize = 5 + shuffle.mask.len;
                        for (shuffle.mask) |raw_mask| {
                            switch (raw_mask.unwrap()) {
                                .elem => {},
                                .value => details_count += 1,
                            }
                        }
                        writer.print("shuffle_one|1", .{}) catch return error.OutOfMemory;
                        try writeZllvmAirTypedOperand(writer, pt, air, "ref", shuffle.operand);
                        writer.print("|{}", .{details_count}) catch return error.OutOfMemory;
                        try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", shuffle.operand);
                        try writeZllvmAirStringDetail(writer, "shuffle_one_contract", "zllvm-shuffle-one-v1");
                        try writeZllvmAirU32Detail(writer, "vector_len", @intCast(result_ty.vectorLen(pt.zcu)));
                        try writeZllvmAirU32Detail(writer, "elem_bit_width", @intCast(elem_ty.bitSize(pt.zcu)));
                        try writeZllvmAirStringDetail(writer, "elem_type", @tagName(elem_ty.zigTypeTag(pt.zcu)));
                        for (shuffle.mask, 0..) |raw_mask, mask_index| {
                            var key_buffer: [48]u8 = undefined;
                            switch (raw_mask.unwrap()) {
                                .elem => |elem_index| {
                                    const key = std.fmt.bufPrint(&key_buffer, "mask{}_elem", .{mask_index}) catch return error.OutOfMemory;
                                    try writeZllvmAirU32Detail(writer, key, elem_index);
                                },
                                .value => |ip_index| {
                                    const kind_key = std.fmt.bufPrint(&key_buffer, "mask{}_kind", .{mask_index}) catch return error.OutOfMemory;
                                    try writeZllvmAirStringDetail(writer, kind_key, "value");
                                    const value_key = std.fmt.bufPrint(&key_buffer, "mask{}_value", .{mask_index}) catch return error.OutOfMemory;
                                    try writeZllvmAirU32Detail(writer, value_key, @intCast(@intFromEnum(ip_index)));
                                },
                            }
                        }
                    } else {
                        writer.print("opaque|0", .{}) catch return error.OutOfMemory;
                    }
                },
                .switch_br => {
                    const switch_br = air.unwrapSwitch(inst);
                    var details_count: usize = 3;
                    var count_it = switch_br.iterateCases();
                    while (count_it.next()) |case| {
                        details_count += 3 + case.items.len;
                        for (case.items) |item| {
                            if (zllvmSwitchCaseTagIndex(pt, air, switch_br.operand, item) == null) details_count -= 1;
                        }
                    }
                    writer.print("switch_br|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", switch_br.operand);
                    writer.print("|{}", .{details_count}) catch return error.OutOfMemory;
                    try writeZllvmAirU32Detail(writer, "cases_len", switch_br.cases_len);
                    try writeZllvmAirU32Detail(writer, "else_body_len", switch_br.else_body_len);
                    try writeZllvmAirStringDetail(writer, "switch_contract", "zllvm-switch-facts-v1");
                    var it = switch_br.iterateCases();
                    while (it.next()) |case| {
                        var key_buffer: [48]u8 = undefined;
                        const item_count_key = std.fmt.bufPrint(&key_buffer, "case{}_items_len", .{case.idx}) catch return error.OutOfMemory;
                        try writeZllvmAirU32Detail(writer, item_count_key, @intCast(case.items.len));
                        const range_count_key = std.fmt.bufPrint(&key_buffer, "case{}_ranges_len", .{case.idx}) catch return error.OutOfMemory;
                        try writeZllvmAirU32Detail(writer, range_count_key, @intCast(case.ranges.len));
                        const body_count_key = std.fmt.bufPrint(&key_buffer, "case{}_body_len", .{case.idx}) catch return error.OutOfMemory;
                        try writeZllvmAirU32Detail(writer, body_count_key, @intCast(case.body.len));
                        for (case.items, 0..) |item, item_index| {
                            const tag_index = zllvmSwitchCaseTagIndex(pt, air, switch_br.operand, item) orelse continue;
                            const key = std.fmt.bufPrint(&key_buffer, "case{}_item{}_tag_index", .{ case.idx, item_index }) catch return error.OutOfMemory;
                            try writeZllvmAirU32Detail(writer, key, tag_index);
                        }
                    }
                },
                .cmp_lte_errors_len => {
                    const operand = datas[raw_index].un_op;
                    writer.print("un_op|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", operand);
                    writer.print("|3", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", operand);
                    try writeZllvmAirStringDetail(writer, "cmp_lte_errors_len_contract", "zllvm-cmp-lte-errors-len-v1");
                    const error_names = pt.zcu.intern_pool.global_error_set.getNamesFromMainThread();
                    try writeZllvmAirU32Detail(writer, "global_error_count", @intCast(error_names.len));
                },
                .is_null,
                .is_non_null,
                .is_null_ptr,
                .is_non_null_ptr,
                .is_err,
                .is_non_err,
                .is_err_ptr,
                .is_non_err_ptr,
                .error_name,
                => {
                    const operand = datas[raw_index].un_op;
                    writer.print("un_op|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", operand);
                    writer.print("|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", operand);
                },
                .struct_field_ptr_index_0,
                .struct_field_ptr_index_1,
                .struct_field_ptr_index_2,
                .struct_field_ptr_index_3,
                => {
                    const ty_op = datas[raw_index].ty_op;
                    const field_index: u32 = switch (tag) {
                        .struct_field_ptr_index_0 => 0,
                        .struct_field_ptr_index_1 => 1,
                        .struct_field_ptr_index_2 => 2,
                        .struct_field_ptr_index_3 => 3,
                        else => unreachable,
                    };
                    writer.print("field_ptr|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", ty_op.operand);
                    writer.print("|2", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", ty_op.operand);
                    try writeZllvmAirU32Detail(writer, "field_index", field_index);
                },
                .struct_field_ptr,
                .agg_field_val,
                => {
                    const ty_pl = datas[raw_index].ty_pl;
                    const field = air.extraData(Air.StructField, ty_pl.payload).data;
                    writer.print("field_ptr|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", field.struct_operand);
                    writer.print("|2", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", field.struct_operand);
                    try writeZllvmAirU32Detail(writer, "field_index", field.field_index);
                },
                .array_elem_val,
                .ptr_elem_val,
                .slice_elem_val,
                => {
                    const bin_op = datas[raw_index].bin_op;
                    writer.print("elem|2", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", bin_op.lhs);
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", bin_op.rhs);
                    writer.print("|2", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", bin_op.lhs);
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand1_text", bin_op.rhs);
                },
                .add_with_overflow,
                .sub_with_overflow,
                .mul_with_overflow,
                .shl_with_overflow,
                .ptr_add,
                .ptr_sub,
                .slice,
                .slice_elem_ptr,
                .ptr_elem_ptr,
                => {
                    const ty_pl = datas[raw_index].ty_pl;
                    const bin_op = air.extraData(Air.Bin, ty_pl.payload).data;
                    writer.print("bin_ty_pl|2", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", bin_op.lhs);
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", bin_op.rhs);
                    writer.print("|2", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", bin_op.lhs);
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand1_text", bin_op.rhs);
                },
                .aggregate_init => {
                    const ty_pl = datas[raw_index].ty_pl;
                    const result_ty = air.typeOfIndex(inst, ip);
                    const len: usize = @intCast(zllvmAggregateInitElementCount(pt, result_ty));
                    const elements: []const Air.Inst.Ref = @ptrCast(air.extra.items[ty_pl.payload..][0..len]);
                    writer.print("aggregate_init|{}", .{elements.len}) catch return error.OutOfMemory;
                    for (elements) |element| try writeZllvmAirTypedOperand(writer, pt, air, "ref", element);
                    writer.print("|{}", .{elements.len}) catch return error.OutOfMemory;
                    for (elements, 0..) |element, elem_index| {
                        var key_buffer: [32]u8 = undefined;
                        const key = std.fmt.bufPrint(&key_buffer, "operand{}_text", .{elem_index}) catch return error.OutOfMemory;
                        try writeZllvmAirTypedOperandTextDetail(writer, pt, key, element);
                    }
                },
                .atomic_load => {
                    const atomic_load = datas[raw_index].atomic_load;
                    writer.print("atomic_load|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", atomic_load.ptr);
                    writer.print("|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", atomic_load.ptr);
                },
                .atomic_rmw,
                .select,
                .@"try",
                .try_cold,
                => {
                    const pl_op = datas[raw_index].pl_op;
                    writer.print("pl_op|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", pl_op.operand);
                    writer.print("|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", pl_op.operand);
                },
                .try_ptr,
                .try_ptr_cold,
                => {
                    const try_ptr = air.unwrapTryPtr(inst);
                    writer.print("try_ptr|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", try_ptr.error_union_ptr);
                    writer.print("|2", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", try_ptr.error_union_ptr);
                    var type_buffer: std.Io.Writer.Allocating = .init(pt.zcu.gpa);
                    defer type_buffer.deinit();
                    type_buffer.writer.print("<type, {f}>", .{try_ptr.error_union_payload_ptr_ty.fmt(pt.zcu)}) catch return error.OutOfMemory;
                    try writeZllvmAirStringDetail(writer, "payload_ptr_type", type_buffer.written());
                },
                .cmpxchg_weak,
                .cmpxchg_strong,
                => writer.print("ty_pl|0", .{}) catch return error.OutOfMemory,
                .not => {
                    const ty_op = datas[raw_index].ty_op;
                    writer.print("ty_op|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperand(writer, pt, air, "ref", ty_op.operand);
                    writer.print("|1", .{}) catch return error.OutOfMemory;
                    try writeZllvmAirTypedOperandTextDetail(writer, pt, "operand0_text", ty_op.operand);
                },
                .runtime_nav_ptr => {
                    const ty_nav = datas[raw_index].ty_nav;
                    const fqn = ip.getNav(ty_nav.nav).fqn.toSlice(ip);
                    writer.print("ty_nav|0|1|nav_fqn|{}|{s}", .{ fqn.len, fqn }) catch return error.OutOfMemory;
                },
                .ret_ptr => writer.print("ret_ptr|0", .{}) catch return error.OutOfMemory,
                .ret_load => writer.print("ret_load|0", .{}) catch return error.OutOfMemory,
                else => writer.print("opaque|0", .{}) catch return error.OutOfMemory,
            }
            writer.writeByte('\n') catch return error.OutOfMemory;
        }
        writer.print("structured_air_v2_end\n", .{}) catch return error.OutOfMemory;
    }

    fn zllvmAggregateInitElementCount(pt: Zcu.PerThread, result_ty: Type) u64 {
        const zcu = pt.zcu;
        return switch (result_ty.zigTypeTag(zcu)) {
            .array => result_ty.arrayLen(zcu),
            .vector => result_ty.vectorLen(zcu),
            .@"struct" => result_ty.structFieldCount(zcu),
            else => 0,
        };
    }

    fn captureZllvmAggregateLayoutFacts(
        o: *Object,
        pt: Zcu.PerThread,
        function_type: Type,
        air: *const Air,
    ) error{OutOfMemory}!void {
        const zcu = pt.zcu;
        const ip = &zcu.intern_pool;
        const fn_info = ip.indexToKey(function_type.toIntern()).func_type;

        try o.captureZllvmAggregateLayoutFactForType(pt, Type.fromInterned(fn_info.return_type));
        for (fn_info.param_types.get(ip)) |param_ty| {
            try o.captureZllvmAggregateLayoutFactForType(pt, Type.fromInterned(param_ty));
        }

        const tags = air.instructions.items(.tag);
        for (tags, 0..) |tag, raw_index| {
            if (tag != .aggregate_init) continue;
            const inst: Air.Inst.Index = @enumFromInt(raw_index);
            try o.captureZllvmAggregateLayoutFactForType(pt, air.typeOfIndex(inst, ip));
        }
    }

    fn captureZllvmErrorUnionCallFacts(
        o: *Object,
        pt: Zcu.PerThread,
        function_name: []const u8,
        function_type: Type,
        air: *const Air,
    ) error{OutOfMemory}!void {
        if (try zllvmErrorUnionCalleeBehavior(o, pt, function_type, air)) |behavior| {
            defer o.gpa.free(behavior.result_type);
            defer o.gpa.free(behavior.error_name);
            try o.ensureZllvmErrorUnionCallFactHeader();
            o.zllvm_error_union_call_facts.writer.print(
                "callee callee=\"{s}\" result=\"{s}\" success_arg_index={} success_arg_eq_i32={} success_payload_i32={} error=\"{s}\"\n",
                .{
                    function_name,
                    behavior.result_type,
                    behavior.success_arg_index,
                    behavior.success_arg_eq_i32,
                    behavior.success_payload_i32,
                    behavior.error_name,
                },
            ) catch return error.OutOfMemory;
        }

        const tags = air.instructions.items(.tag);
        for (tags, 0..) |tag, raw_index| switch (tag) {
            .call,
            .call_always_tail,
            .call_never_tail,
            .call_never_inline,
            => {
                const air_call = air.unwrapCall(@enumFromInt(raw_index));
                if (air_call.args.len != 1) continue;
                var result_buffer: std.Io.Writer.Allocating = .init(o.gpa);
                defer result_buffer.deinit();
                const ip = &pt.zcu.intern_pool;
                result_buffer.writer.print("{f}", .{air.typeOfIndex(@enumFromInt(raw_index), ip).fmt(pt.zcu)}) catch return error.OutOfMemory;
                const result_type = result_buffer.written();
                if (!zllvmErrorUnionI32ResultText(result_type)) continue;

                var callee_buffer: std.Io.Writer.Allocating = .init(o.gpa);
                defer callee_buffer.deinit();
                try writeZllvmAirRefText(&callee_buffer.writer, pt, air_call.callee);
                const callee_name = zllvmCalleeFunctionName(callee_buffer.written()) orelse continue;

                try o.ensureZllvmErrorUnionCallFactHeader();
                o.zllvm_error_union_call_facts.writer.print(
                    "call caller=\"{s}\" call_inst={} callee=\"{s}\" result=\"{s}\"\n",
                    .{ function_name, raw_index, callee_name, result_type },
                ) catch return error.OutOfMemory;
            },
            else => {},
        };
    }

    const ZllvmErrorUnionCalleeBehavior = struct {
        result_type: []const u8,
        success_arg_index: u32,
        success_arg_eq_i32: i32,
        success_payload_i32: i32,
        error_name: []const u8,
    };

    fn zllvmErrorUnionCalleeBehavior(
        o: *Object,
        pt: Zcu.PerThread,
        function_type: Type,
        air: *const Air,
    ) error{OutOfMemory}!?ZllvmErrorUnionCalleeBehavior {
        const zcu = pt.zcu;
        const ip = &zcu.intern_pool;
        const fn_info = ip.indexToKey(function_type.toIntern()).func_type;
        const params = fn_info.param_types.get(ip);
        if (params.len != 1) return null;
        const arg_ty = Type.fromInterned(params[0]);
        if (arg_ty.zigTypeTag(zcu) != .int or arg_ty.intInfo(zcu).bits != 32) return null;

        var result_buffer: std.Io.Writer.Allocating = .init(o.gpa);
        defer result_buffer.deinit();
        result_buffer.writer.print("{f}", .{Type.fromInterned(fn_info.return_type).fmt(pt.zcu)}) catch return error.OutOfMemory;
        const result_type = try o.gpa.dupe(u8, result_buffer.written());
        errdefer o.gpa.free(result_type);
        if (!zllvmErrorUnionI32ResultText(result_type)) {
            o.gpa.free(result_type);
            return null;
        }

        const tags = air.instructions.items(.tag);
        const datas = air.instructions.items(.data);
        var condition_index: ?Air.Inst.Index = null;
        var saw_matching_cond_br = false;
        var success_payload: ?i32 = null;
        var error_name: ?[]const u8 = null;

        for (tags, 0..) |tag, raw_index| switch (tag) {
            .cmp_neq => {
                const bin_op = datas[raw_index].bin_op;
                const lhs_index = bin_op.lhs.toIndexAllowNone() orelse continue;
                if (@intFromEnum(lhs_index) != 0) continue;
                var rhs_buffer: std.Io.Writer.Allocating = .init(o.gpa);
                defer rhs_buffer.deinit();
                try writeZllvmAirRefText(&rhs_buffer.writer, pt, bin_op.rhs);
                if (zllvmParseI32Const(rhs_buffer.written()) != 0) continue;
                condition_index = @enumFromInt(raw_index);
            },
            .cond_br => {
                const condition = condition_index orelse continue;
                const cond_br = air.unwrapCondBr(@enumFromInt(raw_index));
                const cond_index = cond_br.condition.toIndexAllowNone() orelse continue;
                if (cond_index == condition) saw_matching_cond_br = true;
            },
            .ret, .ret_safe => {
                var value_buffer: std.Io.Writer.Allocating = .init(o.gpa);
                defer value_buffer.deinit();
                try writeZllvmAirRefText(&value_buffer.writer, pt, datas[raw_index].un_op);
                const value_text = value_buffer.written();
                if (zllvmParseErrorUnionI32Payload(value_text)) |payload| {
                    success_payload = payload;
                } else if (zllvmParseErrorUnionName(value_text)) |name| {
                    if (error_name) |old| o.gpa.free(old);
                    error_name = try o.gpa.dupe(u8, name);
                }
            },
            else => {},
        };
        if (!saw_matching_cond_br) {
            if (error_name) |name| o.gpa.free(name);
            o.gpa.free(result_type);
            return null;
        }
        const payload = success_payload orelse {
            if (error_name) |name| o.gpa.free(name);
            o.gpa.free(result_type);
            return null;
        };
        const name = error_name orelse {
            o.gpa.free(result_type);
            return null;
        };
        return .{
            .result_type = result_type,
            .success_arg_index = 0,
            .success_arg_eq_i32 = 0,
            .success_payload_i32 = payload,
            .error_name = name,
        };
    }

    fn ensureZllvmErrorUnionCallFactHeader(o: *Object) error{OutOfMemory}!void {
        if (o.zllvm_error_union_call_facts.written().len != 0) return;
        o.zllvm_error_union_call_facts.writer.writeAll("zllvm-error-union-call-facts-v1\n") catch return error.OutOfMemory;
    }

    fn zllvmErrorUnionI32ResultText(text: []const u8) bool {
        return std.mem.startsWith(u8, text, "error{") and std.mem.endsWith(u8, text, "!i32");
    }

    fn zllvmCalleeFunctionName(text: []const u8) ?[]const u8 {
        const marker = "function '";
        const marker_index = std.mem.indexOf(u8, text, marker) orelse return null;
        const name_start = marker_index + marker.len;
        const rest = text[name_start..];
        const name_end = std.mem.indexOfScalar(u8, rest, '\'') orelse return null;
        if (name_end == 0) return null;
        return rest[0..name_end];
    }

    fn zllvmParseI32Const(text: []const u8) ?i32 {
        if (!std.mem.startsWith(u8, text, "<i32, ") or !std.mem.endsWith(u8, text, ">")) return null;
        return std.fmt.parseInt(i32, std.mem.trim(u8, text["<i32, ".len .. text.len - 1], " "), 10) catch null;
    }

    fn zllvmParseErrorUnionI32Payload(text: []const u8) ?i32 {
        if (!std.mem.startsWith(u8, text, "<error{") or !std.mem.endsWith(u8, text, ">")) return null;
        const comma = std.mem.lastIndexOfScalar(u8, text, ',') orelse return null;
        const value = std.mem.trim(u8, text[comma + 1 .. text.len - 1], " ");
        if (std.mem.startsWith(u8, value, "error.")) return null;
        return std.fmt.parseInt(i32, value, 10) catch null;
    }

    fn zllvmParseErrorUnionName(text: []const u8) ?[]const u8 {
        if (!std.mem.startsWith(u8, text, "<error{") or !std.mem.endsWith(u8, text, ">")) return null;
        const marker = "error.";
        const marker_index = std.mem.indexOf(u8, text, marker) orelse return null;
        const name_start = marker_index + marker.len;
        const name_end = std.mem.indexOfScalar(u8, text[name_start..], '>') orelse return null;
        const name = text[name_start .. name_start + name_end];
        return std.mem.trim(u8, name, " ");
    }

    fn captureZllvmAggregateLayoutFactForType(
        o: *Object,
        pt: Zcu.PerThread,
        ty: Type,
    ) error{OutOfMemory}!void {
        const interned = ty.toIntern();
        if (o.zllvm_aggregate_layout_fact_types.contains(interned)) return;
        try o.zllvm_aggregate_layout_fact_types.put(o.gpa, interned, {});

        switch (ty.zigTypeTag(pt.zcu)) {
            .pointer, .array => try o.captureZllvmAggregateLayoutFactForType(pt, ty.childType(pt.zcu)),
            .optional => try o.captureZllvmAggregateLayoutFactForType(pt, ty.optionalChild(pt.zcu)),
            else => {},
        }
        if (ty.zigTypeTag(pt.zcu) != .@"struct") return;
        const layout = zllvmAggregateStructLayout(pt, ty) orelse return;
        if (layout == .@"packed") return;

        const field_count = ty.structFieldCount(pt.zcu);
        for (0..field_count) |field_index| {
            try o.captureZllvmAggregateLayoutFactForType(pt, ty.fieldType(field_index, pt.zcu));
        }

        var nominal_buffer: std.Io.Writer.Allocating = .init(o.gpa);
        defer nominal_buffer.deinit();
        nominal_buffer.writer.print("{f}", .{ty.fmt(pt.zcu)}) catch return error.OutOfMemory;
        const nominal = nominal_buffer.written();

        var aggregate_buffer: std.Io.Writer.Allocating = .init(o.gpa);
        defer aggregate_buffer.deinit();
        if (!try writeZllvmAggregateLayoutType(&aggregate_buffer.writer, pt, ty)) return;
        const aggregate_text = aggregate_buffer.written();

        if (o.zllvm_aggregate_layout_facts.written().len == 0) {
            o.zllvm_aggregate_layout_facts.writer.writeAll("zllvm-aggregate-layout-facts-v1\n") catch return error.OutOfMemory;
        }
        o.zllvm_aggregate_layout_facts.writer.print(
            "fact nominal=\"{s}\" aggregate=\"{s}\" construction=1 store=1 load=1\n",
            .{ nominal, aggregate_text },
        ) catch return error.OutOfMemory;
    }

    fn writeZllvmAggregateLayoutType(
        writer: *std.Io.Writer,
        pt: Zcu.PerThread,
        ty: Type,
    ) error{OutOfMemory}!bool {
        const zcu = pt.zcu;
        return switch (ty.zigTypeTag(zcu)) {
            .bool => {
                writer.writeAll("i1") catch return error.OutOfMemory;
                return true;
            },
            .int, .error_set => {
                writer.print("i{}", .{ty.intInfo(zcu).bits}) catch return error.OutOfMemory;
                return true;
            },
            .@"enum" => {
                const enum_type = zcu.intern_pool.loadEnumType(ty.toIntern());
                if (enum_type.int_tag_type == .none) return false;
                writer.print("i{}", .{Type.fromInterned(enum_type.int_tag_type).intInfo(zcu).bits}) catch return error.OutOfMemory;
                return true;
            },
            .float => {
                switch (ty.floatBits(zcu.getTarget())) {
                    32 => writer.writeAll("float") catch return error.OutOfMemory,
                    64 => writer.writeAll("double") catch return error.OutOfMemory,
                    else => return false,
                }
                return true;
            },
            .pointer => {
                writer.writeAll("ptr") catch return error.OutOfMemory;
                return true;
            },
            .array => {
                const child_ty = ty.childType(zcu);
                writer.print("[{} x ", .{ty.arrayLen(zcu)}) catch return error.OutOfMemory;
                if (!try writeZllvmAggregateLayoutType(writer, pt, child_ty)) return false;
                writer.writeAll("]") catch return error.OutOfMemory;
                return true;
            },
            .optional => {
                const child_ty = ty.optionalChild(zcu);
                if (ty.optionalReprIsPayload(zcu)) {
                    return try writeZllvmAggregateLayoutType(writer, pt, child_ty);
                }
                writer.writeAll("{ ") catch return error.OutOfMemory;
                if (!try writeZllvmAggregateLayoutType(writer, pt, child_ty)) return false;
                writer.writeAll(", i1 }") catch return error.OutOfMemory;
                return true;
            },
            .@"struct" => {
                const layout = zllvmAggregateStructLayout(pt, ty) orelse return false;
                if (layout == .@"packed") return false;
                const field_count = ty.structFieldCount(zcu);
                writer.writeAll("{ ") catch return error.OutOfMemory;
                for (0..field_count) |field_index| {
                    if (field_index != 0) writer.writeAll(", ") catch return error.OutOfMemory;
                    if (!try writeZllvmAggregateLayoutType(writer, pt, ty.fieldType(field_index, zcu))) return false;
                }
                writer.writeAll(" }") catch return error.OutOfMemory;
                return true;
            },
            else => false,
        };
    }

    fn zllvmAggregateStructLayout(pt: Zcu.PerThread, ty: Type) ?std.lang.Type.ContainerLayout {
        const ip = &pt.zcu.intern_pool;
        return switch (ip.indexToKey(ty.toIntern())) {
            .tuple_type => .auto,
            .struct_type => {
                const struct_type = ip.loadStructType(ty.toIntern());
                if (!struct_type.want_layout) return null;
                return struct_type.layout;
            },
            else => null,
        };
    }

    fn writeZllvmAirTypedOperand(
        writer: *std.Io.Writer,
        pt: Zcu.PerThread,
        air: *const Air,
        kind: []const u8,
        operand: Air.Inst.Ref,
    ) error{OutOfMemory}!void {
        _ = kind;
        const OperandInfo = struct { kind: []const u8, value: usize };
        const operand_info: OperandInfo = if (operand == .none)
            .{ .kind = "none", .value = 0 }
        else if (operand.toIndexAllowNone()) |index|
            .{ .kind = "inst", .value = @intFromEnum(index) }
        else if (operand.toInternedAllowNone()) |ip_index|
            .{ .kind = "const", .value = @intFromEnum(ip_index) }
        else
            .{ .kind = "unknown", .value = @intFromEnum(operand) };
        var value_buffer: std.Io.Writer.Allocating = .init(pt.zcu.gpa);
        defer value_buffer.deinit();
        value_buffer.writer.print("{}", .{operand_info.value}) catch return error.OutOfMemory;
        const value = value_buffer.written();
        var type_buffer: std.Io.Writer.Allocating = .init(pt.zcu.gpa);
        defer type_buffer.deinit();
        if (operand == .none) {
            type_buffer.writer.writeAll("none") catch return error.OutOfMemory;
        } else {
            const ip = &pt.zcu.intern_pool;
            type_buffer.writer.print("{f}", .{air.typeOf(operand, ip).fmt(pt.zcu)}) catch return error.OutOfMemory;
        }
        const type_text = type_buffer.written();
        writer.print("|{s}|{}|{s}|{}|{s}", .{
            operand_info.kind,
            value.len,
            value,
            type_text.len,
            type_text,
        }) catch return error.OutOfMemory;
    }

    fn writeZllvmAirTypedOperandTextDetail(
        writer: *std.Io.Writer,
        pt: Zcu.PerThread,
        key: []const u8,
        operand: Air.Inst.Ref,
    ) error{OutOfMemory}!void {
        var text_buffer: std.Io.Writer.Allocating = .init(pt.zcu.gpa);
        defer text_buffer.deinit();
        try writeZllvmAirRefText(&text_buffer.writer, pt, operand);
        const text = text_buffer.written();
        writer.print("|{s}|{}|{s}", .{ key, text.len, text }) catch return error.OutOfMemory;
    }

    fn writeZllvmAirU32Detail(
        writer: *std.Io.Writer,
        key: []const u8,
        value: u32,
    ) error{OutOfMemory}!void {
        var value_buffer: [32]u8 = undefined;
        const value_text = std.fmt.bufPrint(&value_buffer, "{}", .{value}) catch return error.OutOfMemory;
        writer.print("|{s}|{}|{s}", .{ key, value_text.len, value_text }) catch return error.OutOfMemory;
    }

    fn writeZllvmAirStringDetail(
        writer: *std.Io.Writer,
        key: []const u8,
        value: []const u8,
    ) error{OutOfMemory}!void {
        writer.print("|{s}|{}|{s}", .{ key, value.len, value }) catch return error.OutOfMemory;
    }

    fn zllvmUnionTagFieldIndex(
        pt: Zcu.PerThread,
        air: *const Air,
        union_ptr: Air.Inst.Ref,
        tag_ref: Air.Inst.Ref,
    ) ?u32 {
        const tag_ip_index = tag_ref.toInterned() orelse return null;
        const zcu = pt.zcu;
        const ip = &zcu.intern_pool;
        const union_ptr_ty = air.typeOf(union_ptr, ip);
        if (union_ptr_ty.zigTypeTag(zcu) != .pointer) return null;
        const union_ty = union_ptr_ty.childType(zcu);
        if (union_ty.zigTypeTag(zcu) != .@"union") return null;
        return union_ty.unionTagFieldIndex(Value.fromInterned(tag_ip_index), zcu);
    }

    fn zllvmSwitchCaseTagIndex(
        pt: Zcu.PerThread,
        air: *const Air,
        switch_operand: Air.Inst.Ref,
        item: Air.Inst.Ref,
    ) ?u32 {
        const item_ip_index = item.toInterned() orelse return null;
        const zcu = pt.zcu;
        const ip = &zcu.intern_pool;
        const tag_ty = air.typeOf(switch_operand, ip);
        if (tag_ty.zigTypeTag(zcu) != .@"enum") return null;
        return tag_ty.enumTagFieldIndex(Value.fromInterned(item_ip_index), zcu);
    }

    fn writeZllvmAirCallSignatureDetail(
        writer: *std.Io.Writer,
        pt: Zcu.PerThread,
        air: *const Air,
        callee: Air.Inst.Ref,
    ) error{OutOfMemory}!void {
        const zcu = pt.zcu;
        const ip = &zcu.intern_pool;
        const callee_ty = air.typeOf(callee, ip);
        const zig_fn_ty = switch (callee_ty.zigTypeTag(zcu)) {
            .@"fn" => callee_ty,
            .pointer => callee_ty.childType(zcu),
            else => callee_ty,
        };
        var signature_buffer: std.Io.Writer.Allocating = .init(pt.zcu.gpa);
        defer signature_buffer.deinit();
        signature_buffer.writer.print("{f}", .{zig_fn_ty.fmt(pt.zcu)}) catch return error.OutOfMemory;
        const signature = signature_buffer.written();
        writer.print("|call_signature|{}|{s}", .{ signature.len, signature }) catch return error.OutOfMemory;
    }

    fn writeZllvmAirRefText(
        writer: *std.Io.Writer,
        pt: Zcu.PerThread,
        operand: Air.Inst.Ref,
    ) error{OutOfMemory}!void {
        if (operand == .none) {
            writer.writeAll("@none") catch return error.OutOfMemory;
        } else if (@intFromEnum(operand) < InternPool.static_len) {
            writer.print("@{}", .{operand}) catch return error.OutOfMemory;
        } else if (operand.toInterned()) |ip_index| {
            const ip = &pt.zcu.intern_pool;
            const ty = Type.fromInterned(ip.indexToKey(ip_index).typeOf());
            writer.print("<{f}, {f}>", .{
                ty.fmt(pt.zcu),
                Value.fromInterned(ip_index).fmtValue(pt.zcu),
            }) catch return error.OutOfMemory;
        } else if (operand.toIndexAllowNone()) |index| {
            writer.print("%{}", .{@intFromEnum(index)}) catch return error.OutOfMemory;
        } else {
            writer.print("@{}", .{operand}) catch return error.OutOfMemory;
        }
    }

    fn writeZllvmAirControlOperand(
        writer: *std.Io.Writer,
        kind: []const u8,
        value_int: usize,
        type_text: []const u8,
    ) error{OutOfMemory}!void {
        writer.print("|{s}|{}|{}|{}|{s}", .{
            kind,
            std.fmt.count("{}", .{value_int}),
            value_int,
            type_text.len,
            type_text,
        }) catch return error.OutOfMemory;
    }

    fn zllvmTryUnwrapShuffleOne(pt: Zcu.PerThread, air: *const Air, inst_index: Air.Inst.Index) ?Air.UnwrappedShuffleOne {
        const raw_index = @intFromEnum(inst_index);
        const inst = air.instructions.get(raw_index);
        if (inst.tag != .shuffle_one) return null;

        const ty_pl = ty_pl: {
            @setRuntimeSafety(false);
            break :ty_pl inst.data.ty_pl;
        };
        const result_ty = ty_pl.ty;
        if (result_ty.zigTypeTag(pt.zcu) != .vector) return null;

        const mask_len: u32 = @intCast(result_ty.vectorLen(pt.zcu));
        const extra_idx = ty_pl.payload;
        if (extra_idx > air.extra.items.len) return null;
        if (@as(usize, extra_idx) + mask_len >= air.extra.items.len) return null;

        return .{
            .result_ty = result_ty,
            .operand = @enumFromInt(air.extra.items[extra_idx + mask_len]),
            .mask = @ptrCast(air.extra.items[extra_idx..][0..mask_len]),
        };
    }

    fn zllvmAirBinOpTag(tag: Air.Inst.Tag) bool {
        return switch (tag) {
            .add,
            .add_safe,
            .add_optimized,
            .add_wrap,
            .add_sat,
            .sub,
            .sub_safe,
            .sub_optimized,
            .sub_wrap,
            .sub_sat,
            .mul,
            .mul_safe,
            .mul_optimized,
            .mul_wrap,
            .mul_sat,
            .div_float,
            .div_float_optimized,
            .div_trunc,
            .div_floor,
            .div_exact,
            .rem,
            .mod,
            .bit_and,
            .bit_or,
            .xor,
            .shl,
            .shl_exact,
            .shl_sat,
            .shr,
            .shr_exact,
            .max,
            .min,
            .cmp_lt,
            .cmp_lte,
            .cmp_eq,
            .cmp_gte,
            .cmp_gt,
            .cmp_neq,
            => true,
            else => false,
        };
    }

    fn zllvmStaticAirResultType(tag: Air.Inst.Tag) ?[]const u8 {
        return switch (tag) {
            .block => "block-result",
            .loop, .repeat, .br, .cond_br, .switch_br, .loop_switch_br, .ret, .ret_safe, .unreach => "noreturn",
            .call, .call_always_tail, .call_never_tail, .call_never_inline, .legalize_compiler_rt_call => "call-result",
            .dbg_stmt,
            .dbg_empty_stmt,
            .dbg_var_ptr,
            .dbg_var_val,
            .dbg_arg_inline,
            .store,
            .store_safe,
            => "void",
            else => null,
        };
    }

    fn zllvmTypedResultAirTag(tag: Air.Inst.Tag) bool {
        if (tag == .arg or tag == .alloc or zllvmAirBinOpTag(tag)) return true;
        return switch (tag) {
            .int_cast,
            .int_cast_safe,
            .trunc,
            .bit_cast,
            .bit_cast_safe,
            .fpext,
            .fptrunc,
            .float_from_int,
            .int_from_float,
            .int_from_float_safe,
            .addrspace_cast,
            .optional_payload,
            .optional_payload_ptr,
            .wrap_optional,
            .unwrap_errunion_payload,
            .unwrap_errunion_err,
            .unwrap_errunion_payload_ptr,
            .unwrap_errunion_err_ptr,
            .wrap_errunion_payload,
            .wrap_errunion_err,
            .get_union_tag,
            .union_init,
            .cmp_lte_errors_len,
            .error_set_has_value,
            .reduce,
            .reduce_optimized,
            .splat,
            .add_with_overflow,
            .sub_with_overflow,
            .mul_with_overflow,
            .shl_with_overflow,
            .struct_field_ptr,
            .struct_field_ptr_index_0,
            .struct_field_ptr_index_1,
            .struct_field_ptr_index_2,
            .struct_field_ptr_index_3,
            .agg_field_val,
            .slice,
            .slice_len,
            .slice_ptr,
            .ptr_slice_len_ptr,
            .ptr_slice_ptr_ptr,
            .array_elem_val,
            .ptr_elem_val,
            .slice_elem_val,
            .byte_swap,
            .clz,
            .ctz,
            .popcount,
            .bit_reverse,
            .abs,
            .neg,
            .ptr_add,
            .ptr_sub,
            .slice_elem_ptr,
            .ptr_elem_ptr,
            .array_to_slice,
            .aggregate_init,
            .error_name,
            .runtime_nav_ptr,
            .ret_ptr,
            .ret_load,
            => true,
            else => false,
        };
    }

    fn writeZllvmReachableAirBodies(
        writer: *std.Io.Writer,
        air: *const Air,
        body: []const Air.Inst.Index,
    ) error{OutOfMemory}!void {
        const tags = air.instructions.items(.tag);
        const datas = air.instructions.items(.data);
        for (body) |inst| {
            const raw_index = @intFromEnum(inst);
            switch (tags[raw_index]) {
                .block, .loop => {
                    const block = air.unwrapBlock(inst);
                    try writeZllvmAirBody(
                        writer,
                        if (tags[raw_index] == .loop) "loop" else "block",
                        raw_index,
                        block.body,
                    );
                    try writeZllvmReachableAirBodies(writer, air, block.body);
                },
                .cond_br => {
                    const cond_br = air.unwrapCondBr(inst);
                    writer.print(
                        "cond_br|{}|{}\n",
                        .{ raw_index, @intFromEnum(cond_br.condition) },
                    ) catch return error.OutOfMemory;
                    try writeZllvmAirBody(writer, "then", raw_index, cond_br.then_body);
                    try writeZllvmReachableAirBodies(writer, air, cond_br.then_body);
                    try writeZllvmAirBody(writer, "else", raw_index, cond_br.else_body);
                    try writeZllvmReachableAirBodies(writer, air, cond_br.else_body);
                },
                .br => {
                    const br = datas[raw_index].br;
                    writer.print(
                        "br|{}|{}|{}\n",
                        .{ raw_index, @intFromEnum(br.block_inst), @intFromEnum(br.operand) },
                    ) catch return error.OutOfMemory;
                },
                .repeat => {
                    const repeat = datas[raw_index].repeat;
                    writer.print(
                        "repeat|{}|{}\n",
                        .{ raw_index, @intFromEnum(repeat.loop_inst) },
                    ) catch return error.OutOfMemory;
                },
                else => {},
            }
        }
    }

    fn writeZllvmAirBody(
        writer: *std.Io.Writer,
        kind: []const u8,
        owner: ?usize,
        body: []const Air.Inst.Index,
    ) error{OutOfMemory}!void {
        writer.print("body|{s}|", .{kind}) catch return error.OutOfMemory;
        if (owner) |value| {
            writer.print("{}", .{value}) catch return error.OutOfMemory;
        } else {
            writer.writeAll("-") catch return error.OutOfMemory;
        }
        writer.print("|{}", .{body.len}) catch return error.OutOfMemory;
        for (body) |inst| {
            writer.print("|{}", .{@intFromEnum(inst)}) catch return error.OutOfMemory;
        }
        writer.writeByte('\n') catch return error.OutOfMemory;
    }

    const ZllvmSourceFactSummary = struct {
        function_count: usize,
        block_count: usize,
        instruction_count: usize,
        global_count: usize,
        tls_global_count: usize,
        main_function_name: []const u8,
        main_return_type: Builder.Type,
        main_param_count: usize,
        return_count: usize,
        branch_count: usize,
        call_count: usize,
        load_count: usize,
        store_count: usize,
        tls_count: usize,
        atomic_count: usize,
        inline_asm_count: usize,
        fp_op_count: usize,
        int_op_count: usize,
        base64_count: usize,
        fadd_count: usize,
        fsub_count: usize,
        fmul_count: usize,
        fdiv_count: usize,
        frem_count: usize,
        fcmp_count: usize,
        select_count: usize,
    };

    fn collectZllvmCompilerFacts(o: *Object) ZllvmSourceFactSummary {
        var facts: ZllvmSourceFactSummary = .{
            .function_count = o.builder.functions.items.len,
            .block_count = 0,
            .instruction_count = 0,
            .global_count = o.builder.variables.items.len,
            .tls_global_count = 0,
            .main_function_name = "-",
            .main_return_type = .void,
            .main_param_count = 0,
            .return_count = 0,
            .branch_count = 0,
            .call_count = 0,
            .load_count = 0,
            .store_count = 0,
            .tls_count = 0,
            .atomic_count = 0,
            .inline_asm_count = 0,
            .fp_op_count = 0,
            .int_op_count = 0,
            .base64_count = 0,
            .fadd_count = 0,
            .fsub_count = 0,
            .fmul_count = 0,
            .fdiv_count = 0,
            .frem_count = 0,
            .fcmp_count = 0,
            .select_count = 0,
        };

        for (o.builder.variables.items) |variable| {
            if (variable.thread_local != .default) facts.tls_global_count += 1;
        }
        facts.tls_count = facts.tls_global_count;

        for (o.builder.functions.items, 0..) |function, function_i| {
            const function_index: Builder.Function.Index = @enumFromInt(function_i);
            const function_name = function_index.name(&o.builder).slice(&o.builder) orelse "-";
            const function_ty = function_index.typeOf(&o.builder);
            if (std.mem.eql(u8, function_name, "main") or std.mem.endsWith(u8, function_name, ".main")) {
                facts.main_function_name = function_name;
                facts.main_return_type = function_ty.functionReturn(&o.builder);
                facts.main_param_count = function_ty.functionParameters(&o.builder).len;
            }
            facts.block_count += function.blocks.len;
            facts.instruction_count += function.instructions.len;
            for (function.instructions.items(.tag)) |tag| {
                switch (tag) {
                    .ret, .@"ret void" => facts.return_count += 1,
                    .br, .br_cond, .@"switch", .indirectbr => facts.branch_count += 1,
                    .call,
                    .@"call fast",
                    .@"musttail call",
                    .@"musttail call fast",
                    .@"notail call",
                    .@"notail call fast",
                    .@"tail call",
                    .@"tail call fast",
                    => facts.call_count += 1,
                    .load => facts.load_count += 1,
                    .@"load atomic" => {
                        facts.load_count += 1;
                        facts.atomic_count += 1;
                    },
                    .store => facts.store_count += 1,
                    .@"store atomic" => {
                        facts.store_count += 1;
                        facts.atomic_count += 1;
                    },
                    .atomicrmw, .cmpxchg, .@"cmpxchg weak" => facts.atomic_count += 1,
                    .fadd, .@"fadd fast" => {
                        facts.fp_op_count += 1;
                        facts.fadd_count += 1;
                    },
                    .fsub, .@"fsub fast" => {
                        facts.fp_op_count += 1;
                        facts.fsub_count += 1;
                    },
                    .fmul, .@"fmul fast" => {
                        facts.fp_op_count += 1;
                        facts.fmul_count += 1;
                    },
                    .fdiv, .@"fdiv fast" => {
                        facts.fp_op_count += 1;
                        facts.fdiv_count += 1;
                    },
                    .frem, .@"frem fast" => {
                        facts.fp_op_count += 1;
                        facts.frem_count += 1;
                    },
                    .fneg,
                    .@"fneg fast",
                    .fpext,
                    .fptosi,
                    .fptoui,
                    .fptrunc,
                    .sitofp,
                    .uitofp,
                    .@"fcmp false",
                    .@"fcmp fast false",
                    .@"fcmp fast oeq",
                    .@"fcmp fast oge",
                    .@"fcmp fast ogt",
                    .@"fcmp fast ole",
                    .@"fcmp fast olt",
                    .@"fcmp fast one",
                    .@"fcmp fast ord",
                    .@"fcmp fast true",
                    .@"fcmp fast ueq",
                    .@"fcmp fast uge",
                    .@"fcmp fast ugt",
                    .@"fcmp fast ule",
                    .@"fcmp fast ult",
                    .@"fcmp fast une",
                    .@"fcmp fast uno",
                    .@"fcmp oeq",
                    .@"fcmp oge",
                    .@"fcmp ogt",
                    .@"fcmp ole",
                    .@"fcmp olt",
                    .@"fcmp one",
                    .@"fcmp ord",
                    .@"fcmp true",
                    .@"fcmp ueq",
                    .@"fcmp uge",
                    .@"fcmp ugt",
                    .@"fcmp ule",
                    .@"fcmp ult",
                    .@"fcmp une",
                    .@"fcmp uno",
                    => {
                        facts.fp_op_count += 1;
                        switch (tag) {
                            .@"fcmp false",
                            .@"fcmp fast false",
                            .@"fcmp fast oeq",
                            .@"fcmp fast oge",
                            .@"fcmp fast ogt",
                            .@"fcmp fast ole",
                            .@"fcmp fast olt",
                            .@"fcmp fast one",
                            .@"fcmp fast ord",
                            .@"fcmp fast true",
                            .@"fcmp fast ueq",
                            .@"fcmp fast uge",
                            .@"fcmp fast ugt",
                            .@"fcmp fast ule",
                            .@"fcmp fast ult",
                            .@"fcmp fast une",
                            .@"fcmp fast uno",
                            .@"fcmp oeq",
                            .@"fcmp oge",
                            .@"fcmp ogt",
                            .@"fcmp ole",
                            .@"fcmp olt",
                            .@"fcmp one",
                            .@"fcmp ord",
                            .@"fcmp true",
                            .@"fcmp ueq",
                            .@"fcmp uge",
                            .@"fcmp ugt",
                            .@"fcmp ule",
                            .@"fcmp ult",
                            .@"fcmp une",
                            .@"fcmp uno",
                            => facts.fcmp_count += 1,
                            else => {},
                        }
                    },
                    .add,
                    .@"add nsw",
                    .@"add nuw",
                    .@"add nuw nsw",
                    .sub,
                    .@"sub nsw",
                    .@"sub nuw",
                    .@"sub nuw nsw",
                    .mul,
                    .@"mul nsw",
                    .@"mul nuw",
                    .@"mul nuw nsw",
                    .sdiv,
                    .@"sdiv exact",
                    .udiv,
                    .@"udiv exact",
                    .srem,
                    .urem,
                    .shl,
                    .@"shl nsw",
                    .@"shl nuw",
                    .@"shl nuw nsw",
                    .lshr,
                    .@"lshr exact",
                    .ashr,
                    .@"ashr exact",
                    .@"and",
                    .@"or",
                    .xor,
                    .trunc,
                    .zext,
                    .sext,
                    .ptrtoint,
                    .inttoptr,
                    .bitcast,
                    .addrspacecast,
                    .@"icmp eq",
                    .@"icmp ne",
                    .@"icmp sge",
                    .@"icmp sgt",
                    .@"icmp sle",
                    .@"icmp slt",
                    .@"icmp uge",
                    .@"icmp ugt",
                    .@"icmp ule",
                    .@"icmp ult",
                    => facts.int_op_count += 1,
                    .select, .@"select fast" => facts.select_count += 1,
                    else => {},
                }
            }
        }
        return facts;
    }

    fn writeZllvmFunctionFacts(writer: *Io.Writer, o: *Object) !void {
        try writer.print("fact=function_inventory_count|{}\n", .{o.builder.functions.items.len});
        for (o.builder.functions.items, 0..) |function, function_i| {
            const function_index: Builder.Function.Index = @enumFromInt(function_i);
            const function_name = function_index.name(&o.builder).slice(&o.builder) orelse "-";
            const function_ty = function_index.typeOf(&o.builder);
            const params = function_ty.functionParameters(&o.builder);
            try writer.print(
                "fact=function_inventory|{s}|return|{f}|params|{}|blocks|{}|instructions|{}\n",
                .{
                    function_name,
                    function_ty.functionReturn(&o.builder).fmt(&o.builder, .percent),
                    params.len,
                    function.blocks.len,
                    function.instructions.len,
                },
            );
            for (params, 0..) |param_ty, param_i| {
                try writer.print("fact=function_param|{s}|{}|{f}\n", .{
                    function_name,
                    param_i,
                    param_ty.fmt(&o.builder, .percent),
                });
            }
        }
        try writer.writeByte('\n');
    }

    fn writeZllvmInstructionCategoryFacts(writer: *Io.Writer, facts: ZllvmSourceFactSummary) !void {
        try writer.print(
            \\fact=inst_category|return|{}
            \\fact=inst_category|branch|{}
            \\fact=inst_category|call|{}
            \\fact=inst_category|load|{}
            \\fact=inst_category|store|{}
            \\fact=inst_category|global|{}
            \\fact=inst_category|tls|{}
            \\fact=inst_category|atomic|{}
            \\fact=inst_category|inline_asm|{}
            \\fact=inst_category|fp|{}
            \\fact=inst_category|int|{}
            \\fact=inst_category|base64|{}
            \\fact=inst_detail|fadd|{}
            \\fact=inst_detail|fsub|{}
            \\fact=inst_detail|fmul|{}
            \\fact=inst_detail|fdiv|{}
            \\fact=inst_detail|frem|{}
            \\fact=inst_detail|fcmp|{}
            \\fact=inst_detail|select|{}
            \\
        , .{
            facts.return_count,
            facts.branch_count,
            facts.call_count,
            facts.load_count,
            facts.store_count,
            facts.global_count,
            facts.tls_count,
            facts.atomic_count,
            facts.inline_asm_count,
            facts.fp_op_count,
            facts.int_op_count,
            facts.base64_count,
            facts.fadd_count,
            facts.fsub_count,
            facts.fmul_count,
            facts.fdiv_count,
            facts.frem_count,
            facts.fcmp_count,
            facts.select_count,
        });
    }

    fn runZllvmIrWriterEmitIr(
        comp: *Compilation,
        io: std.Io,
        zllvm_exe: []const u8,
        case_id: []const u8,
        wrapper: []const u8,
        mode: []const u8,
    ) link.Error!void {
        const argv = [_][]const u8{ zllvm_exe, "--emit=ir-writer" };
        const output = try runZllvmCapture(comp, io, &argv, "ir", case_id, wrapper, mode);
        comp.gpa.free(output);
    }

    fn runZllvmIrWriterCommand(
        comp: *Compilation,
        io: std.Io,
        zllvm_exe: []const u8,
        passes: ?[]const u8,
        input_path: []const u8,
        output_path: []const u8,
        failure_category: []const u8,
        case_id: []const u8,
        wrapper: []const u8,
        mode: []const u8,
    ) link.Error!void {
        const diags = &comp.link_diags;
        const gpa = comp.gpa;
        const argv = if (passes) |pipeline| argv: {
            const passes_arg = try std.fmt.allocPrint(gpa, "--passes={s}", .{pipeline});
            defer gpa.free(passes_arg);
            const argv = [_][]const u8{ zllvm_exe, passes_arg, "--input-limit=67108864", input_path };
            break :argv try runZllvmCapture(comp, io, &argv, failure_category, case_id, wrapper, mode);
        } else argv: {
            const argv = [_][]const u8{ zllvm_exe, "--emit=obj", "--target=x86_64-unknown-linux-gnu", "--input-limit=67108864", input_path };
            break :argv try runZllvmCapture(comp, io, &argv, failure_category, case_id, wrapper, mode);
        };
        defer gpa.free(argv);

        var file = Io.Dir.cwd().createFile(io, output_path, .{}) catch |err|
            return diags.fail("failed to create z_llvm IR writer output '{s}': {t}", .{ output_path, err });
        defer file.close(io);
        file.writeStreamingAll(io, argv) catch |err|
            return diags.fail("failed to write z_llvm IR writer output '{s}': {t}", .{ output_path, err });
    }

    fn runZllvmCapture(
        comp: *Compilation,
        io: std.Io,
        argv: []const []const u8,
        failure_category: []const u8,
        case_id: []const u8,
        wrapper: []const u8,
        mode: []const u8,
    ) link.Error![]u8 {
        const gpa = comp.gpa;
        const diags = &comp.link_diags;
        const result = std.process.run(gpa, io, .{
            .argv = argv,
            .stdout_limit = .limited(128 * 1024 * 1024),
            .stderr_limit = .limited(32 * 1024 * 1024),
        }) catch |err|
            return diags.fail("z_llvm IR writer {s} command failed for case={s} wrapper={s} mode={s}: {t}", .{
                failure_category, case_id, wrapper, mode, err,
            });
        defer gpa.free(result.stderr);
        errdefer gpa.free(result.stdout);

        switch (result.term) {
            .exited => |code| if (code == 0) return result.stdout,
            else => {},
        }
        return diags.fail("z_llvm IR writer {s} failed for case={s} wrapper={s} mode={s}: {s}", .{
            failure_category, case_id, wrapper, mode, result.stderr,
        });
    }

    fn envFlag(environ: *const std.process.Environ.Map, name: []const u8) bool {
        const value = environ.get(name) orelse return false;
        return std.mem.eql(u8, value, "1") or
            std.mem.eql(u8, value, "true") or
            std.mem.eql(u8, value, "TRUE") or
            std.mem.eql(u8, value, "yes") or
            std.mem.eql(u8, value, "YES");
    }

    fn zllvmAcceptedPipelineForMode(mode: []const u8) ?[]const u8 {
        if (std.mem.eql(u8, mode, "ReleaseFast")) return "zig-release-fast-accepted";
        if (std.mem.eql(u8, mode, "ReleaseSafe")) return "zig-release-safe-accepted";
        if (std.mem.eql(u8, mode, "ReleaseSmall")) return "zig-release-small-accepted";
        return null;
    }


    pub fn updateFunc(
        o: *Object,
        pt: Zcu.PerThread,
        func_index: InternPool.Index,
        air: *const Air,
        liveness: *const ?Air.Liveness,
    ) Zcu.CodegenFailError!void {
        const zcu = o.zcu;
        const comp = zcu.comp;
        const gpa = comp.gpa;
        const ip = &zcu.intern_pool;
        const func = zcu.funcInfo(func_index);
        const nav = ip.getNav(func.owner_nav);
        const file_scope = zcu.navFileScopeIndex(func.owner_nav);
        const owner_mod = zcu.fileByIndex(file_scope).mod.?;
        const fn_ty = Type.fromInterned(func.ty);
        const fn_info = zcu.typeToFunc(fn_ty).?;
        const target = &owner_mod.resolved_target.result;

        try o.captureZllvmAirFunction(pt, nav.fqn.toSlice(ip), fn_ty, air, liveness);

        const gop = try o.nav_map.getOrPut(gpa, func.owner_nav);
        if (!gop.found_existing) {
            errdefer assert(o.nav_map.remove(func.owner_nav));
            // First time lowering this NAV! Create a fresh global.
            const llvm_name = try o.builder.strtabString(nav.fqn.toSlice(ip));
            gop.value_ptr.* = try o.builder.addGlobal(llvm_name, .{
                .type = .void, // placeholder; populated below
                .kind = .{ .alias = .none }, // placeholder; populated below
            });
        }
        const llvm_global = gop.value_ptr.*;

        const llvm_function: Builder.Function.Index = switch (llvm_global.ptrConst(&o.builder).kind) {
            .function => |function| function, // re-use existing `Builder.Function`
            .replaced, .alias, .variable => try llvm_global.toNewFunction(&o.builder),
        };
        {
            const global = llvm_function.ptrConst(&o.builder).global.ptr(&o.builder);
            global.type = try o.lowerType(fn_ty, .in_memory);
            global.addr_space = toLlvmAddressSpace(nav.resolved.?.@"addrspace", target);
            global.linkage = if (o.builder.strip) .private else .internal;
            global.visibility = .default;
            global.dll_storage_class = .default;
            global.unnamed_addr = .unnamed_addr;
        }
        llvm_function.setAlignment(nav.resolved.?.@"align".toLlvm(), &o.builder);
        llvm_function.setSection(s: {
            const section = nav.resolved.?.@"linksection".toSlice(ip) orelse break :s .none;
            break :s try o.builder.string(section);
        }, &o.builder);

        var attributes: Builder.FunctionAttributes.Wip = .{};
        defer attributes.deinit(&o.builder);

        // Function attributes that are independent of analysis results of the function body.
        try o.addCommonFnAttributes(
            &attributes,
            owner_mod,
            // Some backends don't respect the `naked` attribute in `TargetFrameLowering::hasFP()`,
            // so for these backends, LLVM will happily emit code that accesses the stack through
            // the frame pointer. This is nonsensical since what the `naked` attribute does is
            // suppress generation of the prologue and epilogue, and the prologue is where the
            // frame pointer normally gets set up. At time of writing, this is the case for at
            // least x86 and RISC-V.
            owner_mod.omit_frame_pointer or fn_info.cc == .naked,
        );

        try o.addCallingConventionFnAttributes(pt, llvm_function, &attributes, if (nav.getExtern(ip)) |@"extern"| .{
            .name = nav.name.toSlice(ip),
            .lib_name = @"extern".lib_name.toSlice(ip),
        } else null, .fromIntern(fn_info, ip));

        const func_analysis = func.analysisUnordered(ip);
        if (func_analysis.is_noinline) {
            try attributes.addFnAttr(.@"noinline", &o.builder);
        } else {
            _ = try attributes.removeFnAttr(.@"noinline");
        }

        if (func_analysis.branch_hint == .cold) {
            try attributes.addFnAttr(.cold, &o.builder);
        } else {
            _ = try attributes.removeFnAttr(.cold);
        }

        if (owner_mod.sanitize_thread and !func_analysis.disable_instrumentation) {
            try attributes.addFnAttr(.sanitize_thread, &o.builder);
        } else {
            _ = try attributes.removeFnAttr(.sanitize_thread);
        }
        const is_naked = fn_info.cc == .naked;
        if (!func_analysis.disable_instrumentation and !is_naked) {
            if (owner_mod.fuzz) {
                try attributes.addFnAttr(.optforfuzzing, &o.builder);
            }
            _ = try attributes.removeFnAttr(.skipprofile);
            _ = try attributes.removeFnAttr(.nosanitize_coverage);
        } else {
            _ = try attributes.removeFnAttr(.optforfuzzing);
            try attributes.addFnAttr(.skipprofile, &o.builder);
            try attributes.addFnAttr(.nosanitize_coverage, &o.builder);
        }

        const disable_intrinsics = func_analysis.disable_intrinsics or owner_mod.no_builtin;
        if (disable_intrinsics) {
            // The intent here is for compiler-rt and libc functions to not generate
            // infinite recursion. For example, if we are compiling the memcpy function,
            // and llvm detects that the body is equivalent to memcpy, it may replace the
            // body of memcpy with a call to memcpy, which would then cause a stack
            // overflow instead of performing memcpy.
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("no-builtins"),
                .value = .empty,
            } }, &o.builder);
        }

        // TODO: disable this if safety is off for the function scope
        const ssp_buf_size = owner_mod.stack_protector;
        if (ssp_buf_size != 0) {
            try attributes.addFnAttr(.sspstrong, &o.builder);
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("stack-protector-buffer-size"),
                .value = try o.builder.fmt("{d}", .{ssp_buf_size}),
            } }, &o.builder);
        }

        // TODO: disable this if safety is off for the function scope
        if (owner_mod.stack_check) {
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("probe-stack"),
                .value = try o.builder.string("__zig_probe_stack"),
            } }, &o.builder);
        } else if (target.os.tag == .uefi) {
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("no-stack-arg-probe"),
                .value = .empty,
            } }, &o.builder);
        }

        const file, const subprogram = if (!owner_mod.strip) debug_info: {
            const file = try o.getDebugFile(file_scope);

            const line_number = zcu.navSrcLine(func.owner_nav) + 1;
            const is_internal_linkage = ip.indexToKey(nav.resolved.?.value) != .@"extern";
            const debug_decl_type = try o.getDebugType(pt, fn_ty);

            const subprogram = try o.builder.debugSubprogram(
                file,
                try o.builder.metadataString(nav.name.toSlice(ip)),
                try o.builder.metadataString(nav.fqn.toSlice(ip)),
                line_number,
                line_number + func.lbrace_line,
                debug_decl_type,
                .{
                    .di_flags = .{
                        .StaticMember = true,
                        .NoReturn = fn_info.return_type == .noreturn_type,
                    },
                    .sp_flags = .{
                        .Optimized = owner_mod.optimize_mode != .debug,
                        .Definition = true,
                        .LocalToUnit = is_internal_linkage,
                    },
                },
                o.debug_compile_unit.unwrap().?,
            );
            llvm_function.setSubprogram(subprogram, &o.builder);
            break :debug_info .{ file, subprogram };
        } else .{ undefined, undefined };

        const fuzz: ?FuncGen.Fuzz = f: {
            if (!owner_mod.fuzz) break :f null;
            if (func_analysis.disable_instrumentation) break :f null;
            if (is_naked) break :f null;
            if (comp.config.san_cov_trace_pc_guard) break :f null;

            // The void type used here is a placeholder to be replaced with an
            // array of the appropriate size after the POI count is known.

            // Due to error "members of llvm.compiler.used must be named", this global needs a name.
            const anon_name = try o.builder.strtabStringFmt("__sancov_gen_.{d}", .{o.used.items.len});
            const counters_variable = try o.builder.addVariable(anon_name, .void, .default);
            try o.used.append(gpa, counters_variable.toConst(&o.builder));
            counters_variable.ptrConst(&o.builder).global.setLinkage(.private, &o.builder);
            counters_variable.setAlignment(comptime .fromByteUnits(1), &o.builder);

            if (target.ofmt == .macho) {
                counters_variable.setSection(try o.builder.string("__DATA,__sancov_cntrs"), &o.builder);
            } else {
                counters_variable.setSection(try o.builder.string("__sancov_cntrs"), &o.builder);
            }

            break :f .{
                .counters_variable = counters_variable,
                .pcs = .empty,
            };
        };

        var fg: FuncGen = .{
            .object = o,
            .nav_index = func.owner_nav,
            .pt = pt,
            .gpa = gpa,
            .air = air.*,
            .liveness = liveness.*.?,
            .wip = try .init(&o.builder, .{
                .function = llvm_function,
                .strip = owner_mod.strip,
            }),
            .is_naked = fn_info.cc == .naked,
            .fuzz = fuzz,
            .arg_index = 0,
            .arg_inline_index = 0,
            .func_inst_table = .empty,
            .blocks = .empty,
            .loops = .empty,
            .switch_dispatch_info = .empty,
            .sync_scope = if (owner_mod.single_threaded) .singlethread else .system,
            .file = file,
            .scope = subprogram,
            .inlined_at = .none,
            .base_line = zcu.navSrcLine(func.owner_nav),
            .prev_dbg_line = 0,
            .prev_dbg_column = 0,
            .disable_intrinsics = disable_intrinsics,
            .allowzero_access = false,

            .ret_ptr = undefined, // populated by `genMainBody`
            .err_ret_trace = undefined, // populated by `genMainBody`
            .args = undefined, // populated by `genMainBody`
        };
        defer fg.deinit();

        fg.wip.cursor = .{ .block = try fg.wip.block(0, "Entry") };

        try fg.genMainBody();

        // If we saw any loads or stores involving `allowzero` pointers, we need to mark the whole
        // function as considering null pointers valid so that LLVM's optimizers don't remove these
        // operations on the assumption that they're undefined behavior.
        if (fg.allowzero_access) {
            try attributes.addFnAttr(.null_pointer_is_valid, &o.builder);
        } else {
            _ = try attributes.removeFnAttr(.null_pointer_is_valid);
        }

        llvm_function.setAttributes(try attributes.finish(&o.builder), &o.builder);

        if (fg.fuzz) |*f| {
            {
                const array_llvm_ty = try o.builder.arrayType(f.pcs.items.len, .i8);
                f.counters_variable.ptrConst(&o.builder).global.ptr(&o.builder).type = array_llvm_ty;
                const zero_init = try o.builder.zeroInitConst(array_llvm_ty);
                try f.counters_variable.setInitializer(zero_init, &o.builder);
            }

            const array_llvm_ty = try o.builder.arrayType(f.pcs.items.len, .ptr);
            const init_val = try o.builder.arrayConst(array_llvm_ty, f.pcs.items);
            // Due to error "members of llvm.compiler.used must be named", this global needs a name.
            const anon_name = try o.builder.strtabStringFmt("__sancov_gen_.{d}", .{o.used.items.len});
            const pcs_variable = try o.builder.addVariable(anon_name, array_llvm_ty, .default);
            try pcs_variable.setInitializer(init_val, &o.builder);
            pcs_variable.setMutability(.constant, &o.builder);
            pcs_variable.setSection(switch (target.ofmt) {
                .macho => try o.builder.string("__DATA,__sancov_pcs1"),
                else => try o.builder.string("__sancov_pcs1"),
            }, &o.builder);
            pcs_variable.setAlignment(Type.usize.abiAlignment(zcu).toLlvm(), &o.builder);
            const pcs_global = pcs_variable.ptrConst(&o.builder).global;
            pcs_global.setLinkage(.private, &o.builder);
            try o.used.append(gpa, pcs_global.toConst());
        }

        try fg.wip.finish();
        try o.flushTypePool(pt);
    }

    fn workaroundPrivateSymbolBugs(target: *const std.Target, resolved: *const InternPool.Nav.Resolved) bool {
        // https://codeberg.org/ziglang/zig/issues/31865
        return target.cpu.arch.isAARCH64() and target.ofmt == .coff and resolved.@"threadlocal";
    }

    pub fn updateNav(o: *Object, pt: Zcu.PerThread, nav_id: InternPool.Nav.Index) !void {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;
        const comp = zcu.comp;
        const gpa = comp.gpa;

        const nav = ip.getNav(nav_id);
        const resolved = nav.resolved.?;

        const opt_extern: ?InternPool.Key.Extern = switch (ip.indexToKey(resolved.value)) {
            .@"extern" => |@"extern"| @"extern",
            else => null,
        };
        const nav_ty: Type = .fromInterned(resolved.type);
        const llvm_ty: Builder.Type = if (opt_extern != null) ty: {
            // We *must* lower this declaration no matter what. If it has a type we can't actually
            // represent (because it doesn't have runtime bits), we instead lower as the zero-size
            // type `[0 x i8]`. I don't think the type on an extern declaration actually does much
            // anyway.
            if (nav_ty.isRuntimeFnOrHasRuntimeBits(zcu)) break :ty try o.lowerType(nav_ty, .in_memory);
            break :ty try o.builder.arrayType(0, .i8);
        } else if (nav_ty.hasRuntimeBits(zcu)) ty: {
            break :ty try o.lowerType(nav_ty, .in_memory);
        } else {
            // This is a non-extern zero-bit `Nav`---we're not interested in it.
            // TODO: we might need to rethink this a little under incremental compilation. If a
            // declaration becomes zero-bit, we can't just leave its old value there, because it
            // might now be ill-formed.
            return;
        };

        const gop = try o.nav_map.getOrPut(gpa, nav_id);
        if (!gop.found_existing) {
            errdefer assert(o.nav_map.remove(nav_id));
            // First time lowering this NAV! Create a fresh global.
            const llvm_name = try o.builder.strtabString(nav.fqn.toSlice(ip));
            gop.value_ptr.* = try o.builder.addGlobal(llvm_name, .{
                .type = .void, // placeholder; populated below
                .kind = .{ .alias = .none }, // placeholder; populated below
            });
        }
        const llvm_global = gop.value_ptr.*;

        llvm_global.ptr(&o.builder).type = llvm_ty;
        llvm_global.ptr(&o.builder).addr_space = toLlvmAddressSpace(resolved.@"addrspace", zcu.getTarget());

        if (opt_extern) |@"extern"| {
            const name = name: {
                const name_slice = nav.name.toSlice(ip);
                if (zcu.getTarget().cpu.arch.isWasm() and nav_ty.zigTypeTag(zcu) == .@"fn") {
                    if (@"extern".lib_name.toSlice(ip)) |lib_name_slice| {
                        if (!std.mem.eql(u8, lib_name_slice, "c")) {
                            break :name try o.builder.strtabStringFmt("{s}|{s}", .{ name_slice, lib_name_slice });
                        }
                    }
                }
                break :name try o.builder.strtabString(name_slice);
            };
            if (o.builder.getGlobal(name)) |other_global| {
                if (other_global != llvm_global) {
                    // Another global already has this name; just use it in place of this global.
                    try llvm_global.replace(other_global, &o.builder);
                    return;
                }
            }
            try llvm_global.rename(name, &o.builder);
            llvm_global.ptr(&o.builder).unnamed_addr = .default;
            llvm_global.ptr(&o.builder).dll_storage_class = switch (@"extern".is_dll_import) {
                true => .dllimport,
                false => .default,
            };
            llvm_global.ptr(&o.builder).linkage = switch (@"extern".linkage) {
                .strong => .external,
                .weak => .extern_weak,
            };
            llvm_global.ptr(&o.builder).visibility = .fromSymbolVisibility(@"extern".visibility);
        } else {
            llvm_global.ptr(&o.builder).linkage = if (o.builder.strip and !workaroundPrivateSymbolBugs(zcu.getTarget(), &resolved)) .private else .internal;
            llvm_global.ptr(&o.builder).visibility = .default;
            llvm_global.ptr(&o.builder).dll_storage_class = .default;
            llvm_global.ptr(&o.builder).unnamed_addr = .unnamed_addr;
        }

        const llvm_section: Builder.String = if (resolved.@"linksection".toSlice(ip)) |section| s: {
            break :s try o.builder.string(section);
        } else .none;

        // Actual function bodies with AIR go through `updateFunc` instead, so the only functions we
        // can see are extern functions or other comptime function body values (e.g. undefined). Of
        // these, only extern functions need to be lowered to LLVM functions.
        if (opt_extern != null and nav_ty.zigTypeTag(zcu) == .@"fn" and nav_ty.fnHasRuntimeBits(zcu)) {
            const fn_info = zcu.typeToFunc(nav_ty).?;
            const llvm_function: Builder.Function.Index = switch (llvm_global.ptrConst(&o.builder).kind) {
                .function => |function| function, // re-use existing `Builder.Function`
                .replaced, .alias, .variable => try llvm_global.toNewFunction(&o.builder),
            };
            llvm_function.setAlignment(resolved.@"align".toLlvm(), &o.builder);
            llvm_function.setSection(llvm_section, &o.builder);
            var attributes: Builder.FunctionAttributes.Wip = .{};
            defer attributes.deinit(&o.builder);
            try o.addCallingConventionFnAttributes(pt, llvm_function, &attributes, .{
                .name = nav.name.toSlice(ip),
                .lib_name = opt_extern.?.lib_name.toSlice(ip),
            }, .fromIntern(fn_info, ip));
            llvm_function.setAttributes(try attributes.finish(&o.builder), &o.builder);
        } else {
            const file_scope = nav.srcInst(ip).resolveFile(ip);
            const mod = zcu.fileByIndex(file_scope).mod.?;

            const llvm_variable: Builder.Variable.Index = switch (llvm_global.ptrConst(&o.builder).kind) {
                .variable => |variable| variable, // re-use existing `Builder.Variable`
                .replaced, .alias, .function => try llvm_global.toNewVariable(&o.builder),
            };
            llvm_variable.setAlignment(switch (resolved.@"align") {
                .none => nav_ty.abiAlignment(zcu).toLlvm(),
                else => |a| a.toLlvm(),
            }, &o.builder);
            llvm_variable.setSection(llvm_section, &o.builder);
            llvm_variable.setMutability(if (resolved.@"const") .constant else .global, &o.builder);
            try llvm_variable.setInitializer(if (opt_extern != null) .no_init else try o.lowerValue(resolved.value, .in_memory), &o.builder);
            llvm_variable.setThreadLocal(tl: {
                if (resolved.@"threadlocal" and !mod.single_threaded) break :tl .generaldynamic;
                break :tl .default;
            }, &o.builder);

            if (!mod.strip) {
                const debug_file = try o.getDebugFile(file_scope);
                const debug_global_var_expr = try o.builder.debugGlobalVarExpression(
                    try o.builder.debugGlobalVar(
                        try o.builder.metadataString(nav.name.toSlice(ip)), // Name
                        try o.builder.metadataString(nav.fqn.toSlice(ip)), // Linkage name
                        debug_file, // File
                        debug_file, // Scope
                        zcu.navSrcLine(nav_id) + 1,
                        try o.getDebugType(pt, nav_ty),
                        llvm_variable,
                        .{ .local = llvm_global.ptrConst(&o.builder).linkage == .internal },
                    ),
                    try o.builder.debugExpression(&.{}),
                );
                llvm_variable.setGlobalVariableExpression(debug_global_var_expr, &o.builder);
                try o.debug_globals.append(o.gpa, debug_global_var_expr);
            }
        }
    }

    fn flushTypePool(o: *Object, pt: Zcu.PerThread) link.Error!void {
        try o.type_pool.flushPending(pt, .{ .llvm = o });
    }

    pub fn updateExports(
        o: *Object,
        export_indices: []const Zcu.Export.Index,
    ) link.Error!void {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;
        for (export_indices) |export_index| {
            const ty: Type, const llvm_ptr: Builder.Constant = switch (export_index.ptr(zcu).exported) {
                .nav => |nav| exp: {
                    const nav_ty: Type = .fromInterned(ip.getNav(nav).resolved.?.type);
                    const nav_ref = try o.lowerNavRef(nav);
                    break :exp .{ nav_ty, nav_ref };
                },
                .uav => |uav| exp: {
                    const uav_ty = Value.fromInterned(uav).typeOf(zcu);
                    const uav_ref = try o.lowerUavRef(
                        uav,
                        uav_ty.abiAlignment(zcu).toLlvm(),
                        target_util.defaultAddressSpace(zcu.getTarget(), .global_constant),
                    );
                    break :exp .{ uav_ty, uav_ref };
                },
            };
            switch (llvm_ptr.unwrap()) {
                .global => |global| try o.addGlobalExport(global, ty, export_index),
                .constant => @panic("LLVM TODO: export zero-bit value"),
            }
        }
    }

    fn addGlobalExport(
        o: *Object,
        llvm_global: Builder.Global.Index,
        ty: Type,
        export_index: Zcu.Export.Index,
    ) link.Error!void {
        const zcu = o.zcu;
        const comp = zcu.comp;
        const ip = &zcu.intern_pool;

        const exp = export_index.ptr(zcu);

        // If we're on COFF and linking with LLD, the linker cares about our exports to determine the subsystem in use.
        coff_export_flags: {
            const lf = comp.bin_file orelse break :coff_export_flags;
            const lld = lf.cast(.lld) orelse break :coff_export_flags;
            const coff = switch (lld.ofmt) {
                .elf, .wasm => break :coff_export_flags,
                .coff => |*coff| coff,
            };
            if (ty.zigTypeTag(zcu) != .@"fn") break :coff_export_flags;
            const flags = &coff.lld_export_flags;
            if (exp.opts.name.eqlSlice("main", ip)) flags.c_main = true;
            if (exp.opts.name.eqlSlice("WinMain", ip)) flags.winmain = true;
            if (exp.opts.name.eqlSlice("wWinMain", ip)) flags.wwinmain = true;
            if (exp.opts.name.eqlSlice("WinMainCRTStartup", ip)) flags.winmain_crt_startup = true;
            if (exp.opts.name.eqlSlice("wWinMainCRTStartup", ip)) flags.wwinmain_crt_startup = true;
            if (exp.opts.name.eqlSlice("DllMainCRTStartup", ip)) flags.dllmain_crt_startup = true;
            if (exp.opts.name.eqlSlice("_DllMainCRTStartup", ip)) flags.dllmain_crt_startup = true;
        }

        // If the export specifies a linksection, set the exported variable's section to that one.
        // This is kind of a hack because `std.lang.ExportOptions.section` doesn't actually make
        // much sense: the linksection should be associated with the declaration itself rather than
        // some particular symbol it is exported as!
        if (exp.opts.section.toSlice(ip)) |section_slice| {
            const variable = &llvm_global.ptrConst(&o.builder).kind.variable;
            variable.setSection(try o.builder.string(section_slice), &o.builder);
        }

        const arch = comp.root_mod.resolved_target.result.cpu.arch;
        const workaround_alias_bugs = arch == .amdgcn or arch == .nvptx or arch == .nvptx64;

        const llvm_global_ty = llvm_global.typeOf(&o.builder);

        // All exports are represented as aliases to the original global.

        // TODO: we currently do not delete old exports. To do that we'll need to track which
        // globals actually *are* exports.

        const exp_name = try o.builder.strtabString(exp.opts.name.toSlice(ip));

        // Our goal is to make an alias with the name `exp_name`, but if that name is already
        // taken by some existing global, we need to figure out what to do with that existing
        // global.
        //
        // The name, aliasee, and type will be set within this block. Other properties of the
        // alias will be set below.
        const alias_global: Builder.Global.Index = global: {

            // WORKAROUND (see https://github.com/llvm/llvm-project/issues/213504, https://github.com/llvm/llvm-project/issues/214835)
            // For NVPTX, LLVM throws "NVPTX aliasee must be a non-kernel function definition" if we try to alias a kernel
            // On AMDGCN, LLVM does not generate an alias for the kernel descriptor symbol on associated functions
            // To solve these, we rename the global
            if (workaround_alias_bugs) {
                try llvm_global.rename(exp_name, &o.builder);
                break :global llvm_global;
            }

            const existing_global = o.builder.getGlobal(exp_name) orelse {
                // There is no existing global with this name, so make a new alias.
                const alias = try o.builder.addAlias(
                    exp_name,
                    llvm_global_ty,
                    llvm_global.ptrConst(&o.builder).addr_space,
                    llvm_global.toConst(),
                );
                break :global alias.ptrConst(&o.builder).global;
            };
            // There is an existing global with this name, so we can't just create an alias. We
            // need to figure out what to do with the existing global instead.
            switch (existing_global.ptrConst(&o.builder).kind) {
                .alias => |alias| {
                    // We can just repurpose the existing alias.
                    alias.setAliasee(llvm_global.toConst(), &o.builder);
                    alias.ptrConst(&o.builder).global.ptr(&o.builder).type = llvm_global.typeOf(&o.builder);
                    alias.ptrConst(&o.builder).global.ptr(&o.builder).addr_space = llvm_global.ptrConst(&o.builder).addr_space;
                    break :global existing_global;
                },
                .variable, .function => {
                    // This must be an extern, which is no good to us---we need an alias. The
                    // extern should refer to the value we're exporting, so replace it with the
                    // exported value. That will free up the name for us to create a new alias.
                    // We need to make a new global which is an alias. Replace this existing one
                    // with the target global, making the name available and fixing references
                    // to this global to point to the target.
                    try existing_global.replace(llvm_global, &o.builder);
                    // The name is now free, so create an alias.
                    const alias = try o.builder.addAlias(
                        exp_name,
                        llvm_global_ty,
                        llvm_global.ptrConst(&o.builder).addr_space,
                        llvm_global.toConst(),
                    );
                    break :global alias.ptrConst(&o.builder).global;
                },
                .replaced => unreachable, // a replaced global would have lost the name `exp_name`
            }
        };

        // We need the alias to *not* be `unnamed_addr` to ensure that the alias address equals
        // the address of the original global.
        alias_global.setUnnamedAddr(.default, &o.builder);

        if (comp.config.dll_export_fns and exp.opts.visibility != .hidden)
            alias_global.setDllStorageClass(.dllexport, &o.builder);
        alias_global.setLinkage(switch (exp.opts.linkage) {
            .strong => .external,
            .weak => .weak_odr,
        }, &o.builder);
        alias_global.setVisibility(switch (exp.opts.visibility) {
            .default => .default,
            .hidden => .hidden,
            .protected => .protected,
        }, &o.builder);
    }

    pub fn updateContainerType(o: *Object, pt: Zcu.PerThread, ty: InternPool.Index, success: bool) link.Error!void {
        _ = o.type_map.remove(ty);
        try o.type_pool.updateContainerType(pt, .{ .llvm = o }, ty, success);
        if (o.named_enum_map.get(ty)) |llvm_function| {
            try o.updateIsNamedEnumValueFunction(.fromInterned(ty), llvm_function);
        }
        if (o.enum_tag_name_map.get(ty)) |llvm_function| {
            try o.updateEnumTagNameFunction(.fromInterned(ty), llvm_function);
        }
    }

    /// Should only be called by the `link.ConstPool` implementation.
    ///
    /// `val` is always a type because `o.type_pool` only contains types.
    pub fn addConst(o: *Object, pt: Zcu.PerThread, index: link.ConstPool.Index, val: InternPool.Index) Allocator.Error!void {
        _ = pt;
        const zcu = o.zcu;
        const gpa = zcu.comp.gpa;
        assert(zcu.intern_pool.typeOf(val) == .type_type);

        {
            assert(@backingInt(index) == o.lazy_abi_aligns.items.len);
            try o.lazy_abi_aligns.ensureUnusedCapacity(gpa, 1);
            const fwd_ref = try o.builder.alignmentForwardReference();
            o.lazy_abi_aligns.appendAssumeCapacity(fwd_ref);
        }

        if (!o.builder.strip) {
            assert(@backingInt(index) == o.debug_types.items.len);
            try o.debug_types.ensureUnusedCapacity(gpa, 1);
            const fwd_ref = try o.builder.debugForwardReference();
            o.debug_types.appendAssumeCapacity(fwd_ref);
            if (val == .anyerror_type) {
                assert(o.debug_anyerror_fwd_ref.is_none);
                o.debug_anyerror_fwd_ref = fwd_ref.toOptional();
            }
        }
    }
    /// Should only be called by the `link.ConstPool` implementation.
    ///
    /// `val` is always a type because `o.type_pool` only contains types.
    pub fn updateConstIncomplete(o: *Object, pt: Zcu.PerThread, index: link.ConstPool.Index, val: InternPool.Index) Allocator.Error!void {
        _ = pt;
        const zcu = o.zcu;
        assert(zcu.intern_pool.typeOf(val) == .type_type);

        const ty: Type = .fromInterned(val);

        {
            const fwd_ref = o.lazy_abi_aligns.items[@backingInt(index)];
            o.builder.resolveAlignmentForwardReference(fwd_ref, .fromByteUnits(1));
        }

        if (!o.builder.strip) {
            assert(val != .anyerror_type);
            const fwd_ref = o.debug_types.items[@backingInt(index)];
            const name_str = try o.builder.metadataStringFmt("{f}", .{ty.fmt(zcu)});
            // If `ty` is a function, use a dummy *function* type to prevent existing debug
            // subprograms from becoming ill-formed.
            const debug_incomplete_type = switch (ty.zigTypeTag(zcu)) {
                .@"fn" => try o.builder.debugSubroutineType(null),
                else => try o.builder.debugSignedType(name_str, 0),
            };
            o.builder.resolveDebugForwardReference(fwd_ref, debug_incomplete_type);
        }
    }
    /// Should only be called by the `link.ConstPool` implementation.
    ///
    /// `val` is always a type because `o.type_pool` only contains types.
    pub fn updateConst(o: *Object, pt: Zcu.PerThread, index: link.ConstPool.Index, val: InternPool.Index) Allocator.Error!void {
        const zcu = o.zcu;
        assert(zcu.intern_pool.typeOf(val) == .type_type);

        const ty: Type = .fromInterned(val);

        {
            const fwd_ref = o.lazy_abi_aligns.items[@backingInt(index)];
            o.builder.resolveAlignmentForwardReference(fwd_ref, ty.abiAlignment(zcu).toLlvm());
        }

        if (!o.builder.strip) {
            const fwd_ref = o.debug_types.items[@backingInt(index)];
            if (val == .anyerror_type) {
                // Don't lower this now; it will be populated in `emit` instead.
                assert(o.debug_anyerror_fwd_ref == fwd_ref.toOptional());
            } else {
                const debug_type = try o.lowerDebugType(pt, ty, fwd_ref);
                o.builder.resolveDebugForwardReference(fwd_ref, debug_type);
            }
        }
    }

    pub fn getDebugFile(o: *Object, file_index: Zcu.File.Index) Allocator.Error!Builder.Metadata {
        const gpa = o.gpa;
        const gop = try o.debug_file_map.getOrPut(gpa, file_index);
        errdefer assert(o.debug_file_map.remove(file_index));
        if (gop.found_existing) return gop.value_ptr.*;

        const dirs = o.zcu.comp.dirs;
        const path = o.zcu.fileByIndex(file_index).path;
        const root_path: ?[]const u8 = switch (path.root) {
            .zig_lib => dirs.zig_lib.path,
            .global_cache => dirs.global_cache.path,
            .local_cache => dirs.local_cache.path,
            .build_root => dirs.build_root.path,
            .none => null,
        };

        const file = if (root_path) |root|
            try o.builder.debugFile(
                try o.builder.metadataString(path.sub_path),
                try o.builder.metadataString(root),
            )
        else blk: {
            const relative = try std.fs.path.relative(gpa, dirs.cwd, null, dirs.cwd, path.sub_path);
            defer gpa.free(relative);
            break :blk try o.builder.debugFile(
                try o.builder.metadataString(relative),
                try o.builder.metadataString(dirs.cwd),
            );
        };

        gop.value_ptr.* = file;
        return file;
    }

    pub fn getDebugType(o: *Object, pt: Zcu.PerThread, ty: Type) Allocator.Error!Builder.Metadata {
        assert(!o.builder.strip);
        const index = o.type_pool.get(pt, .{ .llvm = o }, ty.toIntern()) catch |err| return @errorCast(err);
        return o.debug_types.items[@backingInt(index)];
    }

    /// In codegen logic, instead of calling this directly, use `getDebugType` to get a forward
    /// reference which will be populated only when all necessary type resolution is complete.
    fn lowerDebugType(
        o: *Object,
        pt: Zcu.PerThread,
        ty: Type,
        ty_fwd_ref: Builder.Metadata,
    ) Allocator.Error!Builder.Metadata {
        assert(!o.builder.strip);

        const gpa = o.gpa;
        const zcu = o.zcu;
        const target = zcu.getTarget();
        const ip = &zcu.intern_pool;

        const name = try o.builder.metadataStringFmt("{f}", .{ty.fmt(zcu)});

        // lldb cannot handle non-byte-sized types, so in the logic below, bit sizes are padded up.
        // For instance, `bool` is considered to be 8 bits, and `u60` is considered to be 64 bits.

        // I tried using variants (DW_TAG_variant_part + DW_TAG_variant) to encode error unions,
        // tagged unions, etc; this would have told debuggers which field was active, which could
        // improve UX significantly. GDB handles this perfectly fine, but unfortunately, LLDB has no
        // handling for variants at all, and will never print fields in them, so I opted not to use
        // them for now.

        switch (ty.zigTypeTag(zcu)) {
            .void,
            .noreturn,
            .comptime_int,
            .comptime_float,
            .type,
            .undefined,
            .null,
            .enum_literal,
            => return o.builder.debugSignedType(name, 0),

            .float => return o.builder.debugFloatType(name, ty.floatBits(target)),

            .bool => return o.builder.debugBoolType(name, 8),

            .int => {
                const info = ty.intInfo(zcu);
                const bits = ty.abiSize(zcu) * 8;
                return switch (info.signedness) {
                    .signed => try o.builder.debugSignedType(name, bits),
                    .unsigned => try o.builder.debugUnsignedType(name, bits),
                };
            },

            .pointer => {
                const ptr_size = Type.ptrAbiSize(zcu.getTarget());
                const ptr_align = Type.ptrAbiAlignment(zcu.getTarget());

                if (ty.isSlice(zcu)) {
                    const debug_ptr_type = try o.builder.debugMemberType(
                        try o.builder.metadataString("ptr"),
                        null, // file
                        ty_fwd_ref,
                        0, // line
                        try o.getDebugType(pt, ty.slicePtrFieldType(zcu)),
                        ptr_size * 8,
                        ptr_align.toByteUnits().? * 8,
                        0, // offset
                    );

                    const debug_len_type = try o.builder.debugMemberType(
                        try o.builder.metadataString("len"),
                        null, // file
                        ty_fwd_ref,
                        0, // line
                        try o.getDebugType(pt, .usize),
                        ptr_size * 8,
                        ptr_align.toByteUnits().? * 8,
                        ptr_size * 8,
                    );

                    return o.builder.debugStructType(
                        name,
                        null, // file
                        o.debug_compile_unit.unwrap().?, // scope
                        0, // line
                        null, // underlying type
                        ptr_size * 2 * 8,
                        ptr_align.toByteUnits().? * 8,
                        try o.builder.metadataTuple(&.{
                            debug_ptr_type,
                            debug_len_type,
                        }),
                    );
                }

                return o.builder.debugPointerType(
                    name,
                    null, // file
                    o.debug_compile_unit.unwrap().?, // scope
                    0, // line
                    try o.getDebugType(pt, ty.childType(zcu)),
                    ptr_size * 8,
                    ptr_align.toByteUnits().? * 8,
                    0, // offset
                );
            },
            .array => return o.builder.debugArrayType(
                name,
                null, // file
                o.debug_compile_unit.unwrap().?, // scope
                0, // line
                try o.getDebugType(pt, ty.childType(zcu)),
                ty.abiSize(zcu) * 8,
                ty.abiAlignment(zcu).toByteUnits().? * 8,
                try o.builder.metadataTuple(&.{
                    try o.builder.debugSubrange(
                        try o.builder.metadataConstant(try o.builder.intConst(.i64, 0)),
                        try o.builder.metadataConstant(try o.builder.intConst(.i64, ty.arrayLen(zcu))),
                    ),
                }),
            ),
            .vector => {
                const elem_ty = ty.childType(zcu);
                // Vector elements cannot be padded since that would make
                // @bitSizeOf(elem) * len > @bitSizOf(vec).
                // Neither gdb nor lldb seem to be able to display non-byte sized
                // vectors properly.
                const debug_elem_type = switch (elem_ty.zigTypeTag(zcu)) {
                    .int => blk: {
                        const info = elem_ty.intInfo(zcu);
                        break :blk switch (info.signedness) {
                            .signed => try o.builder.debugSignedType(name, info.bits),
                            .unsigned => try o.builder.debugUnsignedType(name, info.bits),
                        };
                    },
                    .bool => try o.builder.debugBoolType(try o.builder.metadataString("bool"), 1),
                    // We don't pad pointers or floats, so we can lower those normally.
                    .pointer, .optional, .float => try o.getDebugType(pt, elem_ty),
                    else => unreachable,
                };

                return o.builder.debugVectorType(
                    name,
                    null, // file
                    o.debug_compile_unit.unwrap().?, // scope
                    0, // line
                    debug_elem_type,
                    ty.abiSize(zcu) * 8,
                    ty.abiAlignment(zcu).toByteUnits().? * 8,
                    try o.builder.metadataTuple(&.{
                        try o.builder.debugSubrange(
                            try o.builder.metadataConstant(try o.builder.intConst(.i64, 0)),
                            try o.builder.metadataConstant(try o.builder.intConst(.i64, ty.vectorLen(zcu))),
                        ),
                    }),
                );
            },
            .optional => {
                const payload_ty = ty.optionalChild(zcu);
                if (ty.optionalReprIsPayload(zcu)) {
                    return o.builder.debugTypedefType(
                        name,
                        null, // file
                        o.debug_compile_unit.unwrap().?, // scope
                        0, // line
                        try o.getDebugType(pt, payload_ty),
                        ty.abiSize(zcu) * 8,
                        ty.abiAlignment(zcu).toByteUnits().? * 8,
                        0, // offset
                    );
                }

                const payload_size = payload_ty.abiSize(zcu);

                const non_null_ty = Type.u8;
                const non_null_size = non_null_ty.abiSize(zcu);
                const non_null_align = non_null_ty.abiAlignment(zcu);
                const non_null_offset = non_null_align.forward(payload_size);

                const debug_payload_type = try o.builder.debugMemberType(
                    try o.builder.metadataString("payload"),
                    null, // file
                    ty_fwd_ref, // scope
                    0, // line
                    try o.getDebugType(pt, payload_ty),
                    payload_size * 8,
                    payload_ty.abiAlignment(zcu).toByteUnits().? * 8,
                    0, // offset
                );

                const debug_some_type = try o.builder.debugMemberType(
                    try o.builder.metadataString("some"),
                    null,
                    ty_fwd_ref,
                    0,
                    try o.getDebugType(pt, non_null_ty),
                    non_null_size * 8,
                    non_null_align.toByteUnits().? * 8,
                    non_null_offset * 8,
                );

                return o.builder.debugStructType(
                    name,
                    null, // file
                    o.debug_compile_unit.unwrap().?, // scope
                    0, // line
                    null, // underlying type
                    ty.abiSize(zcu) * 8,
                    ty.abiAlignment(zcu).toByteUnits().? * 8,
                    try o.builder.metadataTuple(&.{
                        debug_payload_type,
                        debug_some_type,
                    }),
                );
            },
            .error_union => {
                const error_ty = ty.errorUnionSet(zcu);
                const payload_ty = ty.errorUnionPayload(zcu);

                const error_size = error_ty.abiSize(zcu);
                const error_align = error_ty.abiAlignment(zcu);
                const payload_size = payload_ty.abiSize(zcu);
                const payload_align = payload_ty.abiAlignment(zcu);

                const error_offset: u64, const payload_offset: u64 = offsets: {
                    if (error_align.compare(.gt, payload_align)) {
                        break :offsets .{ 0, payload_align.forward(error_size) };
                    } else {
                        break :offsets .{ error_align.forward(payload_size), 0 };
                    }
                };

                const error_field = try o.builder.debugMemberType(
                    try o.builder.metadataString("error"),
                    null, // file
                    ty_fwd_ref,
                    0, // line
                    try o.getDebugType(pt, error_ty),
                    error_size * 8,
                    error_align.toByteUnits().? * 8,
                    error_offset * 8,
                );
                const payload_field = try o.builder.debugMemberType(
                    try o.builder.metadataString("payload"),
                    null, // file
                    ty_fwd_ref, // scope
                    0, // line
                    try o.getDebugType(pt, payload_ty),
                    payload_size * 8,
                    payload_align.toByteUnits().? * 8,
                    payload_offset * 8,
                );

                return o.builder.debugStructType(
                    name,
                    null, // File
                    o.debug_compile_unit.unwrap().?, // Scope
                    0, // Line
                    null, // Underlying type
                    ty.abiSize(zcu) * 8,
                    ty.abiAlignment(zcu).toByteUnits().? * 8,
                    try o.builder.metadataTuple(&.{ error_field, payload_field }),
                );
            },
            .error_set => {
                assert(ty.toIntern() != .anyerror_type); // handled specially in `updateConst`; will be populated by `emit` instead
                // Error sets are just named wrappers around `anyerror`.
                return o.builder.debugTypedefType(
                    name,
                    null, // file
                    o.debug_compile_unit.unwrap().?, // scope
                    0, // line
                    try o.getDebugType(pt, .anyerror),
                    ty.abiSize(zcu) * 8,
                    ty.abiAlignment(zcu).toByteUnits().? * 8,
                    0, // offset
                );
            },
            .@"fn" => {
                if (!ty.fnHasRuntimeBits(zcu)) {
                    // Use a dummy *function* type to prevent existing debug subprograms from
                    // becoming ill-formed.
                    return o.builder.debugSubroutineType(null);
                }

                const fn_info = zcu.typeToFunc(ty).?;

                var debug_param_types: std.ArrayList(Builder.Metadata) = try .initCapacity(gpa, 3 + fn_info.param_types.len);
                defer debug_param_types.deinit(gpa);

                // Return type goes first.
                if (try fnReturnStrat(o, fn_info.cc, .fromInterned(fn_info.return_type)) == .sret) {
                    // Actual return type is void, then first arg is the sret pointer.
                    const ptr_ty = try pt.singleMutPtrType(.fromInterned(fn_info.return_type));
                    debug_param_types.appendAssumeCapacity(try o.getDebugType(pt, .void));
                    debug_param_types.appendAssumeCapacity(try o.getDebugType(pt, ptr_ty));
                } else {
                    const ret_ty: Type = .fromInterned(fn_info.return_type);
                    debug_param_types.appendAssumeCapacity(try o.getDebugType(pt, ret_ty));
                }

                if (fn_info.cc == .auto and zcu.comp.config.any_error_tracing) {
                    // Stack trace pointer.
                    debug_param_types.appendAssumeCapacity(try o.getDebugType(pt, .ptr_usize));
                }

                for (fn_info.param_types.get(ip)) |param_ty_ip| {
                    const param_ty: Type = .fromInterned(param_ty_ip);
                    if (!param_ty.hasRuntimeBits(zcu)) continue;
                    if (isByRef(param_ty, zcu)) {
                        const ptr_ty = try pt.singleConstPtrType(param_ty);
                        debug_param_types.appendAssumeCapacity(try o.getDebugType(pt, ptr_ty));
                    } else {
                        debug_param_types.appendAssumeCapacity(try o.getDebugType(pt, param_ty));
                    }
                }

                return o.builder.debugSubroutineType(
                    try o.builder.metadataTuple(debug_param_types.items),
                );
            },
            .@"struct" => {
                if (ty.isTuple(zcu)) {
                    const tuple = ip.indexToKey(ty.toIntern()).tuple_type;
                    var fields: std.ArrayList(Builder.Metadata) = .empty;
                    defer fields.deinit(gpa);

                    try fields.ensureUnusedCapacity(gpa, tuple.types.len);

                    comptime assert(struct_layout_version == 2);
                    var offset: u64 = 0;

                    for (tuple.types.get(ip), tuple.values.get(ip), 0..) |field_ty_ip, field_val, i| {
                        const field_ty: Type = .fromInterned(field_ty_ip);
                        if (field_val != .none or !field_ty.hasRuntimeBits(zcu)) continue;

                        const field_size = field_ty.abiSize(zcu);
                        const field_align = field_ty.abiAlignment(zcu);
                        const field_offset = field_align.forward(offset);
                        offset = field_offset + field_size;

                        fields.appendAssumeCapacity(try o.builder.debugMemberType(
                            try o.builder.metadataStringFmt("{d}", .{i}),
                            null, // file
                            ty_fwd_ref,
                            0, // line
                            try o.getDebugType(pt, field_ty),
                            field_size * 8,
                            field_align.toByteUnits().? * 8,
                            field_offset * 8,
                        ));
                    }

                    return o.builder.debugStructType(
                        name,
                        null, // file
                        o.debug_compile_unit.unwrap().?,
                        0, // line
                        null, // underlying type
                        ty.abiSize(zcu) * 8,
                        (ty.abiAlignment(zcu).toByteUnits() orelse 0) * 8,
                        try o.builder.metadataTuple(fields.items),
                    );
                }

                const struct_type = zcu.typeToStruct(ty).?;

                const file = try o.getDebugFile(struct_type.zir_index.resolveFile(ip));
                const scope = if (ty.getParentNamespace(zcu).unwrap()) |parent_namespace|
                    try o.namespaceToDebugScope(pt, parent_namespace)
                else
                    file;

                const line = ty.typeDeclSrcLine(zcu).? + 1;

                var fields: std.ArrayList(Builder.Metadata) = .empty;
                defer fields.deinit(gpa);

                switch (struct_type.layout) {
                    .@"packed" => {
                        try fields.ensureTotalCapacityPrecise(gpa, 1);
                        fields.appendAssumeCapacity(try o.builder.debugMemberType(
                            try o.builder.metadataString("bits"),
                            null, // file
                            ty_fwd_ref,
                            0, // line
                            try o.getDebugType(pt, .fromInterned(struct_type.packed_backing_int_type)),
                            ty.abiSize(zcu) * 8,
                            ty.abiAlignment(zcu).toByteUnits().? * 8,
                            0, // offset
                        ));
                    },
                    .auto, .@"extern" => {
                        comptime assert(struct_layout_version == 2);
                        try fields.ensureTotalCapacityPrecise(gpa, struct_type.field_types.len);
                        var it = struct_type.iterateRuntimeOrder(ip);
                        while (it.next()) |field_index| {
                            const field_ty: Type = .fromInterned(struct_type.field_types.get(ip)[field_index]);
                            if (!field_ty.hasRuntimeBits(zcu)) continue;
                            const field_size = field_ty.abiSize(zcu);
                            const field_align = switch (ty.explicitFieldAlignment(field_index, zcu)) {
                                .none => field_ty.abiAlignment(zcu),
                                else => |a| a,
                            };
                            const field_offset = struct_type.field_offsets.get(ip)[field_index];
                            const field_name = struct_type.field_names.get(ip)[field_index];
                            fields.appendAssumeCapacity(try o.builder.debugMemberType(
                                try o.builder.metadataString(field_name.toSlice(ip)),
                                null, // file
                                ty_fwd_ref,
                                0, // line
                                try o.getDebugType(pt, field_ty),
                                field_size * 8,
                                field_align.toByteUnits().? * 8,
                                field_offset * 8,
                            ));
                        }
                    },
                }

                return o.builder.debugStructType(
                    name,
                    file,
                    scope,
                    line,
                    null, // underlying type
                    ty.abiSize(zcu) * 8,
                    ty.abiAlignment(zcu).toByteUnits().? * 8,
                    try o.builder.metadataTuple(fields.items),
                );
            },
            .@"union" => {
                const union_type = ip.loadUnionType(ty.toIntern());

                const file = try o.getDebugFile(union_type.zir_index.resolveFile(ip));
                const scope = if (ty.getParentNamespace(zcu).unwrap()) |parent_namespace|
                    try o.namespaceToDebugScope(pt, parent_namespace)
                else
                    file;

                const line = ty.typeDeclSrcLine(zcu).? + 1;

                const enum_tag_ty: Type = .fromInterned(union_type.enum_tag_type);

                if (union_type.layout == .@"packed") {
                    const bitpack_field = try o.builder.debugMemberType(
                        try o.builder.metadataString("bits"),
                        null, // file
                        ty_fwd_ref,
                        0, // line
                        try o.getDebugType(pt, .fromInterned(union_type.packed_backing_int_type)),
                        ty.abiSize(zcu) * 8,
                        ty.abiAlignment(zcu).toByteUnits().? * 8,
                        0, // offset
                    );
                    return o.builder.debugStructType(
                        name,
                        file,
                        scope,
                        line,
                        null, // underlying type
                        ty.abiSize(zcu) * 8,
                        ty.abiAlignment(zcu).toByteUnits().? * 8,
                        try o.builder.metadataTuple(&.{bitpack_field}),
                    );
                }

                const layout = Type.getUnionLayout(union_type, zcu);

                if (layout.payload_size == 0) {
                    const fields_tuple: ?Builder.Metadata = fields: {
                        if (layout.tag_size == 0) break :fields null;
                        break :fields try o.builder.metadataTuple(&.{
                            try o.builder.debugMemberType(
                                try o.builder.metadataString("tag"),
                                null, // file
                                ty_fwd_ref,
                                0, // line
                                try o.getDebugType(pt, enum_tag_ty),
                                layout.tag_size * 8,
                                layout.tag_align.toByteUnits().? * 8,
                                0, // offset
                            ),
                        });
                    };
                    return o.builder.debugStructType(
                        name,
                        file,
                        scope,
                        line,
                        null, // underlying type
                        ty.abiSize(zcu) * 8,
                        ty.abiAlignment(zcu).toByteUnits().? * 8,
                        fields_tuple,
                    );
                }

                var fields: std.ArrayList(Builder.Metadata) = try .initCapacity(gpa, union_type.field_types.len);
                defer fields.deinit(gpa);

                const payload_fwd_ref = if (layout.tag_size == 0)
                    ty_fwd_ref
                else
                    try o.builder.debugForwardReference();

                for (0..union_type.field_types.len) |field_index| {
                    const field_ty = union_type.field_types.get(ip)[field_index];

                    const field_size = Type.fromInterned(field_ty).abiSize(zcu);
                    const field_align: InternPool.Alignment = ty.explicitFieldAlignment(field_index, zcu);

                    const field_name = enum_tag_ty.enumFieldName(field_index, zcu);
                    fields.appendAssumeCapacity(try o.builder.debugMemberType(
                        try o.builder.metadataString(field_name.toSlice(ip)),
                        null, // file
                        payload_fwd_ref,
                        0, // line
                        try o.getDebugType(pt, .fromInterned(field_ty)),
                        field_size * 8,
                        (field_align.toByteUnits() orelse 0) * 8,
                        0, // offset
                    ));
                }

                const debug_payload_type = try o.builder.debugUnionType(
                    payload_name: {
                        if (layout.tag_size == 0) break :payload_name name;
                        break :payload_name try o.builder.metadataStringFmt("{f}:Payload", .{ty.fmt(zcu)});
                    },
                    file,
                    scope,
                    line,
                    null, // underlying type
                    layout.payload_size * 8,
                    ty.abiAlignment(zcu).toByteUnits().? * 8,
                    try o.builder.metadataTuple(fields.items),
                );

                if (layout.tag_size == 0) {
                    return debug_payload_type;
                }

                o.builder.resolveDebugForwardReference(payload_fwd_ref, debug_payload_type);

                const tag_offset: u64, const payload_offset: u64 = offsets: {
                    if (layout.tag_align.compare(.gte, layout.payload_align)) {
                        break :offsets .{ 0, layout.payload_align.forward(layout.tag_size) };
                    } else {
                        break :offsets .{ layout.tag_align.forward(layout.payload_size), 0 };
                    }
                };

                const tag_member_type = try o.builder.debugMemberType(
                    try o.builder.metadataString("tag"),
                    null, // file
                    ty_fwd_ref,
                    0, // line
                    try o.getDebugType(pt, enum_tag_ty),
                    layout.tag_size * 8,
                    layout.tag_align.toByteUnits().? * 8,
                    tag_offset * 8,
                );

                const payload_member_type = try o.builder.debugMemberType(
                    try o.builder.metadataString("payload"),
                    null, // file
                    ty_fwd_ref,
                    0, // line
                    debug_payload_type,
                    layout.payload_size * 8,
                    layout.payload_align.toByteUnits().? * 8,
                    payload_offset * 8,
                );

                const full_fields: [2]Builder.Metadata =
                    if (layout.tag_align.compare(.gte, layout.payload_align))
                        .{ tag_member_type, payload_member_type }
                    else
                        .{ payload_member_type, tag_member_type };

                return o.builder.debugStructType(
                    name,
                    file,
                    scope,
                    line,
                    null, // underlying type
                    ty.abiSize(zcu) * 8,
                    ty.abiAlignment(zcu).toByteUnits().? * 8,
                    try o.builder.metadataTuple(&full_fields),
                );
            },
            .@"enum" => {
                const file = try o.getDebugFile(ty.typeDeclInstAllowGeneratedTag(zcu).?.resolveFile(ip));
                const scope = if (ty.getParentNamespace(zcu).unwrap()) |parent_namespace|
                    try o.namespaceToDebugScope(pt, parent_namespace)
                else
                    file;

                const line = ty.typeDeclSrcLine(zcu).? + 1;

                if (!ty.hasRuntimeBits(zcu)) {
                    return o.builder.debugStructType(
                        name,
                        file,
                        scope,
                        line,
                        null, // underlying type
                        ty.abiSize(zcu) * 8,
                        ty.abiAlignment(zcu).toByteUnits().? * 8,
                        null, // fields
                    );
                }

                const enum_type = ip.loadEnumType(ty.toIntern());
                const enumerators = try gpa.alloc(Builder.Metadata, enum_type.field_names.len);
                defer gpa.free(enumerators);

                const int_ty: Type = .fromInterned(enum_type.int_tag_type);
                const int_info = ty.intInfo(zcu);
                assert(int_info.bits != 0);

                for (enumerators, enum_type.field_names.get(ip), 0..) |*out, field_name, field_index| {
                    var space: Value.BigIntSpace = undefined;
                    const field_val: std.math.big.int.Const = switch (enum_type.field_values.len) {
                        0 => std.math.big.int.Mutable.init(&space.limbs, field_index).toConst(),
                        else => Value.fromInterned(enum_type.field_values.get(ip)[field_index]).toBigInt(&space, zcu),
                    };
                    out.* = try o.builder.debugEnumerator(
                        try o.builder.metadataString(field_name.toSlice(ip)),
                        int_info.signedness == .unsigned,
                        int_info.bits,
                        field_val,
                    );
                }

                const debug_enum_type = try o.builder.debugEnumerationType(
                    name,
                    file,
                    scope,
                    line,
                    try o.getDebugType(pt, int_ty),
                    ty.abiSize(zcu) * 8,
                    ty.abiAlignment(zcu).toByteUnits().? * 8,
                    try o.builder.metadataTuple(enumerators),
                );
                try o.debug_enums.append(gpa, debug_enum_type);
                return debug_enum_type;
            },
            .@"opaque" => {
                if (ty.toIntern() == .anyopaque_type) {
                    return o.builder.debugSignedType(name, 0);
                }

                const file = try o.getDebugFile(ty.typeDeclInstAllowGeneratedTag(zcu).?.resolveFile(ip));
                const scope = if (ty.getParentNamespace(zcu).unwrap()) |parent_namespace|
                    try o.namespaceToDebugScope(pt, parent_namespace)
                else
                    file;

                const line = ty.typeDeclSrcLine(zcu).? + 1;

                return o.builder.debugStructType(
                    name,
                    file,
                    scope,
                    line,
                    null, // underlying type
                    0, // size
                    ty.abiAlignment(zcu).toByteUnits().? * 8,
                    null, // fields
                );
            },
            .frame => @panic("TODO implement lowerDebugType for Frame types"),
            .@"anyframe" => @panic("TODO implement lowerDebugType for AnyFrame types"),
            .spirv => unreachable,
        }
    }

    /// Called in `emit` so that the global error set is fully populated.
    fn lowerDebugAnyerrorType(o: *Object) Allocator.Error!Builder.Metadata {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;
        const gpa = zcu.comp.gpa;

        const error_set_bits = zcu.errorSetBits();
        const error_names = ip.global_error_set.getNamesFromMainThread();

        const enumerators = try gpa.alloc(Builder.Metadata, error_names.len + 1);
        defer gpa.free(enumerators);

        // The value 0 means "no error" in optionals and error unions.
        enumerators[0] = try o.builder.debugEnumerator(
            try o.builder.metadataString("null"),
            true, // unsigned,
            error_set_bits,
            .{ .limbs = &.{0}, .positive = true }, // zero
        );

        for (enumerators[1..], error_names, 1..) |*out, error_name, error_value| {
            var space: Value.BigIntSpace = undefined;
            var bigint: std.math.big.int.Mutable = .init(&space.limbs, error_value);
            out.* = try o.builder.debugEnumerator(
                try o.builder.metadataStringFmt("error.{f}", .{error_name.fmtId(ip)}),
                true, // unsigned
                error_set_bits,
                bigint.toConst(),
            );
        }

        const debug_enum_type = try o.builder.debugEnumerationType(
            try o.builder.metadataString("anyerror"),
            null, // file
            o.debug_compile_unit.unwrap().?, // scope
            0, // line
            try o.builder.debugUnsignedType(null, error_set_bits),
            Type.anyerror.abiSize(zcu) * 8,
            Type.anyerror.abiAlignment(zcu).toByteUnits().? * 8,
            try o.builder.metadataTuple(enumerators),
        );
        try o.debug_enums.append(gpa, debug_enum_type);
        return debug_enum_type;
    }

    fn namespaceToDebugScope(o: *Object, pt: Zcu.PerThread, namespace_index: InternPool.NamespaceIndex) !Builder.Metadata {
        const zcu = o.zcu;
        const namespace = zcu.namespacePtr(namespace_index);
        if (namespace.parent == .none) return o.getDebugFile(namespace.file_scope);
        return o.getDebugType(pt, .fromInterned(namespace.owner_type));
    }

    fn addCommonFnAttributes(
        o: *Object,
        attributes: *Builder.FunctionAttributes.Wip,
        owner_mod: *Module,
        omit_frame_pointer: bool,
    ) Allocator.Error!void {
        if (!owner_mod.red_zone) {
            try attributes.addFnAttr(.noredzone, &o.builder);
        }
        if (omit_frame_pointer) {
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("frame-pointer"),
                .value = try o.builder.string("none"),
            } }, &o.builder);
        } else {
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("frame-pointer"),
                .value = try o.builder.string("all"),
            } }, &o.builder);
        }
        try attributes.addFnAttr(.nounwind, &o.builder);
        if (owner_mod.unwind_tables != .none) {
            try attributes.addFnAttr(
                .{ .uwtable = if (owner_mod.unwind_tables == .async) .async else .sync },
                &o.builder,
            );
        }
        if (owner_mod.optimize_mode == .small) {
            try attributes.addFnAttr(.minsize, &o.builder);
            try attributes.addFnAttr(.optsize, &o.builder);
        }
        const target = &owner_mod.resolved_target.result;
        if (target.cpu.model.llvm_name) |s| {
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("target-cpu"),
                .value = try o.builder.string(s),
            } }, &o.builder);
        }
        if (owner_mod.resolved_target.llvm_cpu_features) |s| {
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("target-features"),
                .value = try o.builder.string(std.mem.span(s)),
            } }, &o.builder);
        }

        if (owner_mod.patchable_function_entry > 0) {
            const count = owner_mod.patchable_function_entry;
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("patchable-function-entry"),
                .value = try o.builder.fmt("{d}", .{count}),
            } }, &o.builder);
        }

        if (target.abi.float() == .soft) {
            // `use-soft-float` means "use software routines for floating point computations". In
            // other words, it configures how LLVM lowers basic float instructions like `fcmp`,
            // `fadd`, etc. The float calling convention is configured on `TargetMachine` and is
            // mostly an orthogonal concept, although obviously we do need hardware float operations
            // to actually be able to pass float values in float registers.
            //
            // Ideally, we would support something akin to the `-mfloat-abi=softfp` option that GCC
            // and Clang support for Arm32 and CSKY. We don't currently expose such an option in
            // Zig, and using CPU features as the source of truth for this makes for a miserable
            // user experience since people expect e.g. `arm-linux-gnueabi` to mean full soft float
            // unless the compiler has explicitly been told otherwise. (And note that our baseline
            // CPU models almost all include FPU features!)
            //
            // Revisit this at some point.
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("use-soft-float"),
                .value = try o.builder.string("true"),
            } }, &o.builder);

            // This prevents LLVM from using FPU/SIMD code for things like `memcpy`. As for the
            // above, this should be revisited if `softfp` support is added.
            try attributes.addFnAttr(.noimplicitfloat, &o.builder);
        }

        // The frontend should eventually offer options to control these.
        if (target.cpu.arch.isAarch64() and (target.os.tag == .openbsd or target.abi.isAndroid())) {
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("branch-target-enforcement"),
                .value = try o.builder.string(""),
            } }, &o.builder);
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("sign-return-address"),
                .value = try o.builder.string("non-leaf"),
            } }, &o.builder);
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("sign-return-address-key"),
                .value = try o.builder.string("a_key"),
            } }, &o.builder);
        }
    }

    pub fn addCallingConventionFnAttributes(
        o: *Object,
        pt: Zcu.PerThread,
        llvm_function: Builder.Function.Index,
        attributes: *Builder.FunctionAttributes.Wip,
        opt_extern: ?struct {
            name: []const u8,
            lib_name: ?[]const u8 = null,
        },
        fn_info: FuncInfo,
    ) Allocator.Error!void {
        const zcu = o.zcu;
        const target = zcu.getTarget();

        if (fn_info.cc == .async) {
            @panic("TODO: LLVM backend lower async function");
        }

        if (target.cpu.arch.isWasm()) if (opt_extern) |@"extern"| {
            try attributes.addFnAttr(.{ .string = .{
                .kind = try o.builder.string("wasm-import-name"),
                .value = try o.builder.string(@"extern".name),
            } }, &o.builder);
            if (@"extern".lib_name) |lib_name| {
                if (!std.mem.eql(u8, lib_name, "c")) try attributes.addFnAttr(.{ .string = .{
                    .kind = try o.builder.string("wasm-import-module"),
                    .value = try o.builder.string(lib_name),
                } }, &o.builder);
            }
        };

        const cc_info = toLlvmCallConv(fn_info.cc, target).?;

        llvm_function.setCallConv(cc_info.llvm_cc, &o.builder);

        if (cc_info.align_stack) {
            try attributes.addFnAttr(.{ .string = .{ .kind = try o.builder.string("stackrealign"), .value = .empty } }, &o.builder);
        }

        if (cc_info.naked) {
            try attributes.addFnAttr(.naked, &o.builder);
        }

        switch (fn_info.cc) {
            inline .riscv64_interrupt,
            .riscv32_interrupt,
            .mips_interrupt,
            .mips64_interrupt,
            => |info| {
                try attributes.addFnAttr(.{ .string = .{
                    .kind = try o.builder.string("interrupt"),
                    .value = try o.builder.string(@tagName(info.mode)),
                } }, &o.builder);
            },
            .arm_interrupt,
            => |info| {
                try attributes.addFnAttr(.{ .string = .{
                    .kind = try o.builder.string("interrupt"),
                    .value = try o.builder.string(switch (info.type) {
                        .generic => "",
                        .irq => "IRQ",
                        .fiq => "FIQ",
                        .swi => "SWI",
                        .abort => "ABORT",
                        .undef => "UNDEF",
                    }),
                } }, &o.builder);
            },
            // these function attributes serve as a backup against any mistakes LLVM makes.
            // clang sets both the function's calling convention and the function attributes
            // in its backend, so future patches to the AVR backend could end up checking only one,
            // possibly breaking our support. it's safer to just emit both.
            .avr_interrupt, .avr_signal, .csky_interrupt => {
                try attributes.addFnAttr(.{ .string = .{
                    .kind = try o.builder.string(switch (fn_info.cc) {
                        .avr_interrupt,
                        .csky_interrupt,
                        => "interrupt",
                        .avr_signal => "signal",
                        else => unreachable,
                    }),
                    .value = .empty,
                } }, &o.builder);
            },
            else => {},
        }

        if (fn_info.return_type == .noreturn_type) try attributes.addFnAttr(.noreturn, &o.builder);

        var it = iterateParamTypes(o, fn_info.cc, fn_info.param_types);
        if (try fnReturnStrat(o, fn_info.cc, .fromInterned(fn_info.return_type)) == .sret) {
            try o.addSRetFnAttributes(
                attributes,
                try o.lowerType(.fromInterned(fn_info.return_type), .in_memory),
                Type.fromInterned(fn_info.return_type).abiAlignment(zcu).toLlvm(),
                .declaration,
            );
            it.llvm_index += 1;
        } else if (ccAbiPromoteInt(fn_info.cc, zcu, Type.fromInterned(fn_info.return_type))) |s| switch (s) {
            .signed => try attributes.addRetAttr(.signext, &o.builder),
            .unsigned => try attributes.addRetAttr(.zeroext, &o.builder),
        };

        const err_return_tracing = fn_info.cc == .auto and zcu.comp.config.any_error_tracing;
        if (err_return_tracing) {
            try attributes.addParamAttr(it.llvm_index, .nonnull, &o.builder);
            it.llvm_index += 1;
        }

        var remaining_inreg_int = cc_info.inreg_int_params;
        var remaining_inreg_float = cc_info.inreg_float_params;

        while (try it.next()) |lowering| switch (lowering) {
            .byval => {
                const param_index = it.zig_index - 1;
                const param_ty: Type = .fromInterned(fn_info.param_types[param_index]);
                if (!isByRef(param_ty, zcu)) {
                    try o.addByValParamAttrs(pt, attributes, param_ty, param_index, fn_info, it.llvm_index - 1);
                }

                if (remaining_inreg_int > 0 and
                    (param_ty.isPtrAtRuntime(zcu) or
                        (param_ty.isAbiInt(zcu) and param_ty.abiSize(zcu) <= Type.usize.abiSize(zcu))))
                {
                    try attributes.addParamAttr(it.llvm_index - 1, .inreg, &o.builder);
                    remaining_inreg_int -= 1;
                }

                if (remaining_inreg_float > 0 and
                    param_ty.zigTypeTag(zcu) == .float)
                {
                    try attributes.addParamAttr(it.llvm_index - 1, .inreg, &o.builder);
                    remaining_inreg_float -= 1;
                }
            },
            .byref => {
                const param_ty: Type = .fromInterned(fn_info.param_types[it.zig_index - 1]);
                try o.addByRefParamAttrs(attributes, it.llvm_index - 1, it.byval_attr, param_ty);
            },
            .byref_mut => try attributes.addParamAttr(it.llvm_index - 1, .noundef, &o.builder),
            .slice => {
                const param_ty: Type = .fromInterned(fn_info.param_types[it.zig_index - 1]);
                const ptr_info = param_ty.ptrInfo(zcu);
                const llvm_ptr_index = it.llvm_index - 2;
                if (std.math.cast(u5, it.zig_index - 1)) |i| {
                    if (@as(u1, @truncate(fn_info.noalias_bits >> i)) != 0) {
                        try attributes.addParamAttr(llvm_ptr_index, .@"noalias", &o.builder);
                    }
                }
                if (param_ty.zigTypeTag(zcu) != .optional and
                    !ptr_info.flags.is_allowzero and
                    ptr_info.flags.address_space == .generic)
                {
                    try attributes.addParamAttr(llvm_ptr_index, .nonnull, &o.builder);
                }
                if (ptr_info.flags.is_const) {
                    try attributes.addParamAttr(llvm_ptr_index, .readonly, &o.builder);
                }
                const elem_align: Builder.Alignment.Lazy = switch (ptr_info.flags.alignment) {
                    else => |a| .wrap(a.toLlvm()),
                    .none => try o.lazyAbiAlignment(pt, .fromInterned(ptr_info.child)),
                };
                try attributes.addParamAttr(llvm_ptr_index, .{ .@"align" = elem_align }, &o.builder);
            },
            // No attributes needed for these.
            .no_bits,
            .abi_sized_int,
            .multiple_llvm_types,
            .float_array,
            .i32_array,
            .i64_array,
            => continue,
        };
    }

    pub fn addSRetFnAttributes(
        o: *Object,
        attributes: *Builder.FunctionAttributes.Wip,
        ret_ty: Builder.Type,
        ret_align: Builder.Alignment,
        location: enum { declaration, callsite },
    ) Allocator.Error!void {
        try attributes.addParamAttr(0, .dead_on_unwind, &o.builder);
        switch (location) {
            .declaration => try attributes.addParamAttr(0, .@"noalias", &o.builder),
            .callsite => {},
        }
        try attributes.addParamAttr(0, .writeonly, &o.builder);
        try attributes.addParamAttr(0, .{ .captures = .none }, &o.builder);
        try attributes.addParamAttr(0, .{ .sret = ret_ty }, &o.builder);
        try attributes.addParamAttr(0, .{ .@"align" = .wrap(ret_align) }, &o.builder);
    }

    pub const TypeRepr = enum {
        /// The representation of the type when it is being manipulated as a value in a function.
        /// e.g. Zig `u90` -> LLVM `i90`
        as_value,
        /// The representation of the type when it is loaded from or stored to memory.
        /// e.g. Zig `u90` -> LLVM `i96`
        memory_access,
        /// The representation of the type when it is in memory.
        /// e.g. Zig `u90` -> LLVM `[12 x i8]`
        in_memory,
    };

    pub fn intType(o: *Object, bits: u16, repr: TypeRepr) Allocator.Error!Builder.Type {
        switch (repr) {
            .as_value => return o.builder.intType(bits),
            .memory_access, .in_memory => {},
        }
        const target = o.zcu.getTarget();
        const abi_size = std.zig.target.intByteSize(target, bits);
        const llvm_bit_width = @as(u20, 8) * abi_size;
        switch (repr) {
            .as_value => unreachable,
            .memory_access => {},
            .in_memory => {
                const zig_align = std.zig.target.intAlignment(target, bits);
                const llvm_align = o.builder.data_layout.getIntegerSpec(llvm_bit_width).abi_align;
                if (zig_align < llvm_align.toByteUnits().?) return o.builder.arrayType(abi_size, .i8);
            },
        }
        return o.builder.intType(llvm_bit_width);
    }

    pub fn errorIntType(o: *Object, repr: TypeRepr) Allocator.Error!Builder.Type {
        return o.intType(o.zcu.errorSetBits(), repr);
    }

    pub const SoftF80Layout = struct {
        alignment: InternPool.Alignment,
        /// byte offset of u64 field
        mantissa_offset: u64,
        /// byte offset of u16 field
        exponent_offset: u64,
        llvm_fields_len: u32,

        pub const LlvmFieldTag = enum { mantissa, exponent, padding };
    };
    pub fn softF80Layout(o: *Object, opts: struct {
        llvm_field_tags_buf: []SoftF80Layout.LlvmFieldTag = &.{},
        llvm_field_types_buf: []Builder.Type = &.{},
    }) Allocator.Error!SoftF80Layout {
        const zcu = o.zcu;
        const target = zcu.getTarget();
        assert(std.zig.target.compilerRtFloatAbi(target, 80) == .soft);
        // Current compiler rt soft abi, which is not yet affected by endianness for simplicity:
        //
        //     typedef struct { uint64_t mantissa; uint16_t exponent; } f80;
        //
        var layout: SoftF80Layout = .{
            .alignment = Type.f80.abiAlignment(zcu),
            .mantissa_offset = undefined,
            .exponent_offset = undefined,
            .llvm_fields_len = 0,
        };
        var offset: u64 = 0;
        for ([2]SoftF80Layout.LlvmFieldTag{ .mantissa, .exponent }, [2]Type{ .u64, .u16 }) |field_tag, field_type| {
            const field_align = field_type.abiAlignment(zcu);
            assert(field_align.compareStrict(.lte, layout.alignment));
            const field_offset = field_align.forward(offset);
            switch (field_offset - offset) {
                0 => {},
                else => |padding| {
                    if (layout.llvm_fields_len < opts.llvm_field_tags_buf.len)
                        opts.llvm_field_tags_buf[layout.llvm_fields_len] = .padding;
                    if (layout.llvm_fields_len < opts.llvm_field_types_buf.len)
                        opts.llvm_field_types_buf[layout.llvm_fields_len] = try o.builder.arrayType(padding, .i8);
                    layout.llvm_fields_len += 1;
                },
            }
            switch (field_tag) {
                .mantissa => layout.mantissa_offset = field_offset,
                .exponent => layout.exponent_offset = field_offset,
                .padding => unreachable,
            }
            if (layout.llvm_fields_len < opts.llvm_field_tags_buf.len)
                opts.llvm_field_tags_buf[layout.llvm_fields_len] = field_tag;
            if (layout.llvm_fields_len < opts.llvm_field_types_buf.len)
                opts.llvm_field_types_buf[layout.llvm_fields_len] = try o.lowerType(field_type, .in_memory);
            layout.llvm_fields_len += 1;
            offset = field_offset + field_type.abiSize(zcu);
        }
        const end = layout.alignment.forward(offset);
        assert(end == Type.f80.abiSize(zcu));
        switch (end - offset) {
            0 => {},
            else => |padding| {
                if (layout.llvm_fields_len < opts.llvm_field_tags_buf.len)
                    opts.llvm_field_tags_buf[layout.llvm_fields_len] = .padding;
                if (layout.llvm_fields_len < opts.llvm_field_types_buf.len)
                    opts.llvm_field_types_buf[layout.llvm_fields_len] = try o.builder.arrayType(padding, .i8);
                layout.llvm_fields_len += 1;
            },
        }
        return layout;
    }

    pub const SoftF128Layout = struct {
        alignment: InternPool.Alignment,
        /// byte offset of u64 field
        lo_offset: u64,
        /// byte offset of u64 field
        hi_offset: u64,
        llvm_fields_len: u32,

        pub const LlvmFieldTag = enum { lo, hi, padding };
    };
    pub fn softF128Layout(o: *Object, opts: struct {
        llvm_field_tags_buf: []SoftF128Layout.LlvmFieldTag = &.{},
        llvm_field_types_buf: []Builder.Type = &.{},
    }) Allocator.Error!SoftF128Layout {
        const zcu = o.zcu;
        const target = zcu.getTarget();
        assert(std.zig.target.compilerRtFloatAbi(target, 128) == .soft);
        // Current compiler rt soft abi:
        //
        //     #if __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
        //     typedef struct { uint64_t hi, lo; } f128;
        //     #else
        //     typedef struct { uint64_t lo, hi; } f128;
        //     #endif
        //
        var layout: SoftF128Layout = .{
            .alignment = Type.f128.abiAlignment(zcu),
            .lo_offset = undefined,
            .hi_offset = undefined,
            .llvm_fields_len = 0,
        };
        var offset: u64 = 0;
        for (@as([2]SoftF128Layout.LlvmFieldTag, switch (target.cpu.arch.endian()) {
            .big => .{ .hi, .lo },
            .little => .{ .lo, .hi },
        }), [2]Type{ .u64, .u64 }) |field_tag, field_type| {
            const field_align = field_type.abiAlignment(zcu);
            assert(field_align.compareStrict(.lte, layout.alignment));
            const field_offset = field_align.forward(offset);
            switch (field_offset - offset) {
                0 => {},
                else => |padding| {
                    if (layout.llvm_fields_len < opts.llvm_field_tags_buf.len)
                        opts.llvm_field_tags_buf[layout.llvm_fields_len] = .padding;
                    if (layout.llvm_fields_len < opts.llvm_field_types_buf.len)
                        opts.llvm_field_types_buf[layout.llvm_fields_len] = try o.builder.arrayType(padding, .i8);
                    layout.llvm_fields_len += 1;
                },
            }
            switch (field_tag) {
                .lo => layout.lo_offset = field_offset,
                .hi => layout.hi_offset = field_offset,
                .padding => unreachable,
            }
            if (layout.llvm_fields_len < opts.llvm_field_tags_buf.len)
                opts.llvm_field_tags_buf[layout.llvm_fields_len] = field_tag;
            if (layout.llvm_fields_len < opts.llvm_field_types_buf.len)
                opts.llvm_field_types_buf[layout.llvm_fields_len] = try o.lowerType(field_type, .in_memory);
            layout.llvm_fields_len += 1;
            offset = field_offset + field_type.abiSize(zcu);
        }
        const end = layout.alignment.forward(offset);
        assert(end == Type.f128.abiSize(zcu));
        switch (end - offset) {
            0 => {},
            else => |padding| {
                if (layout.llvm_fields_len < opts.llvm_field_tags_buf.len)
                    opts.llvm_field_tags_buf[layout.llvm_fields_len] = .padding;
                if (layout.llvm_fields_len < opts.llvm_field_types_buf.len)
                    opts.llvm_field_types_buf[layout.llvm_fields_len] = try o.builder.arrayType(padding, .i8);
                layout.llvm_fields_len += 1;
            },
        }
        return layout;
    }

    pub fn lowerType(o: *Object, t: Type, repr: TypeRepr) Allocator.Error!Builder.Type {
        const zcu = o.zcu;
        const target = zcu.getTarget();
        const ip = &zcu.intern_pool;

        switch (repr) {
            .as_value => assert(!isByRef(t, zcu)), // by-ref types must only be manipulated in memory
            .memory_access, .in_memory => {},
        }

        return switch (t.toIntern()) {
            .u0_type => unreachable, // no runtime bits
            .u1_type, .bool_type => try o.intType(1, repr),
            .u8_type, .i8_type => try o.intType(8, repr),
            .u16_type, .i16_type => try o.intType(16, repr),
            .u29_type => try o.intType(29, repr),
            .u32_type, .i32_type => try o.intType(32, repr),
            .u64_type, .i64_type => try o.intType(64, repr),
            .u80_type => try o.intType(80, repr),
            .u128_type, .i128_type => try o.intType(128, repr),
            .usize_type, .isize_type => try o.intType(target.ptrBitWidth(), repr),
            .c_char_type => try o.intType(target.cTypeBitSize(.char).?, repr),
            .c_short_type => try o.intType(target.cTypeBitSize(.short).?, repr),
            .c_ushort_type => try o.intType(target.cTypeBitSize(.ushort).?, repr),
            .c_int_type => try o.intType(target.cTypeBitSize(.int).?, repr),
            .c_uint_type => try o.intType(target.cTypeBitSize(.uint).?, repr),
            .c_long_type => try o.intType(target.cTypeBitSize(.long).?, repr),
            .c_ulong_type => try o.intType(target.cTypeBitSize(.ulong).?, repr),
            .c_longlong_type => try o.intType(target.cTypeBitSize(.longlong).?, repr),
            .c_ulonglong_type => try o.intType(target.cTypeBitSize(.ulonglong).?, repr),
            .c_longdouble_type,
            .f16_type,
            .f32_type,
            .f64_type,
            .f80_type,
            .f128_type,
            => switch (t.floatBits(target)) {
                16 => |bits| switch (std.zig.target.compilerRtFloatAbi(target, bits)) {
                    .hard => .half,
                    .soft => .i16,
                },
                32 => |bits| switch (std.zig.target.compilerRtFloatAbi(target, bits)) {
                    .hard => .float,
                    .soft => .i32,
                },
                64 => |bits| switch (std.zig.target.compilerRtFloatAbi(target, bits)) {
                    .hard => .double,
                    .soft => .i64,
                },
                80 => |bits| switch (std.zig.target.compilerRtFloatAbi(target, bits)) {
                    .hard => .x86_fp80,
                    .soft => {
                        var llvm_field_types_buf: [5]Builder.Type = undefined;
                        const f80_layout = try o.softF80Layout(.{
                            .llvm_field_types_buf = &llvm_field_types_buf,
                        });
                        return o.builder.structType(
                            .normal,
                            llvm_field_types_buf[0..f80_layout.llvm_fields_len],
                        );
                    },
                },
                128 => |bits| switch (std.zig.target.compilerRtFloatAbi(target, bits)) {
                    .hard => .fp128,
                    .soft => {
                        var llvm_field_types_buf: [5]Builder.Type = undefined;
                        const f128_layout = try o.softF128Layout(.{
                            .llvm_field_types_buf = &llvm_field_types_buf,
                        });
                        return o.builder.structType(
                            .normal,
                            llvm_field_types_buf[0..f128_layout.llvm_fields_len],
                        );
                    },
                },
                else => unreachable,
            },
            .anyopaque_type => {
                // This is unreachable except when used as the type for an extern global.
                // For example: `@extern(*anyopaque, .{ .name = "foo"})` should produce
                // @foo = external global i8
                return .i8;
            },
            .anyerror_type => try o.errorIntType(repr),
            .void_type => unreachable, // no runtime bits
            .type_type => unreachable, // no runtime bits
            .comptime_int_type => unreachable, // no runtime bits
            .comptime_float_type => unreachable, // no runtime bits
            .noreturn_type => unreachable, // no runtime bits
            .null_type => unreachable, // no runtime bits
            .undefined_type => unreachable, // no runtime bits
            .enum_literal_type => unreachable, // no runtime bits
            .optional_noreturn_type => unreachable, // no runtime bits
            .empty_tuple_type => unreachable, // no runtime bits
            .anyframe_type => @panic("TODO implement lowerType for AnyFrame types"),
            .ptr_usize_type,
            .ptr_const_comptime_int_type,
            .manyptr_u8_type,
            .manyptr_const_u8_type,
            .manyptr_const_u8_sentinel_0_type,
            => .ptr,
            .slice_const_u8_type,
            .slice_const_u8_sentinel_0_type,
            => try o.builder.structType(.normal, &.{ .ptr, try o.lowerType(.usize, repr) }),
            .anyerror_void_error_union_type,
            .adhoc_inferred_error_set_type,
            => try o.errorIntType(repr),
            .generic_poison_type => unreachable,
            // values, not types
            .undef,
            .undef_bool,
            .undef_usize,
            .undef_u1,
            .zero,
            .zero_usize,
            .zero_u1,
            .zero_u8,
            .one,
            .one_usize,
            .one_u1,
            .one_u8,
            .four_u8,
            .negative_one,
            .void_value,
            .unreachable_value,
            .null_value,
            .bool_true,
            .bool_false,
            .empty_tuple,
            .none,
            => unreachable,
            else => switch (ip.indexToKey(t.toIntern())) {
                .int_type => |int_type| o.intType(int_type.bits, repr),
                .ptr_type => |ptr_type| type: {
                    const ptr_ty = try o.builder.ptrType(
                        toLlvmAddressSpace(ptr_type.flags.address_space, target),
                    );
                    break :type switch (ptr_type.flags.size) {
                        .one, .many, .c => ptr_ty,
                        .slice => try o.builder.structType(.normal, &.{
                            ptr_ty,
                            try o.lowerType(.usize, repr),
                        }),
                    };
                },
                .array_type => |array_type| o.builder.arrayType(
                    array_type.lenIncludingSentinel(),
                    try o.lowerType(.fromInterned(array_type.child), repr),
                ),
                .vector_type => |vector_type| if (isByRef(t, zcu)) {
                    const child_llvm_ty = try o.lowerType(.fromInterned(vector_type.child), repr);
                    return o.builder.arrayType(vector_type.len, child_llvm_ty);
                } else {
                    const child_llvm_ty = try o.lowerType(.fromInterned(vector_type.child), .as_value);
                    return o.builder.vectorType(.normal, vector_type.len, child_llvm_ty);
                },
                .opt_type => |child_ty| {
                    // Must stay in sync with `opt_payload` logic in `lowerPtr`.
                    switch (Type.fromInterned(child_ty).classify(zcu)) {
                        .no_possible_value, .fully_comptime => unreachable,
                        .one_possible_value => return .i8,
                        .runtime, .partially_comptime => {},
                    }

                    if (t.optionalReprIsPayload(zcu)) {
                        return o.lowerType(.fromInterned(child_ty), repr);
                    }

                    const payload_ty = try o.lowerType(.fromInterned(child_ty), repr);

                    comptime assert(optional_layout_version == 3);
                    var fields: [3]Builder.Type = .{ payload_ty, .i8, undefined };
                    var fields_len: usize = 2;
                    const offset = Type.fromInterned(child_ty).abiSize(zcu) + 1;
                    const abi_size = t.abiSize(zcu);
                    const padding_len = abi_size - offset;
                    if (padding_len > 0) {
                        fields[2] = try o.builder.arrayType(padding_len, .i8);
                        fields_len = 3;
                    }
                    return o.builder.structType(.normal, fields[0..fields_len]);
                },
                .anyframe_type => @panic("TODO implement lowerType for AnyFrame types"),
                .error_union_type => |error_union_type| {
                    // Must stay in sync with `codegen.errUnionPayloadOffset`.
                    // See logic in `lowerPtr`.
                    const error_type = try o.errorIntType(repr);

                    switch (Type.fromInterned(error_union_type.payload_type).classify(zcu)) {
                        .fully_comptime => unreachable,
                        .no_possible_value, .one_possible_value => return error_type,
                        .runtime, .partially_comptime => {},
                    }

                    const payload_type = try o.lowerType(.fromInterned(error_union_type.payload_type), repr);

                    const payload_align = Type.fromInterned(error_union_type.payload_type).abiAlignment(zcu);
                    const error_align: InternPool.Alignment = .fromByteUnits(std.zig.target.intAlignment(target, zcu.errorSetBits()));

                    const payload_size = Type.fromInterned(error_union_type.payload_type).abiSize(zcu);
                    const error_size = std.zig.target.intByteSize(target, zcu.errorSetBits());

                    var fields: [3]Builder.Type = undefined;
                    var fields_len: usize = 2;
                    const padding_len = if (error_align.compare(.gt, payload_align)) pad: {
                        fields[0] = error_type;
                        fields[1] = payload_type;
                        const payload_end =
                            payload_align.forward(error_size) +
                            payload_size;
                        const abi_size = error_align.forward(payload_end);
                        break :pad abi_size - payload_end;
                    } else pad: {
                        fields[0] = payload_type;
                        fields[1] = error_type;
                        const error_end =
                            error_align.forward(payload_size) +
                            error_size;
                        const abi_size = payload_align.forward(error_end);
                        break :pad abi_size - error_end;
                    };
                    if (padding_len > 0) {
                        fields[2] = try o.builder.arrayType(padding_len, .i8);
                        fields_len = 3;
                    }
                    return o.builder.structType(.normal, fields[0..fields_len]);
                },
                .simple_type => unreachable,
                .struct_type => {
                    const struct_type = ip.loadStructType(t.toIntern());

                    if (struct_type.layout == .@"packed") {
                        return o.lowerType(.fromInterned(struct_type.packed_backing_int_type), repr);
                    }

                    if (o.type_map.get(t.toIntern())) |value| return value;

                    assert(struct_type.size > 0);

                    var llvm_field_types: std.ArrayList(Builder.Type) = .empty;
                    defer llvm_field_types.deinit(o.gpa);
                    // Although we can estimate how much capacity to add, these cannot be
                    // relied upon because of the recursive calls to lowerType below.
                    try llvm_field_types.ensureUnusedCapacity(o.gpa, struct_type.field_types.len);

                    comptime assert(struct_layout_version == 2);
                    var offset: u64 = 0;
                    var struct_kind: Builder.Type.Structure.Kind = .normal;
                    // When we encounter a zero-bit field, we place it here so we know to map it to the next non-zero-bit field (if any).
                    var it = struct_type.iterateRuntimeOrder(ip);
                    var max_field_ty_align: InternPool.Alignment = .@"1";
                    while (it.next()) |field_index| {
                        const field_ty = Type.fromInterned(struct_type.field_types.get(ip)[field_index]);
                        const field_ty_align = field_ty.abiAlignment(zcu);
                        max_field_ty_align = max_field_ty_align.maxStrict(field_ty_align);

                        const prev_offset = offset;
                        offset = struct_type.field_offsets.get(ip)[field_index];
                        if (@ctz(offset) < field_ty_align.toLog2Units()) {
                            struct_kind = .@"packed"; // prevent unexpected padding before this field
                        }

                        const padding_len = offset - prev_offset;
                        if (padding_len > 0) try llvm_field_types.append(
                            o.gpa,
                            try o.builder.arrayType(padding_len, .i8),
                        );

                        if (!field_ty.hasRuntimeBits(zcu)) continue;

                        try llvm_field_types.append(o.gpa, try o.lowerType(field_ty, repr));

                        offset += field_ty.abiSize(zcu);
                    }
                    {
                        const prev_offset = offset;
                        offset = struct_type.alignment.forward(offset);
                        const padding_len = offset - prev_offset;
                        if (padding_len > 0) try llvm_field_types.append(
                            o.gpa,
                            try o.builder.arrayType(padding_len, .i8),
                        );
                        if (@ctz(offset) < max_field_ty_align.toLog2Units()) {
                            struct_kind = .@"packed"; // prevent unexpected trailing padding
                        }
                    }

                    const ty = try o.builder.opaqueType(try o.builder.string(t.containerTypeName(ip).fqn.toSlice(ip)));
                    try o.type_map.put(o.gpa, t.toIntern(), ty);

                    o.builder.namedTypeSetBody(
                        ty,
                        try o.builder.structType(struct_kind, llvm_field_types.items),
                    );
                    return ty;
                },
                .tuple_type => |tuple_type| {
                    var llvm_field_types: std.ArrayList(Builder.Type) = .empty;
                    defer llvm_field_types.deinit(o.gpa);
                    // Although we can estimate how much capacity to add, these cannot be
                    // relied upon because of the recursive calls to lowerType below.
                    try llvm_field_types.ensureUnusedCapacity(o.gpa, tuple_type.types.len);

                    comptime assert(struct_layout_version == 2);
                    var offset: u64 = 0;
                    var big_align: InternPool.Alignment = .@"1";

                    for (
                        tuple_type.types.get(ip),
                        tuple_type.values.get(ip),
                    ) |field_ty, field_val| {
                        if (field_val != .none) continue;

                        const field_align = Type.fromInterned(field_ty).abiAlignment(zcu);
                        big_align = big_align.max(field_align);
                        const prev_offset = offset;
                        offset = field_align.forward(offset);

                        const padding_len = offset - prev_offset;
                        if (padding_len > 0) try llvm_field_types.append(
                            o.gpa,
                            try o.builder.arrayType(padding_len, .i8),
                        );
                        if (!Type.fromInterned(field_ty).hasRuntimeBits(zcu)) {
                            continue;
                        }
                        try llvm_field_types.append(o.gpa, try o.lowerType(.fromInterned(field_ty), repr));

                        offset += Type.fromInterned(field_ty).abiSize(zcu);
                    }
                    {
                        const prev_offset = offset;
                        offset = big_align.forward(offset);
                        const padding_len = offset - prev_offset;
                        if (padding_len > 0) try llvm_field_types.append(
                            o.gpa,
                            try o.builder.arrayType(padding_len, .i8),
                        );
                    }
                    assert(offset > 0);
                    return o.builder.structType(.normal, llvm_field_types.items);
                },
                .union_type => {
                    const union_obj = ip.loadUnionType(t.toIntern());

                    if (union_obj.layout == .@"packed") {
                        return o.lowerType(.fromInterned(union_obj.packed_backing_int_type), repr);
                    }

                    const layout = Type.getUnionLayout(union_obj, zcu);

                    if (layout.payload_size == 0) {
                        return o.lowerType(.fromInterned(union_obj.enum_tag_type), repr);
                    }

                    if (o.type_map.get(t.toIntern())) |value| return value;

                    assert(union_obj.size > 0);

                    const aligned_field_ty = Type.fromInterned(union_obj.field_types.get(ip)[layout.most_aligned_field]);
                    const aligned_field_llvm_ty = try o.lowerType(aligned_field_ty, repr);

                    const payload_ty = ty: {
                        if (layout.most_aligned_field_size == layout.payload_size) {
                            break :ty aligned_field_llvm_ty;
                        }
                        const padding_len = if (layout.tag_size == 0)
                            layout.abi_size - layout.most_aligned_field_size
                        else
                            layout.payload_size - layout.most_aligned_field_size;
                        break :ty try o.builder.structType(.@"packed", &.{
                            aligned_field_llvm_ty,
                            try o.builder.arrayType(padding_len, .i8),
                        });
                    };

                    if (layout.tag_size == 0) {
                        const ty = try o.builder.opaqueType(try o.builder.string(t.containerTypeName(ip).fqn.toSlice(ip)));
                        try o.type_map.put(o.gpa, t.toIntern(), ty);

                        o.builder.namedTypeSetBody(
                            ty,
                            try o.builder.structType(.normal, &.{payload_ty}),
                        );
                        return ty;
                    }
                    const enum_tag_ty = try o.lowerType(.fromInterned(union_obj.enum_tag_type), repr);

                    // Put the tag before or after the payload depending on which one's
                    // alignment is greater.
                    var llvm_fields: [3]Builder.Type = undefined;
                    var llvm_fields_len: usize = 2;

                    if (layout.tag_align.compare(.gte, layout.payload_align)) {
                        llvm_fields = .{ enum_tag_ty, payload_ty, .none };
                    } else {
                        llvm_fields = .{ payload_ty, enum_tag_ty, .none };
                    }

                    // Insert padding to make the LLVM struct ABI size match the Zig union ABI size.
                    if (layout.padding != 0) {
                        llvm_fields[llvm_fields_len] = try o.builder.arrayType(layout.padding, .i8);
                        llvm_fields_len += 1;
                    }

                    const ty = try o.builder.opaqueType(try o.builder.string(t.containerTypeName(ip).fqn.toSlice(ip)));
                    try o.type_map.put(o.gpa, t.toIntern(), ty);

                    o.builder.namedTypeSetBody(
                        ty,
                        try o.builder.structType(.normal, llvm_fields[0..llvm_fields_len]),
                    );
                    return ty;
                },
                .opaque_type, .spirv_type => unreachable, // no runtime bits
                .enum_type => try o.intType(t.backingIntType(zcu).intInfo(zcu).bits, repr),
                .func_type => |func_type| {
                    assert(t.fnHasRuntimeBits(zcu));
                    return o.lowerFnType(.fromIntern(func_type, ip));
                },
                .error_set_type, .inferred_error_set_type => try o.errorIntType(repr),
                // values, not types
                .undef,
                .simple_value,
                .@"extern",
                .func,
                .int,
                .err,
                .error_union,
                .enum_literal,
                .enum_tag,
                .float,
                .ptr,
                .slice,
                .opt,
                .aggregate,
                .un,
                .bitpack,
                // memoization, not types
                .memoized_call,
                => unreachable,
            },
        };
    }

    pub const FuncInfo = struct {
        cc: std.lang.CallingConvention,
        noalias_bits: u32 = 0,
        param_types: []const InternPool.Index,
        return_type: InternPool.Index = .void_type,
        is_var_args: bool = false,

        pub fn fromIntern(fn_info: InternPool.Key.FuncType, ip: *InternPool) FuncInfo {
            return .{
                .cc = fn_info.cc,
                .noalias_bits = fn_info.noalias_bits,
                .param_types = fn_info.param_types.get(ip),
                .return_type = fn_info.return_type,
                .is_var_args = fn_info.is_var_args,
            };
        }
    };
    pub fn lowerFnType(o: *Object, fn_info: FuncInfo) Allocator.Error!Builder.Type {
        const zcu = o.zcu;
        const target = zcu.getTarget();

        const ret_strat = try fnReturnStrat(o, fn_info.cc, .fromInterned(fn_info.return_type));

        var llvm_params: std.ArrayList(Builder.Type) = .empty;
        defer llvm_params.deinit(o.gpa);

        if (ret_strat == .sret) {
            try llvm_params.append(o.gpa, .ptr);
        }

        if (fn_info.cc == .auto and zcu.comp.config.any_error_tracing) {
            // First parameter is a pointer to `std.lang.StackTrace`.
            const llvm_ptr_ty = try o.builder.ptrType(toLlvmAddressSpace(.generic, target));
            try llvm_params.append(o.gpa, llvm_ptr_ty);
        }

        var it = iterateParamTypes(o, fn_info.cc, fn_info.param_types);
        while (try it.next()) |lowering| switch (lowering) {
            .no_bits => continue,
            .byval => {
                const param_ty = Type.fromInterned(fn_info.param_types[it.zig_index - 1]);
                try llvm_params.append(o.gpa, try o.lowerType(param_ty, if (isByRef(param_ty, zcu)) .memory_access else .as_value));
            },
            .byref, .byref_mut => {
                try llvm_params.append(o.gpa, .ptr);
            },
            .abi_sized_int => {
                const param_ty = Type.fromInterned(fn_info.param_types[it.zig_index - 1]);
                try llvm_params.append(o.gpa, try o.builder.intType(
                    @intCast(param_ty.abiSize(zcu) * 8),
                ));
            },
            .slice => {
                const param_ty = Type.fromInterned(fn_info.param_types[it.zig_index - 1]);
                try llvm_params.appendSlice(o.gpa, &.{
                    try o.builder.ptrType(toLlvmAddressSpace(param_ty.ptrAddressSpace(zcu), target)),
                    try o.lowerType(.usize, .as_value),
                });
            },
            .multiple_llvm_types => {
                try llvm_params.appendSlice(o.gpa, it.types_buffer[0..it.types_len]);
            },
            .float_array => |count| {
                const param_ty = Type.fromInterned(fn_info.param_types[it.zig_index - 1]);
                const float_ty = try o.lowerType(aarch64_c_abi.getFloatArrayType(param_ty, zcu).?, .memory_access);
                try llvm_params.append(o.gpa, try o.builder.arrayType(count, float_ty));
            },
            .i32_array, .i64_array => |arr_len| {
                try llvm_params.append(o.gpa, try o.builder.arrayType(arr_len, switch (lowering) {
                    .i32_array => .i32,
                    .i64_array => .i64,
                    else => unreachable,
                }));
            },
        };

        const llvm_ret_ty: Builder.Type = switch (ret_strat) {
            .void, .sret => .void,
            .by_val => try o.lowerType(.fromInterned(fn_info.return_type), .as_value),
            .mem_cast => |llvm_ret_ty| llvm_ret_ty,
        };
        const llvm_fn_kind: Builder.Type.Function.Kind = switch (fn_info.is_var_args) {
            true => .vararg,
            false => .normal,
        };
        return o.builder.fnType(llvm_ret_ty, llvm_params.items, llvm_fn_kind);
    }

    pub fn lowerValue(o: *Object, arg_val: InternPool.Index, repr: TypeRepr) Allocator.Error!Builder.Constant {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;
        const target = zcu.getTarget();

        const val: Value = .fromInterned(arg_val);
        const val_key = ip.indexToKey(val.toIntern());

        const ty: Type = .fromInterned(val_key.typeOf());
        ty.assertHasLayout(zcu);
        assert(ty.hasRuntimeBits(zcu));

        return switch (val_key) {
            .int_type,
            .ptr_type,
            .array_type,
            .vector_type,
            .opt_type,
            .anyframe_type,
            .error_union_type,
            .simple_type,
            .struct_type,
            .tuple_type,
            .union_type,
            .opaque_type,
            .spirv_type,
            .enum_type,
            .func_type,
            .error_set_type,
            .inferred_error_set_type,
            => unreachable, // types, not values

            .undef => return o.builder.undefConst(try o.lowerType(ty, repr)),
            .simple_value => |simple_value| switch (simple_value) {
                .void => unreachable, // non-runtime value
                .null => unreachable, // non-runtime value
                .@"unreachable" => unreachable, // non-runtime value

                .false => switch (repr) {
                    .as_value => .false,
                    .in_memory, .memory_access => try o.builder.intConst(.i8, 0),
                },
                .true => switch (repr) {
                    .as_value => .true,
                    .in_memory, .memory_access => try o.builder.intConst(.i8, 1),
                },
            },
            .enum_literal => unreachable, // non-runtime value
            .@"extern" => unreachable, // non-runtime value
            .func => unreachable, // non-runtime value
            .int => {
                var bigint_space: Value.BigIntSpace = undefined;
                const bigint = val.toBigInt(&bigint_space, zcu);
                const llvm_int_ty = try o.lowerType(ty, repr);
                if (llvm_int_ty.isInteger(&o.builder))
                    return o.builder.bigIntConst(llvm_int_ty, bigint);
                const buffer = try o.gpa.alloc(u8, llvm_int_ty.aggregateLen(&o.builder));
                defer o.gpa.free(buffer);
                bigint.writeTwosComplement(buffer, target.cpu.arch.endian());
                return o.builder.stringConst(try o.builder.string(buffer));
            },
            .err => |err| {
                const int = zcu.intern_pool.getErrorValueIfExists(err.name).?;
                return o.builder.intConst(try o.errorIntType(repr), int);
            },
            .error_union => |error_union| {
                const llvm_error_ty = try o.errorIntType(repr);
                const llvm_error_value = switch (error_union.val) {
                    .err_name => |name| try o.builder.intConst(
                        llvm_error_ty,
                        zcu.intern_pool.getErrorValueIfExists(name).?,
                    ),
                    .payload => try o.builder.intConst(llvm_error_ty, 0),
                };

                const payload_type = ty.errorUnionPayload(zcu);
                if (!payload_type.hasRuntimeBits(zcu)) {
                    // We use the error type directly as the type.
                    return llvm_error_value;
                }

                const payload_align = payload_type.abiAlignment(zcu);
                const error_align = Type.errorAbiAlignment(zcu);
                const llvm_payload_value = switch (error_union.val) {
                    .err_name => try o.builder.undefConst(try o.lowerType(payload_type, repr)),
                    .payload => |payload| try o.lowerValue(payload, repr),
                };

                var fields: [3]Builder.Type = undefined;
                var vals: [3]Builder.Constant = undefined;
                if (error_align.compare(.gt, payload_align)) {
                    vals[0] = llvm_error_value;
                    vals[1] = llvm_payload_value;
                } else {
                    vals[0] = llvm_payload_value;
                    vals[1] = llvm_error_value;
                }
                fields[0] = vals[0].typeOf(&o.builder);
                fields[1] = vals[1].typeOf(&o.builder);

                const llvm_ty = try o.lowerType(ty, repr);
                const llvm_ty_fields = llvm_ty.structFields(&o.builder);
                if (llvm_ty_fields.len > 2) {
                    assert(llvm_ty_fields.len == 3);
                    fields[2] = llvm_ty_fields[2];
                    vals[2] = try o.builder.undefConst(fields[2]);
                }
                return o.builder.structConst(try o.builder.structType(
                    llvm_ty.structKind(&o.builder),
                    fields[0..llvm_ty_fields.len],
                ), vals[0..llvm_ty_fields.len]);
            },
            .enum_tag => |enum_tag| o.lowerValue(enum_tag.int, repr),
            .float => switch (ty.floatBits(target)) {
                else => unreachable,
                16 => try o.f16Const(val.toFloat(f16, zcu)),
                32 => try o.f32Const(val.toFloat(f32, zcu)),
                64 => try o.f64Const(val.toFloat(f64, zcu)),
                80 => try o.f80Const(val.toFloat(f80, zcu)),
                128 => try o.f128Const(val.toFloat(f128, zcu)),
            },
            .ptr => try o.lowerPtr(arg_val, 0),
            .slice => |slice| return o.builder.structConst(try o.lowerType(ty, repr), &.{
                try o.lowerValue(slice.ptr, repr),
                try o.lowerValue(slice.len, repr),
            }),
            .opt => |opt| {
                comptime assert(optional_layout_version == 3);
                const payload_ty = ty.optionalChild(zcu);

                const non_null_bit = try o.builder.intConst(.i8, @intFromBool(opt.val != .none));
                if (!payload_ty.hasRuntimeBits(zcu)) {
                    return non_null_bit;
                }
                const llvm_ty = try o.lowerType(ty, repr);
                if (ty.optionalReprIsPayload(zcu)) return switch (opt.val) {
                    .none => switch (llvm_ty.tag(&o.builder)) {
                        .integer => try o.builder.intConst(llvm_ty, 0),
                        .pointer => try o.builder.nullConst(llvm_ty),
                        .structure => try o.builder.zeroInitConst(llvm_ty),
                        else => unreachable,
                    },
                    else => |payload| try o.lowerValue(payload, repr),
                };
                assert(payload_ty.zigTypeTag(zcu) != .@"fn");

                var fields: [3]Builder.Type = undefined;
                var vals: [3]Builder.Constant = undefined;
                vals[0] = switch (opt.val) {
                    .none => try o.builder.undefConst(try o.lowerType(payload_ty, repr)),
                    else => |payload| try o.lowerValue(payload, repr),
                };
                vals[1] = non_null_bit;
                fields[0] = vals[0].typeOf(&o.builder);
                fields[1] = vals[1].typeOf(&o.builder);

                const llvm_ty_fields = llvm_ty.structFields(&o.builder);
                if (llvm_ty_fields.len > 2) {
                    assert(llvm_ty_fields.len == 3);
                    fields[2] = llvm_ty_fields[2];
                    vals[2] = try o.builder.undefConst(fields[2]);
                }
                return o.builder.structConst(try o.builder.structType(
                    llvm_ty.structKind(&o.builder),
                    fields[0..llvm_ty_fields.len],
                ), vals[0..llvm_ty_fields.len]);
            },
            .bitpack => |bitpack| return o.lowerValue(bitpack.backing_int_val, repr),
            .aggregate => |aggregate| switch (ip.indexToKey(ty.toIntern())) {
                .array_type => |array_type| switch (aggregate.storage) {
                    .bytes => |bytes| try o.builder.stringConst(try o.builder.string(
                        bytes.toSlice(array_type.lenIncludingSentinel(), ip),
                    )),
                    .elems => |elems| {
                        const array_ty = try o.lowerType(ty, repr);
                        const elem_ty = array_ty.childType(&o.builder);
                        assert(elems.len == array_ty.aggregateLen(&o.builder));

                        const ExpectedContents = extern struct {
                            vals: [Builder.expected_fields_len]Builder.Constant,
                            fields: [Builder.expected_fields_len]Builder.Type,
                        };
                        var bfa_buf: ExpectedContents = undefined;
                        var bfa: std.heap.BufferFirstAllocator = .init(@ptrCast(&bfa_buf), o.gpa);
                        const allocator = bfa.allocator();
                        const vals = try allocator.alloc(Builder.Constant, elems.len);
                        defer allocator.free(vals);
                        const fields = try allocator.alloc(Builder.Type, elems.len);
                        defer allocator.free(fields);

                        var need_unnamed = false;
                        for (vals, fields, elems) |*result_val, *result_field, elem| {
                            result_val.* = try o.lowerValue(elem, repr);
                            result_field.* = result_val.typeOf(&o.builder);
                            if (result_field.* != elem_ty) need_unnamed = true;
                        }
                        return if (need_unnamed) try o.builder.structConst(
                            try o.builder.structType(.normal, fields),
                            vals,
                        ) else try o.builder.arrayConst(array_ty, vals);
                    },
                    .repeated_elem => |elem| {
                        const len: usize = @intCast(array_type.len);
                        const len_including_sentinel: usize = @intCast(array_type.lenIncludingSentinel());
                        const array_ty = try o.lowerType(ty, repr);
                        const elem_ty = array_ty.childType(&o.builder);

                        const ExpectedContents = extern struct {
                            vals: [Builder.expected_fields_len]Builder.Constant,
                            fields: [Builder.expected_fields_len]Builder.Type,
                        };
                        var bfa_buf: ExpectedContents = undefined;
                        var bfa: std.heap.BufferFirstAllocator = .init(@ptrCast(&bfa_buf), o.gpa);
                        const allocator = bfa.allocator();
                        const vals = try allocator.alloc(Builder.Constant, len_including_sentinel);
                        defer allocator.free(vals);
                        const fields = try allocator.alloc(Builder.Type, len_including_sentinel);
                        defer allocator.free(fields);

                        var need_unnamed = false;
                        @memset(vals[0..len], try o.lowerValue(elem, repr));
                        @memset(fields[0..len], vals[0].typeOf(&o.builder));
                        if (fields[0] != elem_ty) need_unnamed = true;

                        if (array_type.sentinel != .none) {
                            vals[len] = try o.lowerValue(array_type.sentinel, repr);
                            fields[len] = vals[len].typeOf(&o.builder);
                            if (fields[len] != elem_ty) need_unnamed = true;
                        }

                        return if (need_unnamed) try o.builder.structConst(
                            try o.builder.structType(.@"packed", fields),
                            vals,
                        ) else try o.builder.arrayConst(array_ty, vals);
                    },
                },
                .vector_type => |vector_type| {
                    const vector_ty = try o.lowerType(ty, repr);
                    const ExpectedContents = [Builder.expected_fields_len]Builder.Constant;
                    var bfa_buf: ExpectedContents = undefined;
                    var bfa: std.heap.BufferFirstAllocator = .init(@ptrCast(&bfa_buf), o.gpa);
                    const allocator = bfa.allocator();
                    const is_by_ref = isByRef(ty, zcu);
                    switch (aggregate.storage) {
                        .bytes, .elems => {
                            const vals = try allocator.alloc(Builder.Constant, vector_type.len);
                            defer allocator.free(vals);

                            switch (aggregate.storage) {
                                .bytes => |bytes| for (vals, bytes.toSlice(vector_type.len, ip)) |*result_val, byte| {
                                    result_val.* = try o.builder.intConst(.i8, byte);
                                },
                                .elems => |elems| for (vals, elems) |*result_val, elem| {
                                    result_val.* = try o.lowerValue(elem, if (is_by_ref) repr else .as_value);
                                },
                                .repeated_elem => unreachable,
                            }
                            return if (is_by_ref)
                                o.builder.arrayConst(vector_ty, vals)
                            else
                                o.builder.vectorConst(vector_ty, vals);
                        },
                        .repeated_elem => |elem| if (is_by_ref) {
                            const vals = try allocator.alloc(Builder.Constant, vector_type.len);
                            defer allocator.free(vals);
                            @memset(vals, try o.lowerValue(elem, repr));
                            return o.builder.arrayConst(vector_ty, vals);
                        } else return o.builder.splatConst(vector_ty, try o.lowerValue(elem, .as_value)),
                    }
                },
                .tuple_type => |tuple| {
                    const struct_ty = try o.lowerType(ty, repr);
                    const llvm_len = struct_ty.aggregateLen(&o.builder);

                    const ExpectedContents = extern struct {
                        vals: [Builder.expected_fields_len]Builder.Constant,
                        fields: [Builder.expected_fields_len]Builder.Type,
                    };
                    var bfa_buf: ExpectedContents = undefined;
                    var bfa: std.heap.BufferFirstAllocator = .init(@ptrCast(&bfa_buf), o.gpa);
                    const allocator = bfa.allocator();
                    const vals = try allocator.alloc(Builder.Constant, llvm_len);
                    defer allocator.free(vals);
                    const fields = try allocator.alloc(Builder.Type, llvm_len);
                    defer allocator.free(fields);

                    comptime assert(struct_layout_version == 2);
                    var llvm_index: usize = 0;
                    var offset: u64 = 0;
                    var big_align: InternPool.Alignment = .@"1";
                    var need_unnamed = false;
                    for (
                        tuple.types.get(ip),
                        tuple.values.get(ip),
                        0..,
                    ) |field_ty, field_comptime_val, field_index| {
                        if (field_comptime_val != .none) continue;
                        if (!Type.fromInterned(field_ty).hasRuntimeBits(zcu)) continue;

                        const field_align = Type.fromInterned(field_ty).abiAlignment(zcu);
                        big_align = big_align.max(field_align);
                        const prev_offset = offset;
                        offset = field_align.forward(offset);

                        const padding_len = offset - prev_offset;
                        if (padding_len > 0) {
                            // TODO make this and all other padding elsewhere in debug
                            // builds be 0xaa not undef.
                            fields[llvm_index] = try o.builder.arrayType(padding_len, .i8);
                            vals[llvm_index] = try o.builder.undefConst(fields[llvm_index]);
                            assert(fields[llvm_index] == struct_ty.structFields(&o.builder)[llvm_index]);
                            llvm_index += 1;
                        }

                        vals[llvm_index] = switch (aggregate.storage) {
                            .bytes => |bytes| try o.builder.intConst(.i8, bytes.at(field_index, ip)),
                            .elems => |elems| try o.lowerValue(elems[field_index], repr),
                            .repeated_elem => |elem| try o.lowerValue(elem, repr),
                        };
                        fields[llvm_index] = vals[llvm_index].typeOf(&o.builder);
                        if (fields[llvm_index] != struct_ty.structFields(&o.builder)[llvm_index])
                            need_unnamed = true;
                        llvm_index += 1;

                        offset += Type.fromInterned(field_ty).abiSize(zcu);
                    }
                    {
                        const prev_offset = offset;
                        offset = big_align.forward(offset);
                        const padding_len = offset - prev_offset;
                        if (padding_len > 0) {
                            fields[llvm_index] = try o.builder.arrayType(padding_len, .i8);
                            vals[llvm_index] = try o.builder.undefConst(fields[llvm_index]);
                            assert(fields[llvm_index] == struct_ty.structFields(&o.builder)[llvm_index]);
                            llvm_index += 1;
                        }
                    }
                    assert(llvm_index == llvm_len);

                    return o.builder.structConst(if (need_unnamed)
                        try o.builder.structType(struct_ty.structKind(&o.builder), fields)
                    else
                        struct_ty, vals);
                },
                .struct_type => {
                    const struct_type = ip.loadStructType(ty.toIntern());
                    const struct_ty = try o.lowerType(ty, repr);
                    assert(struct_type.layout != .@"packed");
                    const llvm_len = struct_ty.aggregateLen(&o.builder);

                    const ExpectedContents = extern struct {
                        vals: [Builder.expected_fields_len]Builder.Constant,
                        fields: [Builder.expected_fields_len]Builder.Type,
                    };
                    var bfa_buf: ExpectedContents = undefined;
                    var bfa: std.heap.BufferFirstAllocator = .init(@ptrCast(&bfa_buf), o.gpa);
                    const allocator = bfa.allocator();
                    const vals = try allocator.alloc(Builder.Constant, llvm_len);
                    defer allocator.free(vals);
                    const fields = try allocator.alloc(Builder.Type, llvm_len);
                    defer allocator.free(fields);

                    comptime assert(struct_layout_version == 2);
                    var llvm_index: usize = 0;
                    var offset: u64 = 0;
                    var need_unnamed = false;
                    var field_it = struct_type.iterateRuntimeOrder(ip);
                    while (field_it.next()) |field_index| {
                        const field_ty = Type.fromInterned(struct_type.field_types.get(ip)[field_index]);
                        const prev_offset = offset;
                        offset = struct_type.field_offsets.get(ip)[field_index];

                        const padding_len = offset - prev_offset;
                        if (padding_len > 0) {
                            // TODO make this and all other padding elsewhere in debug
                            // builds be 0xaa not undef.
                            fields[llvm_index] = try o.builder.arrayType(padding_len, .i8);
                            vals[llvm_index] = try o.builder.undefConst(fields[llvm_index]);
                            assert(fields[llvm_index] ==
                                struct_ty.structFields(&o.builder)[llvm_index]);
                            llvm_index += 1;
                        }

                        if (!field_ty.hasRuntimeBits(zcu)) {
                            // This is a zero-bit field - we only needed it for the alignment.
                            continue;
                        }

                        vals[llvm_index] = switch (aggregate.storage) {
                            .bytes => |bytes| try o.builder.intConst(.i8, bytes.at(field_index, ip)),
                            .elems => |elems| try o.lowerValue(elems[field_index], repr),
                            .repeated_elem => |elem| try o.lowerValue(elem, repr),
                        };
                        fields[llvm_index] = vals[llvm_index].typeOf(&o.builder);
                        if (fields[llvm_index] != struct_ty.structFields(&o.builder)[llvm_index])
                            need_unnamed = true;
                        llvm_index += 1;

                        offset += field_ty.abiSize(zcu);
                    }
                    {
                        const prev_offset = offset;
                        offset = struct_type.alignment.forward(offset);
                        const padding_len = offset - prev_offset;
                        if (padding_len > 0) {
                            fields[llvm_index] = try o.builder.arrayType(padding_len, .i8);
                            vals[llvm_index] = try o.builder.undefConst(fields[llvm_index]);
                            assert(fields[llvm_index] == struct_ty.structFields(&o.builder)[llvm_index]);
                            llvm_index += 1;
                        }
                    }
                    assert(llvm_index == llvm_len);

                    return o.builder.structConst(if (need_unnamed)
                        try o.builder.structType(struct_ty.structKind(&o.builder), fields)
                    else
                        struct_ty, vals);
                },
                else => unreachable,
            },
            .un => |un| {
                const union_ty = try o.lowerType(ty, repr);
                const layout = ty.unionGetLayout(zcu);
                if (layout.payload_size == 0) return o.lowerValue(un.tag, repr);

                const union_obj = zcu.typeToUnion(ty).?;
                const container_layout = union_obj.layout;
                assert(container_layout != .@"packed");

                var need_unnamed = false;
                const payload = if (un.tag != .none) p: {
                    const field_index = zcu.unionTagFieldIndex(union_obj, Value.fromInterned(un.tag)).?;
                    const field_ty = Type.fromInterned(union_obj.field_types.get(ip)[field_index]);

                    // Sometimes we must make an unnamed struct because LLVM does
                    // not support bitcasting our payload struct to the true union payload type.
                    // Instead we use an unnamed struct and every reference to the global
                    // must pointer cast to the expected type before accessing the union.
                    need_unnamed = layout.most_aligned_field != field_index;

                    if (!field_ty.hasRuntimeBits(zcu)) {
                        const padding_len = layout.payload_size;
                        break :p try o.builder.undefConst(try o.builder.arrayType(padding_len, .i8));
                    }
                    const payload = try o.lowerValue(un.val, repr);
                    const payload_ty = payload.typeOf(&o.builder);
                    if (payload_ty != union_ty.structFields(&o.builder)[
                        @intFromBool(layout.tag_size > 0 and layout.tag_align.compare(.gte, layout.payload_align))
                    ]) need_unnamed = true;
                    const field_size = field_ty.abiSize(zcu);
                    if (field_size == layout.payload_size) break :p payload;
                    const padding_len = layout.payload_size - field_size;
                    const padding_ty = try o.builder.arrayType(padding_len, .i8);
                    break :p try o.builder.structConst(
                        try o.builder.structType(.@"packed", &.{ payload_ty, padding_ty }),
                        &.{ payload, try o.builder.undefConst(padding_ty) },
                    );
                } else p: {
                    assert(layout.tag_size == 0);
                    const union_val = try o.lowerValue(un.val, repr);
                    need_unnamed = true;
                    break :p union_val;
                };

                const payload_ty = payload.typeOf(&o.builder);
                if (layout.tag_size == 0) return o.builder.structConst(if (need_unnamed)
                    try o.builder.structType(union_ty.structKind(&o.builder), &.{payload_ty})
                else
                    union_ty, &.{payload});
                const tag = try o.lowerValue(un.tag, repr);
                const tag_ty = tag.typeOf(&o.builder);
                var fields: [3]Builder.Type = undefined;
                var vals: [3]Builder.Constant = undefined;
                var len: usize = 2;
                if (layout.tag_align.compare(.gte, layout.payload_align)) {
                    fields = .{ tag_ty, payload_ty, undefined };
                    vals = .{ tag, payload, undefined };
                } else {
                    fields = .{ payload_ty, tag_ty, undefined };
                    vals = .{ payload, tag, undefined };
                }
                if (layout.padding != 0) {
                    fields[2] = try o.builder.arrayType(layout.padding, .i8);
                    vals[2] = try o.builder.undefConst(fields[2]);
                    len = 3;
                }
                return o.builder.structConst(if (need_unnamed)
                    try o.builder.structType(union_ty.structKind(&o.builder), fields[0..len])
                else
                    union_ty, vals[0..len]);
            },
            .memoized_call => unreachable,
        };
    }

    pub fn f16Const(o: *Object, val: f16) Allocator.Error!Builder.Constant {
        return switch (std.zig.target.compilerRtFloatAbi(o.zcu.getTarget(), 16)) {
            .hard => o.builder.halfConst(val),
            .soft => o.builder.intConst(.i16, @as(u16, @bitCast(val))),
        };
    }

    pub fn f32Const(o: *Object, val: f32) Allocator.Error!Builder.Constant {
        return switch (std.zig.target.compilerRtFloatAbi(o.zcu.getTarget(), 32)) {
            .hard => o.builder.floatConst(val),
            .soft => o.builder.intConst(.i32, @as(u32, @bitCast(val))),
        };
    }

    pub fn f64Const(o: *Object, val: f64) Allocator.Error!Builder.Constant {
        return switch (std.zig.target.compilerRtFloatAbi(o.zcu.getTarget(), 64)) {
            .hard => o.builder.doubleConst(val),
            .soft => o.builder.intConst(.i64, @as(u64, @bitCast(val))),
        };
    }

    pub fn f80Const(o: *Object, val: f80) Allocator.Error!Builder.Constant {
        switch (std.zig.target.compilerRtFloatAbi(o.zcu.getTarget(), 80)) {
            .hard => return o.builder.x86_fp80Const(val),
            .soft => {},
        }
        var llvm_field_tags_buf: [5]SoftF80Layout.LlvmFieldTag = undefined;
        var llvm_field_types_buf: [5]Builder.Type = undefined;
        const f80_layout = try o.softF80Layout(.{
            .llvm_field_tags_buf = &llvm_field_tags_buf,
            .llvm_field_types_buf = &llvm_field_types_buf,
        });
        const llvm_field_types = llvm_field_types_buf[0..f80_layout.llvm_fields_len];
        const f80_llvm_ty = try o.builder.structType(.normal, llvm_field_types);
        const f80_repr: packed struct { mantissa: u64, exponent: u16 } = @bitCast(val);
        var llvm_field_vals_buf: [5]Builder.Constant = undefined;
        const llvm_field_vals = llvm_field_vals_buf[0..f80_layout.llvm_fields_len];
        for (
            llvm_field_vals,
            llvm_field_tags_buf[0..f80_layout.llvm_fields_len],
            llvm_field_types,
        ) |*llvm_field_val, llvm_field_tag, llvm_field_type|
            llvm_field_val.* = switch (llvm_field_tag) {
                .mantissa => try o.builder.intConst(llvm_field_type, f80_repr.mantissa),
                .exponent => try o.builder.intConst(llvm_field_type, f80_repr.exponent),
                .padding => try o.builder.undefConst(llvm_field_type),
            };
        return o.builder.structConst(f80_llvm_ty, llvm_field_vals);
    }

    pub fn f128Const(o: *Object, val: f128) Allocator.Error!Builder.Constant {
        switch (std.zig.target.compilerRtFloatAbi(o.zcu.getTarget(), 128)) {
            .hard => return o.builder.fp128Const(val),
            .soft => {},
        }
        var llvm_field_tags_buf: [5]SoftF128Layout.LlvmFieldTag = undefined;
        var llvm_field_types_buf: [5]Builder.Type = undefined;
        const f128_layout = try o.softF128Layout(.{
            .llvm_field_tags_buf = &llvm_field_tags_buf,
            .llvm_field_types_buf = &llvm_field_types_buf,
        });
        const llvm_field_types = llvm_field_types_buf[0..f128_layout.llvm_fields_len];
        const f128_llvm_ty = try o.builder.structType(.normal, llvm_field_types);
        const f128_repr: packed struct { lo: u64, hi: u64 } = @bitCast(val);
        var llvm_field_vals_buf: [5]Builder.Constant = undefined;
        const llvm_field_vals = llvm_field_vals_buf[0..f128_layout.llvm_fields_len];
        for (
            llvm_field_vals,
            llvm_field_tags_buf[0..f128_layout.llvm_fields_len],
            llvm_field_types,
        ) |*llvm_field_val, llvm_field_tag, llvm_field_type|
            llvm_field_val.* = switch (llvm_field_tag) {
                .lo => try o.builder.intConst(llvm_field_type, f128_repr.lo),
                .hi => try o.builder.intConst(llvm_field_type, f128_repr.hi),
                .padding => try o.builder.undefConst(llvm_field_type),
            };
        return o.builder.structConst(f128_llvm_ty, llvm_field_vals);
    }

    pub fn lowerConstRef(
        o: *Object,
        constant: Builder.Constant,
        @"align": Builder.Alignment,
    ) Allocator.Error!Builder.Constant {
        assert(@"align" != .default);
        const zcu = o.zcu;
        const gpa = zcu.comp.gpa;
        const gop = try o.const_map.getOrPut(gpa, constant);
        if (gop.found_existing) {
            // Keep the greater of the two alignments.
            const llvm_variable = gop.value_ptr.*;
            const llvm_old_align = llvm_variable.getAlignment(&o.builder);
            const llvm_new_align = llvm_old_align.max(@"align");
            llvm_variable.setAlignment(llvm_new_align, &o.builder);
            return llvm_variable.ptrConst(&o.builder).global.toConst();
        }
        errdefer assert(o.const_map.remove(constant));

        const llvm_ty = constant.typeOf(&o.builder);
        const llvm_addrspace = toLlvmAddressSpace(.generic, zcu.getTarget());
        const llvm_variable = try o.builder.addVariable(.empty, llvm_ty, llvm_addrspace);
        gop.value_ptr.* = llvm_variable;
        try llvm_variable.setInitializer(constant, &o.builder);
        llvm_variable.setMutability(.constant, &o.builder);
        llvm_variable.setAlignment(@"align", &o.builder);
        const llvm_global = llvm_variable.ptrConst(&o.builder).global;
        llvm_global.setLinkage(.private, &o.builder);
        llvm_global.setUnnamedAddr(.unnamed_addr, &o.builder);
        return llvm_global.toConst();
    }

    fn lowerPtr(
        o: *Object,
        ptr_val: InternPool.Index,
        prev_offset: u64,
    ) Allocator.Error!Builder.Constant {
        const zcu = o.zcu;
        const ptr = zcu.intern_pool.indexToKey(ptr_val).ptr;
        const offset: u64 = prev_offset + ptr.byte_offset;
        return switch (ptr.base_addr) {
            .nav => |nav| {
                const base_ptr = try o.lowerNavRef(nav);
                return o.builder.gepConst(.inbounds, .i8, base_ptr, null, &.{
                    try o.builder.intConst(.i64, offset),
                });
            },
            .uav => |uav| {
                const orig_ptr_ty: Type = .fromInterned(uav.orig_ty);
                const base_ptr = try o.lowerUavRef(
                    uav.val,
                    orig_ptr_ty.ptrAlignment(zcu).toLlvm(),
                    orig_ptr_ty.ptrAddressSpace(zcu),
                );
                return o.builder.gepConst(.inbounds, .i8, base_ptr, null, &.{
                    try o.builder.intConst(.i64, offset),
                });
            },
            .int => try o.builder.castConst(
                .inttoptr,
                try o.builder.intConst(try o.lowerType(.usize, .as_value), offset),
                try o.lowerType(.fromInterned(ptr.ty), .as_value),
            ),
            .eu_payload => |eu_ptr| try o.lowerPtr(
                eu_ptr,
                offset + codegen.errUnionPayloadOffset(
                    Value.fromInterned(eu_ptr).typeOf(zcu).childType(zcu),
                    zcu,
                ),
            ),
            .opt_payload => |opt_ptr| try o.lowerPtr(opt_ptr, offset),
            .field => |field| {
                const agg_ty = Value.fromInterned(field.base).typeOf(zcu).childType(zcu);
                const field_off: u64 = switch (agg_ty.zigTypeTag(zcu)) {
                    .pointer => off: {
                        assert(agg_ty.isSlice(zcu));
                        break :off switch (field.index) {
                            Value.slice_ptr_index => 0,
                            Value.slice_len_index => @divExact(zcu.getTarget().ptrBitWidth(), 8),
                            else => unreachable,
                        };
                    },
                    .@"struct", .@"union" => switch (agg_ty.containerLayout(zcu)) {
                        .auto => agg_ty.structFieldOffset(@intCast(field.index), zcu),
                        .@"extern", .@"packed" => unreachable,
                    },
                    else => unreachable,
                };
                return o.lowerPtr(field.base, offset + field_off);
            },
            .arr_elem => |arr_elem| {
                const base_ptr_ty = Value.fromInterned(arr_elem.base).typeOf(zcu);
                assert(base_ptr_ty.ptrSize(zcu) == .many);
                const elem_size = base_ptr_ty.childType(zcu).abiSize(zcu);
                return o.lowerPtr(arr_elem.base, offset + elem_size * arr_elem.index);
            },
            .comptime_field => unreachable,
            .comptime_alloc => unreachable,
        };
    }

    pub fn lowerPtrToVoid(
        o: *Object,
        /// Must not be `.default`.
        @"align": Builder.Alignment,
        @"addrspace": std.lang.AddressSpace,
    ) Allocator.Error!Builder.Constant {
        const addr: u64 = @"align".toByteUnits().?;
        const llvm_usize = try o.lowerType(.usize, .as_value);
        const llvm_addr = try o.builder.intConst(llvm_usize, addr);
        const llvm_ptr_ty = try o.builder.ptrType(toLlvmAddressSpace(@"addrspace", o.zcu.getTarget()));
        return o.builder.castConst(.inttoptr, llvm_addr, llvm_ptr_ty);
    }

    pub fn lowerUavRef(
        o: *Object,
        uav_val: InternPool.Index,
        /// Must not be `.default`.
        @"align": Builder.Alignment,
        @"addrspace": std.lang.AddressSpace,
    ) Allocator.Error!Builder.Constant {
        assert(@"align" != .default);

        const zcu = o.zcu;
        const ip = &zcu.intern_pool;
        const gpa = zcu.comp.gpa;

        const uav_ty: Type = .fromInterned(ip.typeOf(uav_val));

        switch (ip.indexToKey(uav_val)) {
            .func => unreachable, // should be using a Nav ref
            .@"extern" => unreachable, // should be using a Nav ref
            else => {},
        }

        if (!uav_ty.hasRuntimeBits(zcu)) {
            return o.lowerPtrToVoid(@"align", @"addrspace");
        }

        const llvm_addrspace = toLlvmAddressSpace(@"addrspace", zcu.getTarget());

        const gop = try o.uav_map.getOrPut(gpa, .{ .val = uav_val, .@"addrspace" = @"addrspace" });
        if (gop.found_existing) {
            // Keep the greater of the two alignments.
            const llvm_variable = gop.value_ptr.*;
            const llvm_old_align = llvm_variable.getAlignment(&o.builder);
            const llvm_new_align = llvm_old_align.max(@"align");
            llvm_variable.setAlignment(llvm_new_align, &o.builder);
            return llvm_variable.ptrConst(&o.builder).global.toConst();
        }
        errdefer assert(o.uav_map.remove(.{ .val = uav_val, .@"addrspace" = @"addrspace" }));

        const llvm_name = try o.builder.strtabStringFmt("__anon_{d}", .{@backingInt(uav_val)});
        const llvm_variable = try o.builder.addVariable(llvm_name, .void, llvm_addrspace);
        gop.value_ptr.* = llvm_variable;
        try llvm_variable.setInitializer(try o.lowerValue(uav_val, .in_memory), &o.builder);
        llvm_variable.setMutability(.constant, &o.builder);
        llvm_variable.setAlignment(@"align", &o.builder);
        const llvm_global = llvm_variable.ptrConst(&o.builder).global;
        llvm_global.setLinkage(if (o.builder.strip) .private else .internal, &o.builder);
        llvm_global.setUnnamedAddr(.unnamed_addr, &o.builder);
        return llvm_global.toConst();
    }

    pub fn lowerNavRef(o: *Object, nav_id: InternPool.Nav.Index) Allocator.Error!Builder.Constant {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;
        const gpa = zcu.comp.gpa;

        const nav = ip.getNav(nav_id);
        const nav_ty: Type = .fromInterned(nav.resolved.?.type);
        if (!nav_ty.isRuntimeFnOrHasRuntimeBits(zcu) and nav.getExtern(ip) == null) {
            const nav_align = switch (nav.resolved.?.@"align") {
                .none => nav_ty.abiAlignment(zcu),
                else => |a| a,
            };
            return o.lowerPtrToVoid(nav_align.toLlvm(), nav.resolved.?.@"addrspace");
        }

        const gop = try o.nav_map.getOrPut(gpa, nav_id);
        if (!gop.found_existing) {
            errdefer assert(o.nav_map.remove(nav_id));
            // The NAV hasn't been lowered yet, so generate a placeholder global whose details will
            // be filled in later.
            const llvm_name = try o.builder.strtabString(nav.fqn.toSlice(ip));
            gop.value_ptr.* = try o.builder.addGlobal(llvm_name, .{
                .type = .void, // placeholder; populated by `updateNav`/`updateFunc`
                .kind = .{ .alias = .none }, // placeholder; populated by `updateNav`/`updateFunc`
            });
        }
        const llvm_global = gop.value_ptr.*;

        // We need to make sure the global's address space is up to date, because that affects the
        // type of a pointer to this global. But everything else about the global will be populated
        // by `updateNav` or `updateFunc`.
        llvm_global.ptr(&o.builder).addr_space = toLlvmAddressSpace(nav.resolved.?.@"addrspace", zcu.getTarget());
        return llvm_global.toConst();
    }

    pub fn addByValParamAttrs(
        o: *Object,
        pt: Zcu.PerThread,
        attributes: *Builder.FunctionAttributes.Wip,
        param_ty: Type,
        param_index: u32,
        fn_info: FuncInfo,
        llvm_arg_i: u32,
    ) Allocator.Error!void {
        const zcu = o.zcu;
        if (param_ty.isPtrAtRuntime(zcu)) {
            const ptr_info = param_ty.ptrInfo(zcu);
            if (std.math.cast(u5, param_index)) |i| {
                if (@as(u1, @truncate(fn_info.noalias_bits >> i)) != 0) {
                    try attributes.addParamAttr(llvm_arg_i, .@"noalias", &o.builder);
                }
            }
            if (!param_ty.isPtrLikeOptional(zcu) and
                !ptr_info.flags.is_allowzero and
                ptr_info.flags.address_space == .generic)
            {
                try attributes.addParamAttr(llvm_arg_i, .nonnull, &o.builder);
            }
            switch (fn_info.cc) {
                else => {},
                .x86_64_interrupt,
                .x86_interrupt,
                => {
                    const child_type = try o.lowerType(.fromInterned(ptr_info.child), .in_memory);
                    try attributes.addParamAttr(llvm_arg_i, .{ .byval = child_type }, &o.builder);
                },
            }
            if (ptr_info.flags.is_const) {
                try attributes.addParamAttr(llvm_arg_i, .readonly, &o.builder);
            }
            const elem_align: Builder.Alignment.Lazy = switch (ptr_info.flags.alignment) {
                else => |a| .wrap(a.toLlvm()),
                .none => try o.lazyAbiAlignment(pt, .fromInterned(ptr_info.child)),
            };
            try attributes.addParamAttr(llvm_arg_i, .{ .@"align" = elem_align }, &o.builder);
        } else if (ccAbiPromoteInt(fn_info.cc, zcu, param_ty)) |s| switch (s) {
            .signed => try attributes.addParamAttr(llvm_arg_i, .signext, &o.builder),
            .unsigned => try attributes.addParamAttr(llvm_arg_i, .zeroext, &o.builder),
        };
    }

    pub const Byval = struct { alignment: InternPool.Alignment = .none };
    pub fn addByRefParamAttrs(
        o: *Object,
        attributes: *Builder.FunctionAttributes.Wip,
        llvm_arg_i: u32,
        maybe_byval: ?Byval,
        param_ty: Type,
    ) Allocator.Error!void {
        const llvm_param_ty = try o.lowerType(param_ty, .in_memory);
        try attributes.addParamAttr(llvm_arg_i, .readonly, &o.builder);
        try attributes.addParamAttr(llvm_arg_i, .nonnull, &o.builder);
        try attributes.addParamAttr(llvm_arg_i, .noundef, &o.builder);
        const alignment = if (maybe_byval) |byval| alignment: {
            try attributes.addParamAttr(llvm_arg_i, .{ .byval = llvm_param_ty }, &o.builder);
            break :alignment byval.alignment;
        } else .none;
        try attributes.addParamAttr(llvm_arg_i, .{ .@"align" = .wrap(switch (alignment) {
            .none => param_ty.abiAlignment(o.zcu),
            else => alignment,
        }.toLlvm()) }, &o.builder);
    }

    pub fn getErrorNameTable(o: *Object) Allocator.Error!Builder.Variable.Index {
        if (o.error_name_table != .none) return o.error_name_table;

        const name = try o.builder.strtabString("__zig_error_name_table");
        // TODO: Address space
        const llvm_variable = try o.builder.addVariable(name, .ptr, .default);
        llvm_variable.setMutability(.constant, &o.builder);
        llvm_variable.setAlignment(
            Type.slice_const_u8_sentinel_0.abiAlignment(o.zcu).toLlvm(),
            &o.builder,
        );
        const llvm_global = llvm_variable.ptrConst(&o.builder).global;
        llvm_global.setLinkage(.private, &o.builder);
        llvm_global.setUnnamedAddr(.unnamed_addr, &o.builder);

        o.error_name_table = llvm_variable;
        return llvm_variable;
    }

    pub fn getErrorsLen(o: *Object) Allocator.Error!Builder.Variable.Index {
        const builder = &o.builder;
        if (o.errors_len_variable == .none) {
            const llvm_err_int_ty = try o.errorIntType(.in_memory);
            const name = try builder.strtabString("__zig_errors_len");
            const llvm_variable = try builder.addVariable(name, llvm_err_int_ty, .default);
            llvm_variable.setMutability(.constant, builder);
            llvm_variable.setAlignment(Type.errorAbiAlignment(o.zcu).toLlvm(), builder);
            const llvm_global = llvm_variable.ptrConst(&o.builder).global;
            llvm_global.setLinkage(.private, builder);
            llvm_global.setUnnamedAddr(.unnamed_addr, builder);
            o.errors_len_variable = llvm_variable;
        }
        return o.errors_len_variable;
    }

    pub fn getEnumTagNameFunction(o: *Object, enum_ty: Type) Allocator.Error!Builder.Function.Index {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;

        const gop = try o.enum_tag_name_map.getOrPut(o.gpa, enum_ty.toIntern());
        if (gop.found_existing) return gop.value_ptr.*;
        errdefer assert(o.enum_tag_name_map.remove(enum_ty.toIntern()));
        const llvm_function = try o.builder.addFunction(
            // Dummy function type; `updateEnumTagNameFunction` will replace it with the correct type.
            // TODO: change the builder API so we don't need to do this.
            try o.builder.fnType(.void, &.{}, .normal),
            try o.builder.strtabStringFmt("__zig_tag_name_{f}", .{enum_ty.containerTypeName(ip).fqn.fmt(ip)}),
            toLlvmAddressSpace(.generic, zcu.getTarget()),
        );
        gop.value_ptr.* = llvm_function;
        try o.updateEnumTagNameFunction(enum_ty, llvm_function);
        return llvm_function;
    }
    fn updateEnumTagNameFunction(
        o: *Object,
        enum_ty: Type,
        llvm_function: Builder.Function.Index,
    ) Allocator.Error!void {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;
        const loaded_enum = ip.loadEnumType(enum_ty.toIntern());

        const llvm_usize_ty = try o.lowerType(.usize, .as_value);
        const llvm_ret_ty = try o.lowerType(.slice_const_u8_sentinel_0, .as_value);
        const llvm_int_ty = try o.lowerType(.fromInterned(loaded_enum.int_tag_type), .as_value);

        llvm_function.ptrConst(&o.builder).global.ptr(&o.builder).type =
            try o.builder.fnType(llvm_ret_ty, &.{llvm_int_ty}, .normal);

        var attributes: Builder.FunctionAttributes.Wip = .{};
        defer attributes.deinit(&o.builder);
        try o.addCommonFnAttributes(&attributes, zcu.root_mod, zcu.root_mod.omit_frame_pointer);

        llvm_function.setLinkage(if (o.builder.strip) .private else .internal, &o.builder);
        llvm_function.setCallConv(.fastcc, &o.builder);
        llvm_function.setAttributes(try attributes.finish(&o.builder), &o.builder);

        var wip = try Builder.WipFunction.init(&o.builder, .{
            .function = llvm_function,
            .strip = true,
        });
        defer wip.deinit();
        wip.cursor = .{ .block = try wip.block(0, "Entry") };

        const bad_value_block = try wip.block(1, "BadValue");
        const tag_int_value = wip.arg(0);
        var wip_switch = try wip.@"switch"(
            tag_int_value,
            bad_value_block,
            @intCast(loaded_enum.field_names.len),
            .none,
        );
        defer wip_switch.finish(&wip);

        for (0..loaded_enum.field_names.len) |field_index| {
            const name = try o.builder.stringNull(loaded_enum.field_names.get(ip)[field_index].toSlice(ip));
            const name_init = try o.builder.stringConst(name);
            const name_llvm_variable = try o.builder.addVariable(.empty, name_init.typeOf(&o.builder), .default);
            try name_llvm_variable.setInitializer(name_init, &o.builder);
            name_llvm_variable.setMutability(.constant, &o.builder);
            name_llvm_variable.setAlignment(comptime .fromByteUnits(1), &o.builder);
            const name_llvm_global = name_llvm_variable.ptrConst(&o.builder).global;
            name_llvm_global.setLinkage(.private, &o.builder);
            name_llvm_global.setUnnamedAddr(.unnamed_addr, &o.builder);

            const name_val = try o.builder.structValue(llvm_ret_ty, &.{
                name_llvm_global.toConst(),
                try o.builder.intConst(llvm_usize_ty, name.slice(&o.builder).?.len - 1),
            });

            const return_block = try wip.block(1, "Name");
            const llvm_tag_val = switch (loaded_enum.field_values.getOrNone(ip, field_index)) {
                .none => try o.builder.intConst(llvm_int_ty, field_index), // auto-numbered
                else => |tag_val_ip| try o.lowerValue(tag_val_ip, .as_value),
            };
            try wip_switch.addCase(llvm_tag_val, return_block, &wip);

            wip.cursor = .{ .block = return_block };
            _ = try wip.ret(name_val);
        }

        wip.cursor = .{ .block = bad_value_block };
        _ = try wip.@"unreachable"();

        try wip.finish();
    }

    pub fn lazyAbiAlignment(o: *Object, pt: Zcu.PerThread, ty: Type) Allocator.Error!Builder.Alignment.Lazy {
        const index = o.type_pool.get(pt, .{ .llvm = o }, ty.toIntern()) catch |err| return @errorCast(err);
        return o.lazy_abi_aligns.items[@backingInt(index)];
    }

    pub fn getIsNamedEnumValueFunction(o: *Object, enum_ty: Type) Allocator.Error!Builder.Function.Index {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;

        const gop = try o.named_enum_map.getOrPut(o.gpa, enum_ty.toIntern());
        if (gop.found_existing) return gop.value_ptr.*;
        errdefer assert(o.named_enum_map.remove(enum_ty.toIntern()));
        const llvm_function = try o.builder.addFunction(
            // Dummy function type; `updateIsNamedEnumValue` will replace it with the correct type.
            // TODO: change the builder API so we don't need to do this.
            try o.builder.fnType(.void, &.{}, .normal),
            try o.builder.strtabStringFmt("__zig_is_named_enum_value_{f}", .{enum_ty.containerTypeName(ip).fqn.fmt(ip)}),
            toLlvmAddressSpace(.generic, zcu.getTarget()),
        );
        gop.value_ptr.* = llvm_function;
        try o.updateIsNamedEnumValueFunction(enum_ty, llvm_function);
        return llvm_function;
    }
    fn updateIsNamedEnumValueFunction(
        o: *Object,
        enum_ty: Type,
        llvm_function: Builder.Function.Index,
    ) Allocator.Error!void {
        const zcu = o.zcu;
        const ip = &zcu.intern_pool;
        const loaded_enum = ip.loadEnumType(enum_ty.toIntern());

        const llvm_int_ty = try o.lowerType(.fromInterned(loaded_enum.int_tag_type), .as_value);
        llvm_function.ptrConst(&o.builder).global.ptr(&o.builder).type =
            try o.builder.fnType(.i1, &.{llvm_int_ty}, .normal);

        var attributes: Builder.FunctionAttributes.Wip = .{};
        defer attributes.deinit(&o.builder);
        try o.addCommonFnAttributes(&attributes, zcu.root_mod, zcu.root_mod.omit_frame_pointer);

        llvm_function.setLinkage(if (o.builder.strip) .private else .internal, &o.builder);
        llvm_function.setCallConv(.fastcc, &o.builder);
        llvm_function.setAttributes(try attributes.finish(&o.builder), &o.builder);

        var wip: Builder.WipFunction = try .init(&o.builder, .{
            .function = llvm_function,
            .strip = true,
        });
        defer wip.deinit();
        wip.cursor = .{ .block = try wip.block(0, "Entry") };

        const named_block = try wip.block(@intCast(loaded_enum.field_names.len), "Named");
        const unnamed_block = try wip.block(1, "Unnamed");
        const tag_int_value = wip.arg(0);
        var wip_switch = try wip.@"switch"(tag_int_value, unnamed_block, @intCast(loaded_enum.field_names.len), .none);
        defer wip_switch.finish(&wip);

        if (loaded_enum.field_values.len > 0) {
            for (loaded_enum.field_values.get(ip)) |tag_val_ip| {
                const llvm_tag_val = try o.lowerValue(tag_val_ip, .as_value);
                try wip_switch.addCase(llvm_tag_val, named_block, &wip);
            }
        } else {
            // Auto-numbered.
            for (0..loaded_enum.field_names.len) |field_index| {
                const llvm_tag_val = try o.builder.intConst(llvm_int_ty, field_index);
                try wip_switch.addCase(llvm_tag_val, named_block, &wip);
            }
        }

        wip.cursor = .{ .block = named_block };
        _ = try wip.ret(.true);

        wip.cursor = .{ .block = unnamed_block };
        _ = try wip.ret(.false);

        try wip.finish();
    }

    pub fn getLibcFunction(
        o: *Object,
        pt: Zcu.PerThread,
        fn_name: Builder.StrtabString,
        fn_info: FuncInfo,
    ) Allocator.Error!Builder.Function.Index {
        if (o.builder.getGlobal(fn_name)) |global| return switch (global.ptrConst(&o.builder).kind) {
            .alias => |alias| alias.getAliasee(&o.builder).ptrConst(&o.builder).kind.function,
            .function => |function| function,
            .variable, .replaced => unreachable,
        };
        const llvm_function = try o.builder.addFunction(
            try o.lowerFnType(fn_info),
            fn_name,
            toLlvmAddressSpace(.generic, o.zcu.getTarget()),
        );
        var attributes: Builder.FunctionAttributes.Wip = .{};
        defer attributes.deinit(&o.builder);
        try o.addCallingConventionFnAttributes(pt, llvm_function, &attributes, .{
            .name = fn_name.slice(&o.builder).?,
        }, fn_info);
        llvm_function.setAttributes(try attributes.finish(&o.builder), &o.builder);
        return llvm_function;
    }
};

const CallingConventionInfo = struct {
    /// The LLVM calling convention to use.
    llvm_cc: Builder.CallConv,
    /// Whether to use an `alignstack` attribute to forcibly re-align the stack pointer in the function's prologue.
    align_stack: bool,
    /// Whether the function needs a `naked` attribute.
    naked: bool,
    /// How many leading register-sized integer parameters to apply the `inreg` attribute to.
    inreg_int_params: u2 = 0,
    /// How many leading floating-point parameters to apply the `inreg` attribute to.
    inreg_float_params: u3 = 0,
};

pub fn toLlvmCallConv(cc: std.lang.CallingConvention, target: *const std.Target) ?CallingConventionInfo {
    const llvm_cc = toLlvmCallConvTag(cc, target) orelse return null;
    const incoming_stack_alignment: ?u64, const inreg_int_params: u2, const inreg_float_params: u3 = switch (cc) {
        .x86_fastcall => |opts| .{ opts.incoming_stack_alignment, 2, 0 },
        .x86_vectorcall => |opts| .{ opts.incoming_stack_alignment, 2, 6 },
        inline else => |pl| switch (@TypeOf(pl)) {
            void => .{ null, 0, 0 },
            std.lang.CallingConvention.ArcInterruptOptions,
            std.lang.CallingConvention.ArmInterruptOptions,
            std.lang.CallingConvention.RiscvInterruptOptions,
            std.lang.CallingConvention.ShInterruptOptions,
            std.lang.CallingConvention.MicroblazeInterruptOptions,
            std.lang.CallingConvention.MipsInterruptOptions,
            std.lang.CallingConvention.CommonOptions,
            => .{ pl.incoming_stack_alignment, 0, 0 },
            std.lang.CallingConvention.X86RegparmOptions => .{ pl.incoming_stack_alignment, pl.register_params, 0 },
            std.lang.CallingConvention.SpirvKernelOptions,
            std.lang.CallingConvention.SpirvFragmentOptions,
            std.lang.CallingConvention.SpirvMeshOptions,
            => .{ null, 0, 0 },
            else => @compileError("TODO: toLlvmCallConv(." ++ @tagName(pl) ++ ")"),
        },
    };
    return .{
        .llvm_cc = llvm_cc,
        .align_stack = if (incoming_stack_alignment) |a| need_align: {
            const normal_stack_align = target.stackAlignment();
            break :need_align a < normal_stack_align;
        } else false,
        .naked = cc == .naked,
        .inreg_int_params = inreg_int_params,
        .inreg_float_params = inreg_float_params,
    };
}
pub fn toLlvmCallConvTag(cc_tag: std.lang.CallingConvention.Tag, target: *const std.Target) ?Builder.CallConv {
    if (target.cCallingConvention()) |default_c| {
        if (cc_tag == default_c) {
            return .ccc;
        }
    }
    return switch (cc_tag) {
        .@"inline" => unreachable,
        .auto, .async => .fastcc,
        .naked => .ccc,
        .x86_64_sysv => .x86_64_sysvcc,
        .x86_64_win => .win64cc,
        .x86_64_regcall_v3_sysv => if (target.cpu.arch == .x86_64 and target.os.tag != .windows)
            .x86_regcallcc
        else
            null,
        .x86_64_regcall_v4_win => if (target.cpu.arch == .x86_64 and target.os.tag == .windows)
            .x86_regcallcc // we use the "RegCallv4" module flag to make this correct
        else
            null,
        .x86_64_vectorcall => .x86_vectorcallcc,
        .x86_64_interrupt => .x86_intrcc,
        .x86_64_preserve_none => .preserve_nonecc,
        .x86_stdcall => .x86_stdcallcc,
        .x86_fastcall => .x86_fastcallcc,
        .x86_thiscall => .x86_thiscallcc,
        .x86_regcall_v3 => if (target.cpu.arch == .x86 and target.os.tag != .windows)
            .x86_regcallcc
        else
            null,
        .x86_regcall_v4_win => if (target.cpu.arch == .x86 and target.os.tag == .windows)
            .x86_regcallcc // we use the "RegCallv4" module flag to make this correct
        else
            null,
        .x86_vectorcall => .x86_vectorcallcc,
        .x86_interrupt => .x86_intrcc,
        .aarch64_vfabi => .aarch64_vector_pcs,
        .aarch64_vfabi_sve => .aarch64_sve_vector_pcs,
        .aarch64_preserve_none => .preserve_nonecc,
        .arm_aapcs => .arm_aapcscc,
        .arm_aapcs_vfp => .arm_aapcs_vfpcc,
        .riscv64_lp64_v => .riscv_vectorcallcc,
        .riscv32_ilp32_v => .riscv_vectorcallcc,
        .avr_builtin => .avr_builtincc,
        .avr_signal => .avr_signalcc,
        .avr_interrupt => .avr_intrcc,
        .m68k_rtd => .m68k_rtdcc,
        .m68k_interrupt => .m68k_intrcc,
        .msp430_interrupt => .msp430_intrcc,
        .amdgcn_kernel => .amdgpu_kernel,
        .amdgcn_cs => .amdgpu_cs,
        .nvptx_device => .ptx_device,
        .nvptx_kernel => .ptx_kernel,

        // Calling conventions which LLVM uses function attributes for.
        .riscv64_interrupt,
        .riscv32_interrupt,
        .arm_interrupt,
        .mips64_interrupt,
        .mips_interrupt,
        .csky_interrupt,
        => .ccc,

        // All the calling conventions which LLVM does not have a general representation for.
        // Note that these are often still supported through the `cCallingConvention` path above via `ccc`.
        .x86_16_cdecl,
        .x86_16_stdcall,
        .x86_16_regparmcall,
        .x86_16_interrupt,
        .x86_sysv,
        .x86_win,
        .x86_mingw,
        .x86_thiscall_mingw,
        .x86_64_x32,
        .aarch64_aapcs,
        .aarch64_aapcs_darwin,
        .aarch64_aapcs_win,
        .alpha_osf,
        .microblaze_std,
        .microblaze_interrupt,
        .mips64_n64,
        .mips64_n32,
        .mips_o32,
        .riscv64_lp64,
        .riscv32_ilp32,
        .sparc64_sysv,
        .sparc_sysv,
        .powerpc64_elf,
        .powerpc64_elf_altivec,
        .powerpc64_elf_v2,
        .powerpc_sysv,
        .powerpc_sysv_altivec,
        .powerpc_aix,
        .powerpc_aix_altivec,
        .wasm_mvp,
        .arc_sysv,
        .arc_interrupt,
        .avr_gnu,
        .bpf_std,
        .csky_sysv,
        .ez80_cet,
        .ez80_tiflags,
        .hexagon_sysv,
        .hexagon_sysv_hvx,
        .hppa_elf,
        .hppa64_elf,
        .kvx_lp64,
        .kvx_ilp32,
        .lanai_sysv,
        .loongarch64_lp64,
        .loongarch32_ilp32,
        .m68k_sysv,
        .m68k_gnu,
        .m88k_sysv,
        .msp430_eabi,
        .or1k_sysv,
        .propeller_sysv,
        .s390x_sysv,
        .s390x_sysv_vx,
        .sh_gnu,
        .sh_renesas,
        .sh_interrupt,
        .ve_sysv,
        .xcore_xs1,
        .xcore_xs2,
        .xtensa_call0,
        .xtensa_windowed,
        .amdgcn_device,
        .spirv_device,
        .spirv_kernel,
        .spirv_fragment,
        .spirv_vertex,
        .spirv_task,
        .spirv_mesh,
        .spork8,
        => null,
    };
}

/// Convert a zig-address space to an llvm address space.
pub fn toLlvmAddressSpace(address_space: std.lang.AddressSpace, target: *const std.Target) Builder.AddrSpace {
    for (llvmAddrSpaceInfo(target)) |info| if (info.zig == address_space) return info.llvm;
    unreachable;
}

const AddrSpaceInfo = struct {
    zig: ?std.lang.AddressSpace,
    llvm: Builder.AddrSpace,
    non_integral: bool = false,
    size: ?u16 = null,
    abi: ?u16 = null,
    pref: ?u16 = null,
    idx: ?u16 = null,
    force_in_data_layout: bool = false,
};
fn llvmAddrSpaceInfo(target: *const std.Target) []const AddrSpaceInfo {
    return switch (target.cpu.arch) {
        .x86, .x86_64 => &.{
            .{ .zig = .generic, .llvm = .default },
            .{ .zig = .gs, .llvm = Builder.AddrSpace.x86.gs },
            .{ .zig = .fs, .llvm = Builder.AddrSpace.x86.fs },
            .{ .zig = .ss, .llvm = Builder.AddrSpace.x86.ss },
            .{ .zig = null, .llvm = Builder.AddrSpace.x86.ptr32_sptr, .size = 32, .abi = 32, .force_in_data_layout = true },
            .{ .zig = null, .llvm = Builder.AddrSpace.x86.ptr32_uptr, .size = 32, .abi = 32, .force_in_data_layout = true },
            .{ .zig = null, .llvm = Builder.AddrSpace.x86.ptr64, .size = 64, .abi = 64, .force_in_data_layout = true },
        },
        .nvptx, .nvptx64 => &.{
            .{ .zig = .generic, .llvm = Builder.AddrSpace.nvptx.generic },
            .{ .zig = .global, .llvm = Builder.AddrSpace.nvptx.global },
            .{ .zig = .constant, .llvm = Builder.AddrSpace.nvptx.constant },
            .{ .zig = .param, .llvm = Builder.AddrSpace.nvptx.param },
            .{ .zig = .shared, .llvm = Builder.AddrSpace.nvptx.shared },
            .{ .zig = .local, .llvm = Builder.AddrSpace.nvptx.local },
        },
        .amdgcn => &.{
            .{ .zig = .generic, .llvm = Builder.AddrSpace.amdgpu.flat, .force_in_data_layout = true },
            .{ .zig = .global, .llvm = Builder.AddrSpace.amdgpu.global, .force_in_data_layout = true },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.region, .size = 32, .abi = 32 },
            .{ .zig = .shared, .llvm = Builder.AddrSpace.amdgpu.local, .size = 32, .abi = 32 },
            .{ .zig = .constant, .llvm = Builder.AddrSpace.amdgpu.constant, .force_in_data_layout = true },
            .{ .zig = .local, .llvm = Builder.AddrSpace.amdgpu.private, .size = 32, .abi = 32 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.constant_32bit, .size = 32, .abi = 32 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.buffer_fat_pointer, .non_integral = true, .size = 160, .abi = 256, .idx = 32 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.buffer_resource, .non_integral = true, .size = 128, .abi = 128 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.buffer_strided_pointer, .non_integral = true, .size = 192, .abi = 256, .idx = 32 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.constant_buffer_0 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.constant_buffer_1 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.constant_buffer_2 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.constant_buffer_3 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.constant_buffer_4 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.constant_buffer_5 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.constant_buffer_6 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.constant_buffer_7 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.constant_buffer_8 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.constant_buffer_9 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.constant_buffer_10 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.constant_buffer_11 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.constant_buffer_12 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.constant_buffer_13 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.constant_buffer_14 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.constant_buffer_15 },
            .{ .zig = null, .llvm = Builder.AddrSpace.amdgpu.streamout_register },
        },
        .avr => &.{
            .{ .zig = .generic, .llvm = Builder.AddrSpace.avr.data, .abi = 8 },
            .{ .zig = .flash, .llvm = Builder.AddrSpace.avr.program, .abi = 8 },
            .{ .zig = .flash1, .llvm = Builder.AddrSpace.avr.program1, .abi = 8 },
            .{ .zig = .flash2, .llvm = Builder.AddrSpace.avr.program2, .abi = 8 },
            .{ .zig = .flash3, .llvm = Builder.AddrSpace.avr.program3, .abi = 8 },
            .{ .zig = .flash4, .llvm = Builder.AddrSpace.avr.program4, .abi = 8 },
            .{ .zig = .flash5, .llvm = Builder.AddrSpace.avr.program5, .abi = 8 },
        },
        .wasm32, .wasm64 => &.{
            .{ .zig = .generic, .llvm = Builder.AddrSpace.wasm.default, .force_in_data_layout = true },
            .{ .zig = null, .llvm = Builder.AddrSpace.wasm.variable, .non_integral = true },
            .{ .zig = .externref, .llvm = Builder.AddrSpace.wasm.externref, .non_integral = true, .size = 8, .abi = 8 },
            .{ .zig = .funcref, .llvm = Builder.AddrSpace.wasm.funcref, .non_integral = true, .size = 8, .abi = 8 },
        },
        .m68k => &.{
            .{ .zig = .generic, .llvm = .default, .abi = 16, .pref = 32 },
        },
        else => &.{
            .{ .zig = .generic, .llvm = .default },
        },
    };
}

/// On some targets, global values that are in the generic address space must be generated into a
/// different address space, and then cast back to the generic address space.
fn llvmDefaultGlobalAddressSpace(target: *const std.Target) Builder.AddrSpace {
    return switch (target.cpu.arch) {
        // On amdgcn, globals must be explicitly allocated and uploaded so that the program can access
        // them.
        .amdgcn => Builder.AddrSpace.amdgpu.global,
        else => .default,
    };
}

/// Return the actual address space that a value should be stored in if its a global address space.
/// When a value is placed in the resulting address space, it needs to be cast back into wanted_address_space.
fn toLlvmGlobalAddressSpace(wanted_address_space: std.lang.AddressSpace, target: *const std.Target) Builder.AddrSpace {
    return switch (wanted_address_space) {
        .generic => llvmDefaultGlobalAddressSpace(target),
        else => |as| toLlvmAddressSpace(as, target),
    };
}

/// We need to insert extra padding if LLVM's isn't enough.
/// However we don't want to ever call LLVMABIAlignmentOfType or
/// LLVMABISizeOfType because these functions will trip assertions
/// when using them for self-referential types. So our strategy is
/// to use non-packed llvm structs but to emit all padding explicitly.
/// We can do this because for all types, Zig ABI alignment >= LLVM ABI
/// alignment.
const struct_layout_version = 2;

// TODO: Restore the non_null field to i1 once
//       https://github.com/llvm/llvm-project/issues/56585/ is fixed
pub const optional_layout_version = 3;

var target_registry_mutex: std.Io.Mutex = .init;

pub fn initializeLLVMTarget(io: Io, arch: std.Target.Cpu.Arch) void {
    // Repeated initialization is safe, as targets which have already been registered will be skipped.
    // It is however the client's responsibility to synchronize registry access.
    target_registry_mutex.lockUncancelable(io);
    defer target_registry_mutex.unlock(io);

    switch (arch) {
        .aarch64, .aarch64_be => {
            bindings.LLVMInitializeAArch64Target();
            bindings.LLVMInitializeAArch64TargetInfo();
            bindings.LLVMInitializeAArch64TargetMC();
            bindings.LLVMInitializeAArch64AsmPrinter();
            bindings.LLVMInitializeAArch64AsmParser();
        },
        .amdgcn => {
            bindings.LLVMInitializeAMDGPUTarget();
            bindings.LLVMInitializeAMDGPUTargetInfo();
            bindings.LLVMInitializeAMDGPUTargetMC();
            bindings.LLVMInitializeAMDGPUAsmPrinter();
            bindings.LLVMInitializeAMDGPUAsmParser();
        },
        .thumb, .thumbeb, .arm, .armeb => {
            bindings.LLVMInitializeARMTarget();
            bindings.LLVMInitializeARMTargetInfo();
            bindings.LLVMInitializeARMTargetMC();
            bindings.LLVMInitializeARMAsmPrinter();
            bindings.LLVMInitializeARMAsmParser();
        },
        .avr => {
            bindings.LLVMInitializeAVRTarget();
            bindings.LLVMInitializeAVRTargetInfo();
            bindings.LLVMInitializeAVRTargetMC();
            bindings.LLVMInitializeAVRAsmPrinter();
            bindings.LLVMInitializeAVRAsmParser();
        },
        .bpfel, .bpfeb => {
            bindings.LLVMInitializeBPFTarget();
            bindings.LLVMInitializeBPFTargetInfo();
            bindings.LLVMInitializeBPFTargetMC();
            bindings.LLVMInitializeBPFAsmPrinter();
            bindings.LLVMInitializeBPFAsmParser();
        },
        .hexagon => {
            bindings.LLVMInitializeHexagonTarget();
            bindings.LLVMInitializeHexagonTargetInfo();
            bindings.LLVMInitializeHexagonTargetMC();
            bindings.LLVMInitializeHexagonAsmPrinter();
            bindings.LLVMInitializeHexagonAsmParser();
        },
        .lanai => {
            bindings.LLVMInitializeLanaiTarget();
            bindings.LLVMInitializeLanaiTargetInfo();
            bindings.LLVMInitializeLanaiTargetMC();
            bindings.LLVMInitializeLanaiAsmPrinter();
            bindings.LLVMInitializeLanaiAsmParser();
        },
        .mips, .mipsel, .mips64, .mips64el => {
            bindings.LLVMInitializeMipsTarget();
            bindings.LLVMInitializeMipsTargetInfo();
            bindings.LLVMInitializeMipsTargetMC();
            bindings.LLVMInitializeMipsAsmPrinter();
            bindings.LLVMInitializeMipsAsmParser();
        },
        .msp430 => {
            bindings.LLVMInitializeMSP430Target();
            bindings.LLVMInitializeMSP430TargetInfo();
            bindings.LLVMInitializeMSP430TargetMC();
            bindings.LLVMInitializeMSP430AsmPrinter();
            bindings.LLVMInitializeMSP430AsmParser();
        },
        .nvptx, .nvptx64 => {
            bindings.LLVMInitializeNVPTXTarget();
            bindings.LLVMInitializeNVPTXTargetInfo();
            bindings.LLVMInitializeNVPTXTargetMC();
            bindings.LLVMInitializeNVPTXAsmPrinter();
            // There is no LLVMInitializeNVPTXAsmParser function available.
        },
        .powerpc, .powerpcle, .powerpc64, .powerpc64le => {
            bindings.LLVMInitializePowerPCTarget();
            bindings.LLVMInitializePowerPCTargetInfo();
            bindings.LLVMInitializePowerPCTargetMC();
            bindings.LLVMInitializePowerPCAsmPrinter();
            bindings.LLVMInitializePowerPCAsmParser();
        },
        .riscv32, .riscv32be, .riscv64, .riscv64be => {
            bindings.LLVMInitializeRISCVTarget();
            bindings.LLVMInitializeRISCVTargetInfo();
            bindings.LLVMInitializeRISCVTargetMC();
            bindings.LLVMInitializeRISCVAsmPrinter();
            bindings.LLVMInitializeRISCVAsmParser();
        },
        .sparc, .sparc64 => {
            bindings.LLVMInitializeSparcTarget();
            bindings.LLVMInitializeSparcTargetInfo();
            bindings.LLVMInitializeSparcTargetMC();
            bindings.LLVMInitializeSparcAsmPrinter();
            bindings.LLVMInitializeSparcAsmParser();
        },
        .s390x => {
            bindings.LLVMInitializeSystemZTarget();
            bindings.LLVMInitializeSystemZTargetInfo();
            bindings.LLVMInitializeSystemZTargetMC();
            bindings.LLVMInitializeSystemZAsmPrinter();
            bindings.LLVMInitializeSystemZAsmParser();
        },
        .wasm32, .wasm64 => {
            bindings.LLVMInitializeWebAssemblyTarget();
            bindings.LLVMInitializeWebAssemblyTargetInfo();
            bindings.LLVMInitializeWebAssemblyTargetMC();
            bindings.LLVMInitializeWebAssemblyAsmPrinter();
            bindings.LLVMInitializeWebAssemblyAsmParser();
        },
        .x86, .x86_64 => {
            bindings.LLVMInitializeX86Target();
            bindings.LLVMInitializeX86TargetInfo();
            bindings.LLVMInitializeX86TargetMC();
            bindings.LLVMInitializeX86AsmPrinter();
            bindings.LLVMInitializeX86AsmParser();
        },
        .xtensa => {
            if (build_options.llvm_has_xtensa) {
                bindings.LLVMInitializeXtensaTarget();
                bindings.LLVMInitializeXtensaTargetInfo();
                bindings.LLVMInitializeXtensaTargetMC();
                bindings.LLVMInitializeXtensaAsmPrinter();
                bindings.LLVMInitializeXtensaAsmParser();
            }
        },
        .xcore => {
            bindings.LLVMInitializeXCoreTarget();
            bindings.LLVMInitializeXCoreTargetInfo();
            bindings.LLVMInitializeXCoreTargetMC();
            bindings.LLVMInitializeXCoreAsmPrinter();
            // There is no LLVMInitializeXCoreAsmParser function.
        },
        .m68k => {
            if (build_options.llvm_has_m68k) {
                bindings.LLVMInitializeM68kTarget();
                bindings.LLVMInitializeM68kTargetInfo();
                bindings.LLVMInitializeM68kTargetMC();
                bindings.LLVMInitializeM68kAsmPrinter();
                bindings.LLVMInitializeM68kAsmParser();
            }
        },
        .csky => {
            if (build_options.llvm_has_csky) {
                bindings.LLVMInitializeCSKYTarget();
                bindings.LLVMInitializeCSKYTargetInfo();
                bindings.LLVMInitializeCSKYTargetMC();
                // There is no LLVMInitializeCSKYAsmPrinter function.
                bindings.LLVMInitializeCSKYAsmParser();
            }
        },
        .ve => {
            bindings.LLVMInitializeVETarget();
            bindings.LLVMInitializeVETargetInfo();
            bindings.LLVMInitializeVETargetMC();
            bindings.LLVMInitializeVEAsmPrinter();
            bindings.LLVMInitializeVEAsmParser();
        },
        .arc => {
            if (build_options.llvm_has_arc) {
                bindings.LLVMInitializeARCTarget();
                bindings.LLVMInitializeARCTargetInfo();
                bindings.LLVMInitializeARCTargetMC();
                bindings.LLVMInitializeARCAsmPrinter();
                // There is no LLVMInitializeARCAsmParser function.
            }
        },
        .loongarch32, .loongarch64 => {
            bindings.LLVMInitializeLoongArchTarget();
            bindings.LLVMInitializeLoongArchTargetInfo();
            bindings.LLVMInitializeLoongArchTargetMC();
            bindings.LLVMInitializeLoongArchAsmPrinter();
            bindings.LLVMInitializeLoongArchAsmParser();
        },
        .spirv32,
        .spirv64,
        => {
            bindings.LLVMInitializeSPIRVTarget();
            bindings.LLVMInitializeSPIRVTargetInfo();
            bindings.LLVMInitializeSPIRVTargetMC();
            bindings.LLVMInitializeSPIRVAsmPrinter();
        },

        // LLVM does does not have a backend for these.
        .alpha,
        .arceb,
        .ez80,
        .hppa,
        .hppa64,
        .kalimba,
        .kvx,
        .m88k,
        .microblaze,
        .microblazeel,
        .or1k,
        .propeller,
        .sh,
        .sheb,
        .spork8,
        .x86_16,
        .xtensaeb,
        => unreachable,
    }
}
