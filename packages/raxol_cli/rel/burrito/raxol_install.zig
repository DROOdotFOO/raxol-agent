//! How the `raxol` binary unpacks its payload, checks it and cleans up, so
//! that starts can overlap.
//!
//! Burrito took no lock: two first starts both unpacked into the same folder,
//! and a start could run a half-written folder, or rewrite files a running VM
//! was loading (on macOS that wedges the VM for good). Here:
//!
//! - Every start of this release takes `<base>/<release>.lock` exclusively
//!   while it checks, unpacks and cleans up, and lets it go before the VM
//!   starts. A start that finds another one unpacking waits for it, then finds
//!   a complete folder and only checks it. While it unpacks, a start also holds
//!   `<base>/<release>.unpack.lock`, so a waiting start can tell an unpack
//!   (worth a line on stderr) from another start's quick check (not). One lock file serves every folder
//!   of the release: the cleanup removes folders of other builds and must
//!   exclude their starts too, and a lock file cannot be deleted safely while
//!   another start may be waiting on it.
//! - The payload is unpacked into `<folder>.unpacking`, checked there, and
//!   renamed into place, so no start runs a half-written folder and no running
//!   VM has its files rewritten.
//! - While its VM runs, each start holds `<folder>/.raxol_in_use` shared. The
//!   cleanup removes a folder only if it can take that lock exclusively without
//!   waiting; a folder in use is left for a later start. A folder that does not
//!   match its manifest but is in use is renamed aside, not deleted.
const std = @import("std");
const Io = std.Io;
const install = @import("install.zig");
const raxol_payload = @import("raxol_payload.zig");

const in_use_name = ".raxol_in_use";

/// Makes `install_dir` hold this binary's payload, removes the folders of
/// older versions and of other builds of this version that no VM is running
/// from, and returns this folder's in-use lock file, locked shared. Keep it
/// open until the VM exits. Exits the process when the payload this binary
/// carries does not match its own manifest.
///
/// `unpack(io, arena, dir, metadata_path)` writes the payload into `dir`.
pub fn prepare(
    io: Io,
    arena: std.mem.Allocator,
    base_dir: []const u8,
    install_dir: []const u8,
    release_name: []const u8,
    app_version: []const u8,
    force_install: bool,
    unpack: anytype,
) !Io.File {
    const lock_file = try openLockFile(io, arena, base_dir, try std.fmt.allocPrint(arena, "{s}.lock", .{release_name}));
    defer lock_file.close(io);
    const unpack_lock = try openLockFile(io, arena, base_dir, try std.fmt.allocPrint(arena, "{s}.unpack.lock", .{release_name}));
    defer unpack_lock.close(io);
    try takeReleaseLock(io, lock_file, unpack_lock);

    if (force_install or !try isInstalled(io, arena, install_dir)) {
        say(io, "raxol: unpacking {s} for its first start (a few seconds)", .{app_version});
        try installFresh(io, arena, install_dir, unpack_lock, unpack);
    } else if (try raxol_payload.verify(io, arena, install_dir)) |mismatch| {
        say(io, "raxol: {s} does not match this binary ({s}: {s}); unpacking it again", .{ install_dir, mismatch.path, mismatch.reason });
        try installFresh(io, arena, install_dir, unpack_lock, unpack);
    }

    // No other start can hold this exclusively: it would need the release lock.
    const in_use = try openLockFile(io, arena, install_dir, in_use_name);
    errdefer in_use.close(io);
    try in_use.lock(io, .shared);

    cleanOthers(io, arena, base_dir, install_dir) catch |err| {
        say(io, "raxol: could not clean up older unpacked payloads: {t}", .{err});
    };
    return in_use;
}

/// Takes the release lock, saying once on stderr that it waits when, and only
/// when, the start holding it is unpacking. A start that holds it only to check
/// its folder lets it go within milliseconds, so this start waits quietly.
fn takeReleaseLock(io: Io, lock_file: Io.File, unpack_lock: Io.File) !void {
    var said = false;
    while (!try lock_file.tryLock(io, .exclusive)) {
        if (!said and !try unpack_lock.tryLock(io, .shared)) {
            say(io, "raxol: waiting for another raxol start to finish unpacking", .{});
            said = true;
        } else if (!said) {
            unpack_lock.unlock(io);
        }
        try io.sleep(.fromMilliseconds(50), .awake);
    }
}

/// One line on stderr. Burrito's logger writes positionally, so with stderr
/// redirected to a file each line overwrote the one before; this appends.
fn say(io: Io, comptime message: []const u8, args: anytype) void {
    var buffer: [512]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(io, &buffer);
    stderr.interface.print(message ++ "\n", args) catch {};
    stderr.interface.flush() catch {};
}

fn openLockFile(io: Io, arena: std.mem.Allocator, dir: []const u8, name: []const u8) !Io.File {
    const path = try std.fs.path.join(arena, &.{ dir, name });
    return Io.Dir.cwd().createFile(io, path, .{ .truncate = false });
}

fn isInstalled(io: Io, arena: std.mem.Allocator, dir: []const u8) !bool {
    const metadata_path = try std.fs.path.join(arena, &.{ dir, "_metadata.json" });
    Io.Dir.cwd().access(io, metadata_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

/// Unpacks into a sibling folder, checks it, and renames it to `install_dir`.
fn installFresh(io: Io, arena: std.mem.Allocator, install_dir: []const u8, unpack_lock: Io.File, unpack: anytype) !void {
    const cwd = Io.Dir.cwd();
    const staging = try std.fmt.allocPrint(arena, "{s}.unpacking", .{install_dir});

    // Free: only a start holding the release lock takes it exclusively.
    try unpack_lock.lock(io, .exclusive);
    defer unpack_lock.unlock(io);

    // Left by a start that died while unpacking; the release lock is ours.
    try cwd.deleteTree(io, staging);
    try cwd.createDirPath(io, staging);
    try unpack(io, arena, staging, try std.fs.path.join(arena, &.{ staging, "_metadata.json" }));

    if (try raxol_payload.verify(io, arena, staging)) |mismatch| {
        cwd.deleteTree(io, staging) catch {};
        say(io, "raxol: the payload this binary carries does not match its manifest ({s}: {s}); not starting", .{ mismatch.path, mismatch.reason });
        std.process.exit(1);
    }

    try moveAside(io, arena, install_dir);
    try cwd.rename(staging, cwd, install_dir, io);
}

/// Deletes `dir` if no VM runs from it, otherwise renames it to a free
/// `<dir>.replaced-<n>` that a later cleanup removes. Nothing to do when
/// `dir` does not exist.
fn moveAside(io: Io, arena: std.mem.Allocator, dir: []const u8) !void {
    const cwd = Io.Dir.cwd();
    cwd.access(io, dir, .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };

    if (try lockUnused(io, arena, dir)) {
        try cwd.deleteTree(io, dir);
        return;
    }

    var n: usize = 1;
    while (n < 1000) : (n += 1) {
        const aside = try std.fmt.allocPrint(arena, "{s}.replaced-{d}", .{ dir, n });
        cwd.access(io, aside, .{}) catch |err| switch (err) {
            error.FileNotFound => {
                cwd.rename(dir, cwd, aside, io) catch |rename_err| {
                    say(io, "raxol: {s} is in use and cannot be replaced ({t}); not starting", .{ dir, rename_err });
                    std.process.exit(1);
                };
                say(io, "raxol: {s} is in use; moved it to {s}", .{ dir, aside });
                return;
            },
            else => return err,
        };
    }
    return error.PathAlreadyExists;
}

/// True when no VM holds `dir`'s in-use lock. Takes the lock without waiting
/// and lets it go again: only a start holding the release lock, as the caller
/// does, can take it after that.
fn lockUnused(io: Io, arena: std.mem.Allocator, dir: []const u8) !bool {
    const file = try openLockFile(io, arena, dir, in_use_name);
    defer file.close(io);
    return file.tryLock(io, .exclusive);
}

/// Removes the other folders of this app with an older or the same version
/// (other builds of it, and folders set aside) that no VM runs from.
fn cleanOthers(io: Io, arena: std.mem.Allocator, base_dir: []const u8, install_dir: []const u8) !void {
    const current = (try install.load_install_from_path(io, arena, install_dir)) orelse return;
    const own_name = std.fs.path.basename(install_dir);

    var base = try Io.Dir.cwd().openDir(io, base_dir, .{ .iterate = true });
    defer base.close(io);

    var entries = base.iterate();
    while (try entries.next(io)) |entry| {
        if (entry.kind != .directory or std.mem.eql(u8, entry.name, own_name)) continue;

        const path = try std.fs.path.join(arena, &.{ base_dir, entry.name });
        if (!try isInstalled(io, arena, path)) continue;
        const other = (try install.load_install_from_path(io, arena, path)) orelse continue;
        if (!std.mem.eql(u8, current.metadata.app_name, other.metadata.app_name)) continue;

        const order = std.SemanticVersion.order(current.version, other.version);
        if (order == .lt) continue;
        if (!try lockUnused(io, arena, path)) continue;

        try Io.Dir.cwd().deleteTree(io, path);
        if (order == .gt) {
            say(io, "raxol: removed the unpacked {s}, an older version", .{other.metadata.app_version});
        } else {
            say(io, "raxol: removed another unpacked build of {s}", .{other.metadata.app_version});
        }
    }
}
