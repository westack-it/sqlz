//! `zig build sqlz -- schema write [--project NAME]`: regenerates the committed
//! schema snapshots from the ledger. It needs no database driver.
const std = @import("std");
const codegen = @import("sqlz_codegen");
const diagnostics = @import("sqlz_diagnostics");
const registrations = @import("sqlz_cli_registrations");

pub const usage_text = "usage: zig build sqlz -- schema write [--project NAME]";

/// Runs `schema write` with `args`, the arguments after `schema write`.
pub fn run(
    init: std.process.Init,
    args: []const []const u8,
    registered: []const registrations.Registration,
) !void {
    var project: ?[]const u8 = null;
    var index: usize = 0;
    while (index < args.len) : (index += 2) {
        if (!std.mem.eql(u8, args[index], "--project") or index + 1 >= args.len) {
            std.log.err("{s}", .{usage_text});
            return error.InvalidArguments;
        }
        project = args[index + 1];
    }
    const registration = try registrations.resolve(registered, project);

    const project_path = std.fs.path.dirname(registration.config_path) orelse ".";
    const config_name = std.fs.path.basename(registration.config_path);
    var project_dir = try std.Io.Dir.cwd().openDir(init.io, project_path, .{ .iterate = true });
    defer project_dir.close(init.io);

    var list: diagnostics.List = .init(init.gpa, 100);
    defer list.deinit();
    const result = codegen.writeSnapshots(init.gpa, init.io, project_dir, config_name, &list) catch |err| {
        if (err == error.ProjectCheckFailed and list.slice().len != 0) renderDiagnostics(init, &list);
        return err;
    };
    var buffer: [1024]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(init.io, &buffer);
    const writer = &stderr.interface;
    if (result.sqlite) |status| try writer.print("{s} snapshot {s}\n", .{ codegen.snapshotFile(.sqlite), statusText(status) });
    if (result.postgres) |status| try writer.print("{s} snapshot {s}\n", .{ codegen.snapshotFile(.postgres), statusText(status) });
    try writer.flush();
}

fn statusText(status: codegen.SnapshotStatus) []const u8 {
    return switch (status) {
        .written => "written",
        .current => "already current",
    };
}

fn renderDiagnostics(init: std.process.Init, list: *const diagnostics.List) void {
    var buffer: [4096]u8 = undefined;
    var stderr = std.Io.File.stderr().writer(init.io, &buffer);
    for (list.slice()) |diagnostic| diagnostics.render(&stderr.interface, diagnostic, .human) catch return;
    stderr.interface.flush() catch {};
}
