//! Produce the relocatable dependency index for an installed compiler_rt.
//! Arguments are the exact SDK driver, its native global-cache/h manifest,
//! and the resulting global-cache/o/<digest>/libcompiler_rt.a.
const std = @import("std");
const Cache = std.Build.Cache;
const File = Cache.Manifest.File;

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 4) return error.ExpectedDriverManifestAndArchive;
    const driver_path = args[1];
    const manifest_path = args[2];
    const archive_path = args[3];
    if (!std.mem.eql(u8, std.fs.path.basename(archive_path), "libcompiler_rt.a")) return error.ExpectedCompilerRt;
    const cwd = std.Io.Dir.cwd();
    const raw = try cwd.readFileAlloc(init.io, manifest_path, a, .limited(1024 * 1024));
    const key = std.fs.path.basename(manifest_path);
    var input_digest: Cache.BinDigest = undefined;
    if (key.len != Cache.hex_digest_len or raw.len <= 1 or raw[raw.len - 1] != 0) return error.InvalidManifest;
    _ = try std.fmt.hexToBytes(&input_digest, key);

    // The source-built artifact's directory is the hash of the input key
    // followed by each discovered file digest in native manifest order.
    var object_hasher = Cache.hasher_init;
    object_hasher.update(&input_digest);
    var source_list: std.Io.Writer.Allocating = .init(a);
    var builtin_id: ?[]const u8 = null;
    var have_root = false;
    var pos: usize = 0;
    while (pos < raw.len - 1) {
        const off: File.Offset = @fromBackingInt(@intCast(pos));
        const record = try off.getFallibleConst(raw);
        const path = try off.pathFallible(raw);
        pos += File.sizeOf(path.len);
        if (record.flags.is_directory or record.flags.metadata_only) return error.ExpectedContentDependency;
        object_hasher.update(&record.digest);
        switch (record.flags.prefix) {
            1 => {
                if (std.mem.findAny(u8, path, "\r\n") != null) return error.InvalidLibraryPath;
                have_root = have_root or std.mem.eql(u8, path, "compiler_rt.zig");
                try source_list.writer.print("{s} {s}\n", .{ Cache.binToHex(record.digest), path });
            },
            2, 3 => {
                if (builtin_id != null or path.len != 2 + Cache.hex_digest_len + "/builtin.zig".len or
                    !std.mem.startsWith(u8, path, "b/") or !std.mem.endsWith(u8, path, "/builtin.zig"))
                    return error.UnexpectedGeneratedDependency;
                builtin_id = path[2 .. 2 + Cache.hex_digest_len];
            },
            else => return error.NonRelocatableDependency,
        }
    }
    if (pos != raw.len - 1 or !have_root or builtin_id == null) return error.IncompleteManifest;
    var object_digest: Cache.BinDigest = undefined;
    object_hasher.final(&object_digest);
    const parent = std.fs.path.dirname(archive_path) orelse return error.ExpectedArchiveDigest;
    if (!std.mem.eql(u8, std.fs.path.basename(parent), &Cache.binToHex(object_digest))) return error.WrongArtifact;

    const driver_sha = try fileSha(init.io, driver_path);
    const archive_sha = try fileSha(init.io, archive_path);
    var buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buf);
    try stdout.interface.print("zig-c-compiler-rt-v1\n{s}\n{s}\n{s}\n{s}", .{
        std.fmt.bytesToHex(driver_sha, .lower), std.fmt.bytesToHex(archive_sha, .lower),
        builtin_id.?,                           source_list.written(),
    });
    try stdout.interface.flush();
}

fn fileSha(io: std.Io, path: []const u8) ![32]u8 {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    var reader = file.reader(io, &.{});
    var buf: [32768]u8 = undefined;
    while (true) {
        const len = try reader.interface.readSliceShort(&buf);
        hasher.update(buf[0..len]);
        if (len != buf.len) return hasher.finalResult();
    }
}
