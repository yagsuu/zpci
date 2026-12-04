const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const dependency = b.dependency("zpci", .{ .target = target, .optimize = optimize });
    const executable = b.addExecutable(.{
        .name = "zpci-consumer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "pci", .module = dependency.module("pci") }},
        }),
    });
    b.installArtifact(executable);
}
