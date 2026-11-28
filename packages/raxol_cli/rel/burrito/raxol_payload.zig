//! What the `raxol` binary checks before it runs an unpacked payload.
//!
//! Burrito unpacks the payload once, into a directory named for the release,
//! ERTS and app versions, and runs whatever it finds there from then on. So a
//! rebuilt binary with the same version ran the payload an earlier build had
//! unpacked, and a payload changed after unpacking ran as found.
//!
//! The build (`rel/burrito_payload_manifest.exs`) records every payload file's
//! SHA-256 and size in `raxol_payload_manifest.txt`, and the manifest's own
//! SHA-256 in `raxol_payload_digest.txt`; both are embedded here. The wrapper
//! names the unpack directory after that digest, so each build unpacks its own
//! payload, and checks the unpacked files against the manifest before every
//! start (`mix.exs`, the Burrito patches).
const std = @import("std");
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

/// One line per payload file: `<sha256 hex> <size> <path relative to the release>`.
pub const MANIFEST = @embedFile("raxol_payload_manifest.txt");

/// SHA-256 of MANIFEST, 64 lowercase hex digits.
pub const DIGEST = std.mem.trim(u8, @embedFile("raxol_payload_digest.txt"), " \r\n");

/// The part of DIGEST in the unpack directory's name.
pub const DIR_TAG = DIGEST[0..16];

pub const Mismatch = struct {
    path: []const u8,
    reason: []const u8,
};

/// The first payload file under `install_dir` that is missing or differs from
/// the manifest, or null when every one matches. Files the manifest does not
/// list (Burrito's `_metadata.json`, anything added later) are not checked.
pub fn verify(io: Io, arena: std.mem.Allocator, install_dir: []const u8) !?Mismatch {
    var buffer: [256 * 1024]u8 = undefined;
    var lines = std.mem.splitScalar(u8, MANIFEST, '\n');

    while (lines.next()) |line| {
        if (line.len == 0) continue;

        var fields = std.mem.splitScalar(u8, line, ' ');
        const expected_hex = fields.next() orelse return error.BadPayloadManifest;
        const size_text = fields.next() orelse return error.BadPayloadManifest;
        const relative = fields.rest();
        if (expected_hex.len != 64 or relative.len == 0) return error.BadPayloadManifest;
        const expected_size = std.fmt.parseInt(u64, size_text, 10) catch return error.BadPayloadManifest;

        const path = try std.fs.path.join(arena, &.{ install_dir, relative });
        const file = Io.Dir.cwd().openFile(io, path, .{}) catch
            return .{ .path = relative, .reason = "missing" };
        defer file.close(io);

        const size = file.length(io) catch return .{ .path = relative, .reason = "unreadable" };
        if (size != expected_size) return .{ .path = relative, .reason = "changed size" };

        var hasher = Sha256.init(.{});
        var offset: u64 = 0;
        while (offset < size) {
            const read = file.readPositionalAll(io, &buffer, offset) catch
                return .{ .path = relative, .reason = "unreadable" };
            if (read == 0) return .{ .path = relative, .reason = "changed size" };
            hasher.update(buffer[0..read]);
            offset += read;
        }

        var digest: [Sha256.digest_length]u8 = undefined;
        hasher.final(&digest);
        const actual_hex = std.fmt.bytesToHex(digest, .lower);
        if (!std.mem.eql(u8, &actual_hex, expected_hex)) {
            return .{ .path = relative, .reason = "changed content" };
        }
    }

    return null;
}
