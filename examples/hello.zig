//! Ejemplo mínimo: `zig build run-hello`.

const std = @import("std");
const jinja = @import("jinja");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    try ctx.set("name", .{ .string = .{ .value = "mundo", .is_input = false } });

    const out = try jinja.runtime.render(allocator, "Hola {{ name }}!", &ctx);
    defer allocator.free(out); // el llamador es dueño del resultado

    std.debug.print("{s}\n", .{out});
}
