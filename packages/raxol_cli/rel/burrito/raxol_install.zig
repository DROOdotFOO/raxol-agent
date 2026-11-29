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
//!   a complete folder and only checks it. One lock file serves every folder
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
const logger = @import("logger.zig");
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
    force_install: bool,
    unpack: anytype,
) !Io.File {
    const lock_path = try std.fmt.allocPrint(arena, "{s}.lock", .{release_name});
    const lock_file = try openLockFile(io, arena, base_dir, lock_path);
    defer lock_file.close(io);
    try lock_file.lock(io, .exclusive);

    if (force_install or !try isInstalled(io, arena, install_dir)) {
        try installFresh(io, arena, install_dir, unpack);
    } else if (try raxol_payload.verify(io, arena, install_dir)) |mismatch| {
        logger.log_stderr("raxol: {s} does not match this binary ({s}: {s}); unpacking it again", .{ install_dir, mismatch.path, mismatch.reason });
        try installFresh(io, arena, install_dir, unpack);
    }

    // No other start can hold this exclusively: it would need the release lock.
    const in_use = try openLockFile(io, arena, install_dir, in_use_name);
    errdefer in_use.close(io);
    try in_use.lock(io, .shared);

    cleanOthers(io, arena, base_dir, install_dir) catch |err| {
        logger.log_stderr("raxol: could not clean up older unpacked payloads: {t}", .{err});
    };
    return in_use;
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
fn installFresh(io: Io, arena: std.mem.Allocator, install_dir: []const u8, unpack: anytype) !void {
    const cwd = Io.Dir.cwd();
    const staging = try std.fmt.allocPrint(arena, "{s}.unpacking", .{install_dir});

    // Left by a start that died while unpacking; the release lock is ours.
    try cwd.deleteTree(io, staging);
    try cwd.createDirPath(io, staging);
    try unpack(io, arena, staging, try std.fs.path.join(arena, &.{ staging, "_metadata.json" }));

    if (try raxol_payload.verify(io, arena, staging)) |mismatch| {
        cwd.deleteTree(io, staging) catch {};
        logger.log_stderr("raxol: the payload this binary carries does not match its manifest ({s}: {s}); not starting", .{ mismatch.path, mismatch.reason });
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
                    logger.log_stderr("raxol: {s} is in use and cannot be replaced ({t}); not starting", .{ dir, rename_err });
                    std.process.exit(1);
                };
                logger.log_stderr("raxol: {s} is in use; moved it to {s}", .{ dir, aside });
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
            logger.log_stderr("Uninstalled older version (v{s})", .{other.metadata.app_version});
        } else {
            logger.log_stderr("Removed another build of this version ({s})", .{entry.name});
        }
    }
}
