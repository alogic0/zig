const std = @import("std");
const linux = std.os.linux;

const Address = extern struct {
    family: u16 = linux.AF.ALG,
    kind: [14]u8 = @splat(0),
    features: u32 = 0,
    mask: u32 = 0,
    name: [64]u8 = @splat(0),
};

/// Return null if the running kernel or sandbox cannot hash this input.
fn linuxDigest(file: std.Io.File, io: std.Io) !?[32]u8 {
    if (@import("builtin").os.tag != .linux) return null;
    const socket = linux.socket(linux.AF.ALG, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(socket) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(socket);
    defer _ = linux.close(fd);
    var address: Address = .{};
    @memcpy(address.kind[0..4], "hash");
    @memcpy(address.name[0..6], "sha256");
    if (linux.errno(linux.bind(fd, @ptrCast(&address), @sizeOf(Address))) != .SUCCESS) return null;
    const accept = linux.accept4(fd, null, null, linux.SOCK.CLOEXEC);
    if (linux.errno(accept) != .SUCCESS) return null;
    const op: linux.fd_t = @intCast(accept);
    defer _ = linux.close(op);
    var reader = file.reader(io, &.{});
    var block: [32768]u8 = undefined;
    while (true) {
        const len = try reader.interface.readSliceShort(&block);
        var used: usize = 0;
        while (used < len) {
            const wrote = linux.sendto(op, block[used..].ptr, len - used, linux.MSG.MORE | linux.MSG.NOSIGNAL, null, 0);
            switch (linux.errno(wrote)) {
                .INTR => continue,
                .SUCCESS => if (wrote == 0 or wrote > len - used) return null,
                else => return null,
            }
            used += wrote;
        }
        if (len < block.len) break;
    }
    var hash: [32]u8 = undefined;
    while (true) {
        const received = linux.read(op, &hash, hash.len);
        switch (linux.errno(received)) {
            .INTR => continue,
            .SUCCESS => return if (received == hash.len) hash else null,
            else => return null,
        }
    }
}

/// Hash the actual executable on each invocation. A fresh positional reader
/// restarts at byte zero when the kernel API is unavailable or interrupted.
pub fn digest(file: std.Io.File, io: std.Io) ![32]u8 {
    if (try linuxDigest(file, io)) |sum| return sum;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    var reader = file.reader(io, &.{});
    var buffer: [32768]u8 = undefined;
    while (true) {
        const count = try reader.interface.readSliceShort(&buffer);
        hash.update(buffer[0..count]);
        if (count != buffer.len) return hash.finalResult();
    }
}
