//! Ejemplo de chat template: `zig build run-chat`.

const std = @import("std");
const jinja = @import("jinja");

const TEMPLATE =
    \\{% for message in messages %}
    \\<|im_start|>{{ message['role'] }}
    \\{{ message['content'] }}<|im_end|>
    \\{% endfor %}
    \\{% if add_generation_prompt %}<|im_start|>assistant
    \\{% endif %}
;

fn S(s: []const u8) jinja.value.Value {
    return .{ .string = .{ .value = s, .is_input = false } };
}

fn msg(allocator: std.mem.Allocator, role: []const u8, content: []const u8) !jinja.value.Value {
    var m = std.StringHashMap(jinja.value.Value).init(allocator);
    try m.put("role", S(role));
    try m.put("content", S(content));
    return .{ .object = m };
}

pub fn main(init: std.process.Init) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const a = arena.allocator();

    var ctx = jinja.runtime.Context.init(a);
    defer ctx.deinit();

    var messages = [_]jinja.value.Value{
        try msg(a, "system", "Eres un asistente."),
        try msg(a, "user", "Hola"),
    };
    try ctx.set("messages", .{ .array = &messages });
    try ctx.set("add_generation_prompt", .{ .bool = true });

    const out = try jinja.runtime.render(a, TEMPLATE, &ctx);
    std.debug.print("{s}", .{out});
}
