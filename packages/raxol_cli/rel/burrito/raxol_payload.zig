//! What the `raxol` binary checks before it runs an unpacked payload.
//!
//! Burrito unpacks the payload once, into a directory named for the release,
//! ERTS and app versions, and runs whatever it finds there from then on. So a
//! rebuilt binary with the same version ran the payload an earlier build had
//! unpacked, and a payload changed after unpacking ran as found.
//!
//! The build (`rel/burrito_payload_manifest.exs`) records every payload file's
//! XXH3-64 and size in `raxol_payload_manifest.txt` (raxol_payload_hash.zig),
//! and the manifest's SHA-256 in `raxol_payload_digest.txt`; both are embedded
//! here. The wrapper names the unpack directory after that digest, so each
//! build unpacks its own payload, and checks the unpacked files against the
//! manifest before every start (`mix.exs`, the Burrito patches). The check
//! spreads the files over a few threads: opening some 3,900 files one after
//! another is most of its cost.
const std = @import("std");
const Io = std.Io;
const payload_hash = @import("raxol_payload_hash.zig");

/// One line per payload file: `<xxh3-64, 16 hex> <size> <path relative to the release>`.
pub const MANIFEST = @embedFile("raxol_payload_manifest.txt");

/// SHA-256 of MANIFEST, 64 lowercase hex digits.
pub const DIGEST = std.mem.trim(u8, @embedFile("raxol_payload_digest.txt"), " \r\n");

/// The part of DIGEST in the unpack directory's name.
pub const DIR_TAG = DIGEST[0..16];

const max_threads = 8;

pub const Mismatch = struct {
    path: []const u8,
    reason: []const u8,
};

const Entry = struct {
    hash: u64,
    size: u64,
    path: []const u8,
};

const Shared = struct {
    io: Io,
    install_dir: []const u8,
    entries: []const Entry,
    reasons: []?[]const u8,
    next: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(bool) = .init(false),
};

/// The first payload file under `install_dir` (in manifest order) that is
/// missing or differs from the manifest, or null when every one matches.
/// Files the manifest does not list (Burrito's `_metadata.json`, anything
/// added later) are not checked.
pub fn verify(io: Io, arena: std.mem.Allocator, install_dir: []const u8) !?Mismatch {
    const entries = try parseManifest(arena);
    const reasons = try arena.alloc(?[]const u8, entries.len);
    @memset(reasons, null);

    var shared: Shared = .{ .io = io, .install_dir = install_dir, .entries = entries, .reasons = reasons };

    const cpus = std.Thread.getCpuCount() catch 1;
    const count = @max(1, @min(max_threads, cpus));
    var threads: [max_threads]std.Thread = undefined;
    var spawned: usize = 0;
    while (spawned < count - 1) : (spawned += 1) {
        threads[spawned] = std.Thread.spawn(.{}, work, .{&shared}) catch break;
    }
    work(&shared);
    for (threads[0..spawned]) |thread| thread.join();

    if (!shared.failed.load(.acquire)) return null;
    for (reasons, entries) |reason, entry| {
        if (reason) |why| return .{ .path = entry.path, .reason = why };
    }
    return null;
}

fn parseManifest(arena: std.mem.Allocator) ![]Entry {
    var entries: std.ArrayList(Entry) = .empty;
    var lines = std.mem.splitScalar(u8, MANIFEST, '\n');

    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, ' ');
        const hash_text = fields.next() orelse return error.BadPayloadManifest;
        const size_text = fields.next() orelse return error.BadPayloadManifest;
        const path = fields.rest();
        if (path.len == 0) return error.BadPayloadManifest;
        try entries.append(arena, .{
            .hash = std.fmt.parseInt(u64, hash_text, 16) catch return error.BadPayloadManifest,
            .size = std.fmt.parseInt(u64, size_text, 10) catch return error.BadPayloadManifest,
            .path = path,
        });
    }

    return entries.items;
}

fn work(shared: *Shared) void {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var file_buffer: [256 * 1024]u8 = undefined;

    while (true) {
        const index = shared.next.fetchAdd(1, .monotonic);
        if (index >= shared.entries.len) return;
        if (check(shared, shared.entries[index], &path_buffer, &file_buffer)) |reason| {
            shared.reasons[index] = reason;
            shared.failed.store(true, .release);
        }
    }
}

/// Null when the file matches its entry, otherwise why it does not.
fn check(shared: *Shared, entry: Entry, path_buffer: []u8, file_buffer: []u8) ?[]const u8 {
    const io = shared.io;
    const path = std.fmt.bufPrint(path_buffer, "{s}/{s}", .{ shared.install_dir, entry.path }) catch
        return "path too long";
    const file = Io.Dir.cwd().openFile(io, path, .{}) catch return "missing";
    defer file.close(io);

    const size = file.length(io) catch return "unreadable";
    if (size != entry.size) return "changed size";

    const result = payload_hash.hashFile(io, file, file_buffer) catch return "unreadable";
    if (result.size != entry.size) return "changed size";
    if (result.hash != entry.hash) return "changed content";
    return null;
}
