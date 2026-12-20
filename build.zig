const std = @import("std");

/// Paquete Zig autocontenido con el motor de plantillas Jinja2 extraído de
/// zig-ai. No tiene dependencias externas: solo la biblioteca estándar.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Superficie pública. Un proyecto consumidor puede hacer:
    //   const jinja_mod = b.dependency("jinja", .{}).module("jinja");
    //   exe.root_module.addImport("jinja", jinja_mod);
    // y en el código: `const jinja = @import("jinja");`.
    const jinja = b.addModule("jinja", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Run all Jinja tests");

    // Tests inline del motor: una sola raíz en el directorio del paquete para
    // que los `@embedFile` de `src/` y `tests/` estén dentro del package path.
    const units = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("test_units.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(units).step);

    // Tests que consumen el módulo público igual que un proyecto externo.
    const imports = [_]std.Build.Module.Import{.{ .name = "jinja", .module = jinja }};
    const consumer_tests = [_][]const u8{
        "tests/smoke.zig",
        "tests/parity.zig",
        "tests/fixtures_test.zig",
        "tests/security.zig",
        "tests/robustness.zig",
        "tests/escaping.zig",
        "tests/fuzz.zig",
    };
    for (consumer_tests) |path| {
        const t = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(path),
                .target = target,
                .optimize = optimize,
                .imports = &imports,
            }),
        });
        test_step.dependOn(&b.addRunArtifact(t).step);
    }

    // Ejemplos ejecutables: se compilan en CI, así que los snippets del
    // README no pueden quedar obsoletos sin que nadie lo detecte.
    const example_step = b.step("example", "Build the examples");
    inline for (.{ "hello", "chat" }) |name| {
        const exe = b.addExecutable(.{
            .name = name,
            .root_module = b.createModule(.{
                .root_source_file = b.path(std.fmt.comptimePrint("examples/{s}.zig", .{name})),
                .target = target,
                .optimize = optimize,
                .imports = &imports,
            }),
        });
        example_step.dependOn(&b.addInstallArtifact(exe, .{}).step);

        const run_step = b.step("run-" ++ name, "Run the " ++ name ++ " example");
        run_step.dependOn(&b.addRunArtifact(exe).step);
    }
}
