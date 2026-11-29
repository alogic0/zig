//! Find installed x86-64 GNU development files without invoking a host compiler.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Installation = std.zig.LibCInstallation;

pub fn detect(arena: Allocator, io: Io, root: []const u8, linking: bool) Installation.FindError!Installation {
    const includes = try std.fs.path.join(arena, &.{ root, "usr/include" });
    if (!try has(arena, io, includes, "stdio.h")) return error.LibCStdLibHeaderNotFound;
    const multiarch = try std.fs.path.join(arena, &.{ includes, "x86_64-linux-gnu" });
    const sys_includes = if (try has(arena, io, multiarch, "sys/types.h")) multiarch else includes;
    if (!try has(arena, io, sys_includes, "sys/types.h")) return error.LibCStdLibHeaderNotFound;
    var result: Installation = .{ .include_dir = includes, .sys_include_dir = sys_includes };
    if (!linking) return result;

    for ([_][]const u8{ "usr/lib/x86_64-linux-gnu", "usr/lib64", "usr/lib" }) |sub| {
        const dir = try std.fs.path.join(arena, &.{ root, sub });
        if (try has(arena, io, dir, "crt1.o") and try has(arena, io, dir, "libc.so")) {
            result.crt_dir = dir;
            break;
        }
    }
    const crt_dir = result.crt_dir orelse return error.LibCRuntimeNotFound;
    if (try has(arena, io, crt_dir, "crtbegin.o")) {
        result.cc_dir = crt_dir;
        return result;
    }

    var best: [3]u32 = @splat(0);
    for ([_][]const u8{ "x86_64-linux-gnu", "x86_64-pc-linux-gnu", "x86_64-redhat-linux" }) |triple| {
        const path = try std.fs.path.join(arena, &.{ root, "usr/lib/gcc", triple });
        var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return error.FileSystem,
        };
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch return error.FileSystem) |entry| {
            const version = gccVersion(entry.name) orelse continue;
            if (result.cc_dir != null and std.mem.order(u32, &version, &best) != .gt) continue;
            const candidate = try std.fs.path.join(arena, &.{ path, entry.name });
            if (!try has(arena, io, candidate, "crtbegin.o")) continue;
            result.cc_dir = candidate;
            best = version;
        }
    }
    if (result.cc_dir == null) return error.LibCRuntimeNotFound;
    return result;
}

fn gccVersion(name: []const u8) ?[3]u32 {
    var parts = std.mem.splitScalar(u8, name, '.');
    var result: [3]u32 = @splat(0);
    for (&result) |*component| {
        const part = parts.next() orelse break;
        component.* = std.fmt.parseInt(u32, part, 10) catch return null;
    }
    if (parts.next() != null) return null;
    return result;
}

fn has(arena: Allocator, io: Io, dir: []const u8, name: []const u8) Installation.FindError!bool {
    const path = try std.fs.path.join(arena, &.{ dir, name });
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return error.FileSystem,
    };
    return stat.kind == .file;
}
