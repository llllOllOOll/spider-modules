const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    _ = b.addModule("spider_smtp", .{
        .root_source_file = b.path("src/smtp.zig"),
        .target = target,
        .optimize = optimize,
        // spider injected by the parent build.zig (spider.mail's types, the
        // module manifest, spider.env)
    });
}
