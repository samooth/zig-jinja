//! Paridad del motor Jinja contra `jinja2` 3.1.6 con el chat template real de
//! Qwenputer. Tanto la plantilla como las 7 referencias están embebidas en el
//! binario: no hay rutas absolutas ni tests omitidos.
//!
//! Referencias generadas originalmente por:
//!   /ai/repos/2026/qwenputer/experimental/riscv/gen_jinja_ref.py

const std = @import("std");
const jinja = @import("jinja");

const TEMPLATE = @embedFile("fixtures/qwenputer_chat_template.jinja");

fn S(s: []const u8) jinja.value.Value {
    return .{ .string = .{ .value = s, .is_input = false } };
}

fn renderCase(
    allocator: std.mem.Allocator,
    messages: []jinja.value.Value,
    add_generation_prompt: bool,
) ![]const u8 {
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();

    try ctx.set("messages", .{ .array = messages });
    try ctx.set("add_generation_prompt", .{ .bool = add_generation_prompt });
    try ctx.set("add_vision_id", .{ .bool = false });

    return jinja.runtime.render(allocator, TEMPLATE, &ctx);
}

fn makeMsg(allocator: std.mem.Allocator, role: []const u8, content: []const u8) !jinja.value.Value {
    var msg = std.StringHashMap(jinja.value.Value).init(allocator);
    try msg.put("role", S(role));
    try msg.put("content", S(content));
    return .{ .object = msg };
}

fn makeToolMsg(allocator: std.mem.Allocator, with_id: bool) !jinja.value.Value {
    var args = std.StringHashMap(jinja.value.Value).init(allocator);
    try args.put("city", S("Madrid"));
    if (with_id) try args.put("days", .{ .int = 3 });

    var func = std.StringHashMap(jinja.value.Value).init(allocator);
    try func.put("name", S("get_weather"));
    try func.put("arguments", .{ .object = args });

    var tc = std.StringHashMap(jinja.value.Value).init(allocator);
    if (with_id) {
        try tc.put("id", S("call_1"));
        try tc.put("type", S("function"));
    }
    try tc.put("function", .{ .object = func });

    // El array debe vivir en el allocator: una variable local dejaría un
    // puntero colgante en el Value devuelto por esta función.
    const tcs = try allocator.alloc(jinja.value.Value, 1);
    tcs[0] = .{ .object = tc };
    var msg = std.StringHashMap(jinja.value.Value).init(allocator);
    try msg.put("role", S("assistant"));
    try msg.put("content", S(""));
    try msg.put("tool_calls", .{ .array = tcs });
    return .{ .object = msg };
}

test "jinja parity: user_only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msgs = [_]jinja.value.Value{try makeMsg(a, "user", "Hello")};
    const out = try renderCase(a, &msgs, true);
    try std.testing.expectEqualStrings(@embedFile("fixtures/qwenputer_user_only.expected.txt"), out);
}

test "jinja parity: system_user" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msgs = [_]jinja.value.Value{
        try makeMsg(a, "system", "You are a helpful assistant."),
        try makeMsg(a, "user", "Hello"),
    };
    const out = try renderCase(a, &msgs, true);
    try std.testing.expectEqualStrings(@embedFile("fixtures/qwenputer_system_user.expected.txt"), out);
}

test "jinja parity: user_assistant_user" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msgs = [_]jinja.value.Value{
        try makeMsg(a, "user", "Hi"),
        try makeMsg(a, "assistant", "Hello! How can I help?"),
        try makeMsg(a, "user", "Tell me a joke"),
    };
    const out = try renderCase(a, &msgs, true);
    try std.testing.expectEqualStrings(@embedFile("fixtures/qwenputer_user_assistant_user.expected.txt"), out);
}

test "jinja parity: assistant_with_think" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msgs = [_]jinja.value.Value{
        try makeMsg(a, "user", "Hi"),
        try makeMsg(a, "assistant", "<think>reasoning here</think>\nThe answer is 42"),
        try makeMsg(a, "user", "Thanks"),
    };
    const out = try renderCase(a, &msgs, true);
    try std.testing.expectEqualStrings(@embedFile("fixtures/qwenputer_assistant_with_think.expected.txt"), out);
}

test "jinja parity: assistant_with_tool_calls" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msgs = [_]jinja.value.Value{
        try makeMsg(a, "user", "Weather in Madrid?"),
        try makeToolMsg(a, true),
        try makeMsg(a, "tool", "sunny"),
        try makeMsg(a, "assistant", "It is sunny in Madrid."),
    };
    const out = try renderCase(a, &msgs, true);
    try std.testing.expectEqualStrings(@embedFile("fixtures/qwenputer_assistant_with_tool_calls.expected.txt"), out);
}

test "jinja parity: multi_turn_tool" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msgs = [_]jinja.value.Value{
        try makeMsg(a, "user", "Weather in Madrid?"),
        try makeToolMsg(a, false),
        try makeMsg(a, "tool", "sunny"),
        try makeMsg(a, "user", "And in Paris?"),
    };
    const out = try renderCase(a, &msgs, true);
    try std.testing.expectEqualStrings(@embedFile("fixtures/qwenputer_multi_turn_tool.expected.txt"), out);
}

test "jinja parity: user_only_no_gen_prompt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var msgs = [_]jinja.value.Value{try makeMsg(a, "user", "Hello")};
    const out = try renderCase(a, &msgs, false);
    try std.testing.expectEqualStrings(@embedFile("fixtures/qwenputer_user_only_no_gen_prompt.expected.txt"), out);
}
