//! An optional runtime built by this installed driver for one resolved GNU C
//! link configuration. The ordinary runtime compilation handles every miss.
const std = @import("std");
const Compilation = @import("Compilation.zig");
const Cache = std.Build.Cache;
const Sha256 = [32]u8;
const Allocator = std.mem.Allocator;

const Source = struct {
    index: Cache.Manifest.InputPath.Index,
    digest: Cache.BinDigest,
};

pub fn load(sub: *Compilation, key: Cache.HexDigest, arena: Allocator) !?Compilation.CrtFile {
    const io = sub.io;
    const lib = sub.dirs.zig_lib;
    const base = "prebuilt/compiler_rt/" ++ key ++ "/";
    const index_path: []const u8 = base ++ "inputs";
    const archive_path: []const u8 = base ++ "libcompiler_rt.a";
    const raw = lib.handle.readFileAlloc(io, index_path, arena, .limited(1024 * 1024)) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |e| return e,
    };
    const driver = sub.self_exe_path orelse return null;
    var lines = std.mem.tokenizeScalar(u8, raw, '\n');
    if (!std.mem.eql(u8, lines.next() orelse return null, "zig-c-compiler-rt-v1")) return null;
    if (!std.mem.eql(u8, lines.next() orelse return null, &key)) return null;
    const driver_sha = parseDigest(Sha256, lines.next() orelse return null) orelse return null;
    const archive_sha = parseDigest(Sha256, lines.next() orelse return null) orelse return null;
    const builtin_hash = sub.root_mod.getBuiltinOptions(sub.config).hash();
    if (!std.mem.eql(u8, lines.next() orelse return null, &Cache.binToHex(builtin_hash))) return null;

    // A separate cache entry keeps this optional artifact independent of
    // Zig's source-built runtime, including after an interrupted installation.
    var man = sub.cache_parent.obtain();
    defer man.deinit();
    man.hash.addBytes("packaged-gnu-compiler-rt-v1");
    man.hash.addBytes(&key);
    man.hash.addBytes(raw);
    const driver_input: Cache.Path = .initCwd(driver);
    const archive_input: Cache.Path = .{ .root_dir = lib, .sub_path = archive_path };
    _ = try man.addInputPath(.{ .root_dir = lib, .sub_path = index_path }, .{});
    _ = try man.addInputPath(driver_input, .{ .metadata_only = true });
    _ = try man.addInputPath(archive_input, .{});
    var sources: std.ArrayList(Source) = .empty;
    var have_root = false;
    var complete = false;
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, "end")) {
            complete = lines.next() == null;
            break;
        }
        if (line.len <= Cache.hex_digest_len + 1 or line[Cache.hex_digest_len] != ' ') return null;
        const digest = parseDigest(Cache.BinDigest, line[0..Cache.hex_digest_len]) orelse return null;
        const path = line[Cache.hex_digest_len + 1 ..];
        if (std.mem.findAny(u8, path, "\x00\r\\") != null) return null;
        var components = std.mem.splitScalar(u8, path, '/');
        while (components.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return null;
        }
        have_root = have_root or std.mem.eql(u8, path, "compiler_rt.zig");
        const index = try man.addInputPath(.{ .root_dir = lib, .sub_path = path }, .{});
        try sources.append(arena, .{ .index = index, .digest = digest });
    }
    if (!complete or !have_root) return null;

    var diag: Cache.Manifest.CheckDiagnostic = undefined;
    const result = try man.checkProgressless(&diag);
    if (result != .hit) {
        for (sources.items) |source| {
            const file = source.index.offset(&man).getConst(man.contents.items);
            if (!std.mem.eql(u8, &source.digest, &file.digest)) return null;
        }
        if (!try shaMatches(driver_input, io, driver_sha) or !try shaMatches(archive_input, io, archive_sha))
            return null;
        _ = man.missDigest();
        try man.finalize();
    } else {
        _ = man.hitDigest();
    }

    const path = try sub.gpa.dupe(u8, archive_path);
    errdefer sub.gpa.free(path);
    if (sub.parent_whole_cache) |parent| {
        try parent.mutex.lock(io);
        defer parent.mutex.unlock(io);
        try parent.manifest.addDiscoveredManifest(&man, parent.prefix_map);
    }
    return .{ .lock = man.toOwnedLock(), .full_object_path = .{ .root_dir = lib, .sub_path = path } };
}

fn parseDigest(comptime T: type, text: []const u8) ?T {
    var result: T = undefined;
    if (text.len != result.len * 2) return null;
    _ = std.fmt.hexToBytes(&result, text) catch return null;
    return result;
}

fn shaMatches(path: Cache.Path, io: std.Io, expected: Sha256) !bool {
    const file = try path.root_dir.handle.openFile(io, path.sub_path, .{});
    defer file.close(io);
    const actual = try @import("zllvm_file_digest.zig").digest(file, io);
    return std.mem.eql(u8, &expected, &actual);
}
