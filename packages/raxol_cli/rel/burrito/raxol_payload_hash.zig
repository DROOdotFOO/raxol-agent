//! The file hash the payload manifest records and the wrapper checks:
//! XXH3-64 over the whole file. Shared by the build-time tool
//! (payload_hash.zig) and the wrapper (raxol_payload.zig), so the manifest is
//! written by the code that checks it.
//!
//! Not a cryptographic hash, on purpose. The check guards against a payload
//! that is stale, partly deleted or changed by accident; whoever can write the
//! unpack directory can write the user's shell profile too. XXH3 costs next to
//! nothing on every target, where SHA-256 in Zig's portable code added about
//! 0.45 s to each start on Linux arm64, whose baseline CPU has no SHA
//! instructions.
const std = @import("std");
const Io = std.Io;
const XxHash3 = std.hash.XxHash3;

pub const Result = struct {
    hash: u64,
    size: u64,
};

/// XXH3-64 (seed 0) and size of `file`, read through `buffer`.
pub fn hashFile(io: Io, file: Io.File, buffer: []u8) !Result {
    const size = try file.length(io);
    var hasher = XxHash3.init(0);
    var offset: u64 = 0;

    while (offset < size) {
        const read = try file.readPositionalAll(io, buffer, offset);
        if (read == 0) return error.FileShrank;
        hasher.update(buffer[0..read]);
        offset += read;
    }

    return .{ .hash = hasher.final(), .size = size };
}
