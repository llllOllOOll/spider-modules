//! The official Spider modules, built and tested together against one
//! Spider: the `spider` dependency of build.zig.zon, or a Spider checkout
//! given with `zig build --fork=<path>` (scripts/ecosystem.sh, CI).
//!
//! Each module is its own package (`<module>/build.zig.zon`) with no
//! dependency on Spider: an app adds it and passes its own `spider` module
//! in. This file only wires them for the tests.
//!
//!   zig build test       unit tests of every module (no database)
//!   zig build test-db    database tests (scripts/ecosystem.sh starts a disposable Postgres)

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // An app that depends on this package only takes the modules' source
    // files (`dependency.path("notify/src/notify.zig")`) and gives them its
    // own spider. A second Spider here would share its spider_pg with the
    // app's and point it at the wrong `spider` ("file exists in modules
    // 'spider' and 'spider0'"): the tests below exist only in this
    // repository's own build.
    if (!b.isRoot()) return;

    const spider_dep = b.lazyDependency("spider", .{ .target = target, .optimize = optimize, .pg = true }) orelse return;
    const spider_mod = spider_dep.module("spider");
    const db_runner = spider_dep.path("test_runner.zig");

    const test_step = b.step("test", "Unit tests of every module (no database)");
    const test_db_step = b.step("test-db", "Database tests of every module (needs a disposable Postgres; see scripts/ecosystem.sh)");

    // ── notify ──────────────────────────────────────────────────────────
    const notify_mod = b.createModule(.{
        .root_source_file = b.path("notify/src/notify.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "spider", .module = spider_mod }},
    });
    const notify_unit = b.addRunArtifact(b.addTest(.{ .root_module = notify_mod }));
    test_step.dependOn(&notify_unit.step);
    b.step("test-notify", "notify: unit tests").dependOn(&notify_unit.step);

    // The module through Spider: not ready, migrated by spider, ready, its
    // own check. Runs before the database tests, which need its tables.
    const notify_module_test = b.addRunArtifact(dbTest(b, "notify/test/module_test.zig", spider_mod, notify_mod, db_runner, target, optimize));
    notify_module_test.has_side_effects = true;
    const notify_db_test = b.addRunArtifact(dbTest(b, "notify/test/db_test.zig", spider_mod, notify_mod, db_runner, target, optimize));
    notify_db_test.has_side_effects = true;
    notify_db_test.step.dependOn(&notify_module_test.step);
    const notify_db_step = b.step("test-notify-db", "notify: module and database tests");
    notify_db_step.dependOn(&notify_db_test.step);
    test_db_step.dependOn(&notify_db_test.step);

    // ── pdf ─────────────────────────────────────────────────────────────
    const pdf_mod = b.createModule(.{
        .root_source_file = b.path("pdf/src/pdf.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "spider", .module = spider_mod }},
    });
    const pdf_unit = b.addRunArtifact(b.addTest(.{ .root_module = pdf_mod }));
    test_step.dependOn(&pdf_unit.step);
    b.step("test-pdf", "pdf: unit tests").dependOn(&pdf_unit.step);

    // A sample document with every feature, for PDF readers and validators
    // (pdf/scripts/check.sh runs qpdf --check and pdftotext on it).
    const pdf_sample = b.addExecutable(.{
        .name = "pdf-sample",
        .root_module = b.createModule(.{
            .root_source_file = b.path("pdf/examples/sample.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "spider_pdf", .module = pdf_mod }},
        }),
    });
    const run_sample = b.addRunArtifact(pdf_sample);
    const sample_pdf = run_sample.addOutputFileArg("pdf-sample.pdf");
    if (b.option([]const u8, "pdf-font", "pdf-sample: a TrueType font to embed on an extra page")) |font| run_sample.addArg(font);
    const install_sample = b.addInstallFile(sample_pdf, "pdf-sample.pdf");
    const roundtrip = b.addExecutable(.{
        .name = "pdf-roundtrip",
        .root_module = b.createModule(.{
            .root_source_file = b.path("pdf/examples/roundtrip.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "spider_pdf", .module = pdf_mod }},
        }),
    });
    b.step("pdf-roundtrip", "pdf: build zig-out/bin/pdf-roundtrip (load and save PDFs made by other tools)").dependOn(&b.addInstallArtifact(roundtrip, .{}).step);

    b.step("pdf-sample", "pdf: write zig-out/pdf-sample.pdf (-Dpdf-font=x.ttf adds a page in that font)").dependOn(&install_sample.step);

    // ── smtp ────────────────────────────────────────────────────────────
    const smtp_mod = b.createModule(.{
        .root_source_file = b.path("smtp/src/smtp.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "spider", .module = spider_mod }},
    });
    const smtp_unit = b.addRunArtifact(b.addTest(.{ .root_module = smtp_mod }));
    // The transport against a scripted SMTP server on 127.0.0.1.
    const smtp_local = b.addRunArtifact(b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("smtp/test/local_test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "spider", .module = spider_mod },
            .{ .name = "spider_smtp", .module = smtp_mod },
        },
    }) }));
    smtp_local.has_side_effects = true;
    const smtp_step = b.step("test-smtp", "smtp: unit tests and a scripted local server");
    smtp_step.dependOn(&smtp_unit.step);
    smtp_step.dependOn(&smtp_local.step);
    test_step.dependOn(smtp_step);
}

fn dbTest(
    b: *std.Build,
    path: []const u8,
    spider_mod: *std.Build.Module,
    module: *std.Build.Module,
    runner: std.Build.LazyPath,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
) *std.Build.Step.Compile {
    return b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path(path),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "spider", .module = spider_mod },
                .{ .name = "spider_notify", .module = module },
            },
        }),
        .test_runner = .{ .path = runner, .mode = .simple },
    });
}
