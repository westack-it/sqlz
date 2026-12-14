//! Project registrations the build passes to `sqlz-cli` after
//! `--sqlz-build-registrations`, shared by every command.
const std = @import("std");

pub const marker = "--sqlz-build-registrations";

pub const Registration = struct {
    name: []const u8,
    config_path: []const u8,
};

pub fn findMarker(args: []const []const u8) ?usize {
    for (args, 0..) |arg, index| if (std.mem.eql(u8, arg, marker)) return index;
    return null;
}

pub fn parse(allocator: std.mem.Allocator, args: []const []const u8) ![]Registration {
    if (args.len % 3 != 0) return error.InvalidBuildRegistration;
    const registrations = try allocator.alloc(Registration, args.len / 3);
    var index: usize = 0;
    while (index < args.len) : (index += 3) {
        if (!std.mem.eql(u8, args[index], "--registration")) return error.InvalidBuildRegistration;
        registrations[index / 3] = .{ .name = args[index + 1], .config_path = args[index + 2] };
    }
    return registrations;
}

/// The named project, or the only registered one when no name is given.
pub fn resolve(registrations: []const Registration, requested: ?[]const u8) !Registration {
    if (requested) |name| {
        for (registrations) |registration|
            if (std.mem.eql(u8, registration.name, name)) return registration;
        return error.UnknownProject;
    }
    if (registrations.len == 0) return error.MissingProject;
    if (registrations.len != 1) return error.AmbiguousProject;
    return registrations[0];
}
