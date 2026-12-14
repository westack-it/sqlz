const std = @import("std");
const options = @import("sqlz_cli_options");
const registrations = @import("sqlz_cli_registrations");
const schema_cli = @import("sqlz_schema_cli");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const marker = registrations.findMarker(args) orelse return error.MissingBuildRegistrations;
    // `schema write` needs no database driver, so it runs in every build.
    if (marker >= 3 and std.mem.eql(u8, args[1], "schema") and std.mem.eql(u8, args[2], "write")) {
        const registered = try registrations.parse(init.arena.allocator(), args[marker + 1 ..]);
        return schema_cli.run(init, args[3..marker], registered);
    }
    if (comptime options.bootstrap_enabled) {
        return @import("sqlz_bootstrap_cli").main(init);
    }
    std.log.err("SQLite-to-PostgreSQL bootstrap requires -Dsqlite=true -Dpostgres=true", .{});
    return error.BootstrapBackendsDisabled;
}
