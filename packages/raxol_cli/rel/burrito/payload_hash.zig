//! Build-time helper for `rel/burrito_payload_manifest.exs`, run with
//! `zig run`: reads the file named by its one argument, one path per line,
//! and prints `<xxh3-64, 16 hex> <size>` per path, in the same order.
const std = @import("std");
const Io = std.Io;
const payload_hash = @import("raxol_payload_hash.zig");

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len != 2) return error.Usage;

    var list_buffer: [64 * 1024]u8 = undefined;
    const list = try Io.Dir.cwd().openFile(io, args[1], .{});
    defer list.close(io);
    var paths = list.reader(io, &list_buffer);

    var out_buffer: [64 * 1024]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &out_buffer);
    var file_buffer: [256 * 1024]u8 = undefined;

    while (try paths.interface.takeDelimiter('\n')) |path| {
        if (path.len == 0) continue;
        const file = try Io.Dir.cwd().openFile(io, path, .{});
        defer file.close(io);
        const result = try payload_hash.hashFile(io, file, &file_buffer);
        try stdout.interface.print("{x:0>16} {d}\n", .{ result.hash, result.size });
    }

    try stdout.interface.flush();
}
