//! Paridad autocontenida: plantillas de chat embebidas en el binario y
//! referencias generadas con jinja2 3.1.6. No dependen de ficheros externos.
//!
//! Las plantillas son originales de este paquete; ver
//! tests/fixtures/ATTRIBUTION.md.

const std = @import("std");
const jinja = @import("jinja");

const Case = struct {
    name: []const u8,
    template: []const u8,
    expected: []const u8,
};

const cases = [_]Case{
    .{
        .name = "simple",
        .template = @embedFile("fixtures/simple.jinja"),
        .expected = @embedFile("fixtures/simple.expected.txt"),
    },
    .{
        .name = "roles",
        .template = @embedFile("fixtures/roles.jinja"),
        .expected = @embedFile("fixtures/roles.expected.txt"),
    },
    .{
        .name = "turns",
        .template = @embedFile("fixtures/turns.jinja"),
        .expected = @embedFile("fixtures/turns.expected.txt"),
    },
};

fn S(s: []const u8) jinja.value.Value {
    return .{ .string = .{ .value = s, .is_input = false } };
}

fn makeMsg(allocator: std.mem.Allocator, role: []const u8, content: []const u8) !jinja.value.Value {
    var msg = std.StringHashMap(jinja.value.Value).init(allocator);
    try msg.put("role", S(role));
    try msg.put("content", S(content));
    return .{ .object = msg };
}

test "fixtures: chat templates contra referencias jinja2" {
    for (cases) |c| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();

        var ctx = jinja.runtime.Context.init(a);
        defer ctx.deinit();

        var messages = [_]jinja.value.Value{
            try makeMsg(a, "system", "You are helpful."),
            try makeMsg(a, "user", "Hi"),
            try makeMsg(a, "assistant", "Hello!"),
        };
        try ctx.set("messages", .{ .array = &messages });
        try ctx.set("add_generation_prompt", .{ .bool = true });
        try ctx.set("bos_token", S("<s>"));
        try ctx.set("eos_token", S("</s>"));

        const out = try jinja.runtime.render(a, c.template, &ctx);
        try std.testing.expectEqualStrings(c.expected, out);
    }
}
