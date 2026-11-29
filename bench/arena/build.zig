const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const with_pg = b.option(bool, "pg", "Build the pg.zig benchmark (pg.zig's dependencies need Zig 0.17)") orelse false;
    const mimalloc = b.option([]const u8, "mimalloc", "Path to a mimalloc checkout, to build the mimalloc benchmark");

    const dusty = b.dependency("dusty", .{ .target = target, .optimize = optimize }).module("dusty");

    for ([_][]const u8{ "requests", "json", "pg", "mimalloc" }) |name| {
        const is_pg = std.mem.eql(u8, name, "pg");
        const is_mi = std.mem.eql(u8, name, "mimalloc");
        if (is_mi and mimalloc == null) continue;
        if (is_pg and !with_pg) continue;

        const mod = b.createModule(.{
            .root_source_file = b.path(b.fmt("src/{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        mod.addImport("dusty", dusty);
        if (is_pg) {
            const pg = b.lazyDependency("pg", .{ .target = target, .optimize = optimize, .tls = .none }) orelse continue;
            mod.addImport("pg", pg.module("pg"));
        }
        if (mimalloc) |path| if (is_mi) {
            mod.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ path, "include" }) });
            mod.addCSourceFile(.{ .file = .{ .cwd_relative = b.pathJoin(&.{ path, "src", "static.c" }) }, .flags = &.{ "-O3", "-DNDEBUG" } });
        };
        b.installArtifact(b.addExecutable(.{ .name = name, .root_module = mod }));
    }
}
