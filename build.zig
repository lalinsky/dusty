const std = @import("std");

const TlsOption = enum { none, ztls, libssl, custom };
const LibOption = enum { none, bundled, custom };

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const tls_option = b.option(
        TlsOption,
        "tls",
        "TLS: none (default), ztls (native ztls), libssl (ztls on AWS-LC's libssl), or custom to inject a 'tls' module",
    ) orelse .none;
    const use_tls = tls_option != .none;
    // HTTP/2 support is gated behind this option (like TLS) because it links
    // the nghttp2 C library. Defaults off until the implementation lands. Requires
    // TLS, since h2 is negotiated via TLS ALPN.
    const use_http2 = b.option(bool, "use_http2", "Build with HTTP/2 support via nghttp2") orelse false;
    if (use_http2 and !use_tls) {
        std.process.fatal("use_http2 needs TLS: set -Dtls to ztls, libssl or custom", .{});
    }
    const compression = b.option(bool, "compression", "Build in gzip and deflate, with zlib.zig (default: false)") orelse false;
    const json_option = b.option(
        LibOption,
        "json",
        "JSON bodies: none (default), bundled (json.zig), or custom to inject a 'json' module",
    ) orelse .none;
    const msgpack_option = b.option(
        LibOption,
        "msgpack",
        "MessagePack bodies: none (default), bundled (msgpack.zig), or custom to inject a 'msgpack' module",
    ) orelse .none;

    const mod = b.addModule("dusty", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const build_options = b.addOptions();
    build_options.addOption(bool, "use_tls", use_tls);
    build_options.addOption(bool, "use_http2", use_http2);
    build_options.addOption(bool, "compression", compression);
    build_options.addOption(bool, "json", json_option != .none);
    build_options.addOption(bool, "msgpack", msgpack_option != .none);
    mod.addOptions("build_options", build_options);

    // Default `zio` import — a marker stub that selects the portable std.Io
    // timeout watchdog. Apps using the zio runtime override it so timeouts use
    // zio.AutoCancel instead:
    //   dusty_mod.addImport("zio", zio_dep.module("zio"));
    mod.addAnonymousImport("zio", .{
        .root_source_file = b.path("src/stubs/zio.zig"),
    });

    // ztls is a lazy dependency, fetched and built only when TLS is on;
    // `libssl` builds it with its libssl engine. With `custom`, the
    // application injects its own:
    //   dusty_mod.addImport("tls", custom_tls_mod);
    switch (tls_option) {
        .none => mod.addAnonymousImport("tls", .{
            .root_source_file = b.path("src/stubs/tls.zig"),
        }),
        .ztls, .libssl => if (b.lazyDependency("ztls", .{
            .target = target,
            .optimize = optimize,
            .impl = @as(enum { native, libssl }, if (tls_option == .libssl) .libssl else .native),
        })) |tls_dep| {
            mod.addImport("tls", tls_dep.module("ztls"));
        },
        .custom => mod.addAnonymousImport("tls", .{
            .root_source_file = b.path("src/stubs/tls_injection_required.zig"),
        }),
    }

    // gzip and deflate, both decoding bodies and compressing responses, need
    // zlib, a lazy dependency like TLS: only fetched when `compression` is
    // set. Without it, a stub is imported so everything still builds, a
    // coded body is refused with error.UnsupportedContentEncoding, and
    // responses are sent uncompressed.
    if (compression) {
        if (b.lazyDependency("zlib", .{
            .target = target,
            .optimize = optimize,
        })) |zlib_dep| {
            mod.addImport("zlib", zlib_dep.module("zlib"));
        }
    } else {
        mod.addAnonymousImport("zlib", .{
            .root_source_file = b.path("src/stubs/zlib.zig"),
        });
    }

    // JSON and MessagePack bodies need json.zig and msgpack.zig, lazy
    // dependencies like zlib. Without them nothing imports the module, and
    // `req.json`, `res.json` and the rest fail to compile if they are used.
    // With `custom`, the application injects its own:
    //   dusty_mod.addImport("json", custom_json_mod);
    addLibImport(b, mod, json_option, "json", target, optimize);
    addLibImport(b, mod, msgpack_option, "msgpack", target, optimize);

    const translate_c = b.addTranslateC(.{
        .root_source_file = b.path("src/llhttp/llhttp.h"),
        .target = target,
        .optimize = optimize,
    });
    translate_c.addIncludePath(b.path("src/llhttp"));
    mod.addImport("llhttp", translate_c.createModule());

    mod.link_libc = true;
    mod.addCSourceFiles(.{
        .files = &[_][]const u8{
            "src/llhttp/llhttp.c",
            "src/llhttp/api.c",
            "src/llhttp/http.c",
        },
        .flags = &.{"-std=c99"},
    });
    mod.addIncludePath(b.path("src/llhttp"));

    // HTTP/2 via vendored nghttp2 (src/nghttp2), gated behind use_http2. The
    // library is I/O-free (a pure protocol state machine), driven from Zig.
    if (use_http2) {
        const nghttp2_translate_c = b.addTranslateC(.{
            .root_source_file = b.path("src/nghttp2/lib/includes/nghttp2/nghttp2.h"),
            .target = target,
            .optimize = optimize,
        });
        nghttp2_translate_c.addIncludePath(b.path("src/nghttp2/lib/includes"));
        mod.addImport("nghttp2", nghttp2_translate_c.createModule());

        // nghttp2 needs platform feature macros so the right headers/APIs are
        // visible under -std=c99: a feature-test macro to un-hide POSIX/C99
        // declarations (e.g. clock_gettime, vsnprintf) plus HAVE_* to select
        // nghttp2's code paths. Windows uses nghttp2's own Win32 fallbacks
        // (its inline htonl, windows.h time). Applying the POSIX set
        // unconditionally breaks non-Unix builds (e.g. arpa/inet.h not found),
        // and a too-strict _POSIX_C_SOURCE hides vsnprintf on Darwin.
        const c99 = "-std=c99";
        const staticlib = "-DNGHTTP2_STATICLIB";
        const have_posix = [_][]const u8{
            "-DHAVE_ARPA_INET_H=1",
            "-DHAVE_NETINET_IN_H=1",
            "-DHAVE_CLOCK_GETTIME=1",
            "-DHAVE_DECL_CLOCK_MONOTONIC=1",
        };
        const nghttp2_flags: []const []const u8 = switch (target.result.os.tag) {
            .windows => &.{ c99, staticlib, "-DWIN32", "-DHAVE_WINDOWS_H=1", "-DHAVE_GETTICKCOUNT64=1" },
            .macos, .ios, .tvos, .watchos => &([_][]const u8{ c99, staticlib, "-D_DARWIN_C_SOURCE" } ++ have_posix),
            else => &([_][]const u8{ c99, staticlib, "-D_GNU_SOURCE" } ++ have_posix),
        };

        mod.addCSourceFiles(.{
            .files = &[_][]const u8{
                "src/nghttp2/lib/nghttp2_alpn.c",
                "src/nghttp2/lib/nghttp2_buf.c",
                "src/nghttp2/lib/nghttp2_callbacks.c",
                "src/nghttp2/lib/nghttp2_debug.c",
                "src/nghttp2/lib/nghttp2_extpri.c",
                "src/nghttp2/lib/nghttp2_frame.c",
                "src/nghttp2/lib/nghttp2_hd.c",
                "src/nghttp2/lib/nghttp2_hd_huffman.c",
                "src/nghttp2/lib/nghttp2_hd_huffman_data.c",
                "src/nghttp2/lib/nghttp2_helper.c",
                "src/nghttp2/lib/nghttp2_http.c",
                "src/nghttp2/lib/nghttp2_map.c",
                "src/nghttp2/lib/nghttp2_mem.c",
                "src/nghttp2/lib/nghttp2_option.c",
                "src/nghttp2/lib/nghttp2_outbound_item.c",
                "src/nghttp2/lib/nghttp2_pq.c",
                "src/nghttp2/lib/nghttp2_priority_spec.c",
                "src/nghttp2/lib/nghttp2_queue.c",
                "src/nghttp2/lib/nghttp2_ratelim.c",
                "src/nghttp2/lib/nghttp2_rcbuf.c",
                "src/nghttp2/lib/nghttp2_session.c",
                "src/nghttp2/lib/nghttp2_stream.c",
                "src/nghttp2/lib/nghttp2_submit.c",
                "src/nghttp2/lib/nghttp2_time.c",
                "src/nghttp2/lib/nghttp2_version.c",
                "src/nghttp2/lib/sfparse.c",
            },
            .flags = nghttp2_flags,
        });
        mod.addIncludePath(b.path("src/nghttp2/lib"));
        mod.addIncludePath(b.path("src/nghttp2/lib/includes"));
    }

    // Hashes the files of an asset bundle for `addAssets`; run on the host
    // whatever the target.
    const assets_gen = b.addExecutable(.{
        .name = "dusty-assets",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/assets/gen.zig"),
            .target = b.graph.host,
        }),
    });
    b.installArtifact(assets_gen);

    // Restarts a server whenever it's rebuilt, for `addRunServer`.
    const run_server = b.addExecutable(.{
        .name = "dusty-run-server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/dev/run_server.zig"),
            .target = b.graph.host,
        }),
    });
    b.installArtifact(run_server);

    const lib = b.addLibrary(.{
        .name = "http",
        .root_module = mod,
        .linkage = .static,
    });
    const install_docs = b.addInstallDirectory(.{
        .source_dir = lib.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const docs_step = b.step("docs", "Install API docs into zig-out/docs");
    docs_step.dependOn(&install_docs.step);

    // Examples
    const examples_step = b.step("examples", "Build all examples");

    const example_files = [_][]const u8{
        "basic",
        "client",
        "client_streaming",
        "configuration",
        "fetch",
        "handlers",
        "hello_client",
        "hello_world",
        "middleware",
        "proxy",
        "requests",
        "responses",
        "routing",
        "sse",
        "static_files",
        "tls_server",
        "websocket",
        "websocket_client",
    };

    // These answer with JSON.
    const json_examples = [_][]const u8{ "basic", "tls_server" };

    for (example_files) |name| {
        if (json_option == .none) {
            if (for (json_examples) |json_name| {
                if (std.mem.eql(u8, name, json_name)) break true;
            } else false) continue;
        }
        const example = b.addExecutable(.{
            .name = b.fmt("{s}-example", .{name}),
            .root_module = b.createModule(.{
                .root_source_file = b.path(b.fmt("examples/{s}.zig", .{name})),
                .target = target,
                .optimize = optimize,
            }),
        });
        example.root_module.addImport("dusty", mod);
        const install = b.addInstallArtifact(example, .{});
        examples_step.dependOn(&install.step);
        // Add to default install step so examples are built with plain `zig build`
        b.getInstallStep().dependOn(&install.step);
    }

    // Creates an executable that will run `test` blocks from the provided module.
    // Here `mod` needs to define a target, which is why earlier we made sure to
    // set the releative field.
    const mod_tests = b.addTest(.{
        .root_module = mod,
        .test_runner = .{ .path = b.path("test_runner.zig"), .mode = .simple },
    });

    // A run step that will run the test executable.
    const run_mod_tests = b.addRunArtifact(mod_tests);

    // A top level step for running all tests. dependOn can be called multiple
    // times and since the two run steps do not depend on one another, this will
    // make the two of them run in parallel.
    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);

    const assets_gen_tests = b.addTest(.{
        .root_module = assets_gen.root_module,
        .test_runner = .{ .path = b.path("test_runner.zig"), .mode = .simple },
    });
    test_step.dependOn(&b.addRunArtifact(assets_gen_tests).step);

    const assets_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/assets/test.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .test_runner = .{ .path = b.path("test_runner.zig"), .mode = .simple },
    });
    assets_tests.root_module.addImport("dusty", mod);
    assets_tests.root_module.addImport("assets", bundle(b, assets_gen, b.path("src/assets/root.zig"), .{
        .dir = b.path("src/assets/testdata"),
    }));
    test_step.dependOn(&b.addRunArtifact(assets_tests).step);

    // Just like flags, top level steps are also listed in the `--help` menu.
    //
    // The Zig build system is entirely implemented in userland, which means
    // that it cannot hook into private compiler APIs. All compilation work
    // orchestrated by the build system will result in other Zig compiler
    // subcommands being invoked with the right flags defined. You can observe
    // these invocations when one fails (or you pass a flag to increase
    // verbosity) to validate assumptions and diagnose problems.
    //
    // Lastly, the Zig build system is relatively simple and self-contained,
    // and reading its source code will allow you to master it.
}

pub const AssetsOptions = struct {
    /// Every file under it is bundled, except dotfiles; symlinks are not
    /// followed. A compressed copy next to a file, `app.css.br` for
    /// `app.css`, is served in its place to clients that accept it.
    dir: std.Build.LazyPath,
    /// Where the files are served.
    prefix: []const u8 = "/assets",
};

/// Bundles a directory of assets into a module, to import into the app:
///
/// ```zig
/// const dusty = @import("dusty");
/// const assets = dusty.addAssets(b, dusty_dep, .{ .dir = b.path("assets") });
/// exe.root_module.addImport("assets", assets);
/// ```
///
/// The module embeds the files. Its `url("app.css")` gives the URL to link
/// to, with a hash of the content in it, and `register(router)` serves them
/// all.
pub fn addAssets(b: *std.Build, dusty_dep: *std.Build.Dependency, opts: AssetsOptions) *std.Build.Module {
    return bundle(b, dusty_dep.artifact("dusty-assets"), dusty_dep.path("src/assets/root.zig"), opts);
}

/// Runs the installed `exe` and restarts it whenever a new build of it is
/// installed, however that happens, `zig build --watch` or `zig build` by
/// hand:
///
/// ```zig
/// const run_server = dusty.addRunServer(b, dusty_dep, exe);
/// b.step("run-server", "Run the server, restarting it on every build").dependOn(&run_server.step);
/// ```
///
/// The step doesn't build `exe`, it waits for the first build to be
/// installed. A server that exits or crashes is started again on the next
/// one. The server sees `DUSTY_DEV` set, which turns `http.dev` on.
///
/// It looks in its own install prefix, so a build installed with `-p` needs
/// the same `-p` here.
pub fn addRunServer(b: *std.Build, dusty_dep: *std.Build.Dependency, exe: *std.Build.Step.Compile) *std.Build.Step.Run {
    const run = b.addRunArtifact(dusty_dep.artifact("dusty-run-server"));
    // Zig 0.17 knows the install directory only once the build runs.
    if (@hasDecl(std.Build, "getInstallPath")) {
        run.addArg(b.getInstallPath(.bin, exe.out_filename));
    } else {
        run.addFileArg(b.graph.path(.install_bin, exe.out_filename));
    }
    if (@hasDecl(std.Build.Step.Run, "addPassthruArgs")) {
        run.addPassthruArgs();
    } else if (b.args) |args| {
        run.addArgs(args);
    }
    return run;
}

fn bundle(b: *std.Build, gen: *std.Build.Step.Compile, root: std.Build.LazyPath, opts: AssetsOptions) *std.Build.Module {
    const run = b.addRunArtifact(gen);
    // Run every time, into an output directory whose path depends only on
    // the arguments, so the module's path stays the same as the assets
    // change.
    run.has_side_effects = true;
    const out = run.addOutputDirectoryArg("module");
    run.addFileArg(root);
    run.addArg(opts.prefix);
    run.addDirectoryArg(opts.dir);
    // Only so that `zig build --watch` watches the directory and runs this
    // again when something in it changes.
    const watch = b.addWriteFiles();
    _ = watch.addCopyDirectory(opts.dir, "", .{});
    run.step.dependOn(&watch.step);
    return b.createModule(.{ .root_source_file = out.path(b, "root.zig") });
}

fn addLibImport(
    b: *std.Build,
    mod: *std.Build.Module,
    option: LibOption,
    comptime name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) void {
    switch (option) {
        .none => {},
        .bundled => if (b.lazyDependency(name, .{
            .target = target,
            .optimize = optimize,
        })) |dep| {
            mod.addImport(name, dep.module(name));
        },
        .custom => mod.addAnonymousImport(name, .{
            .root_source_file = b.path("src/stubs/" ++ name ++ "_injection_required.zig"),
        }),
    }
}
