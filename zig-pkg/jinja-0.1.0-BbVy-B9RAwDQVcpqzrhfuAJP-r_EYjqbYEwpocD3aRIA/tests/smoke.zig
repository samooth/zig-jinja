//! Comprobación de la superficie pública: este fichero importa el paquete
//! exactamente igual que lo haría un proyecto externo (`@import("jinja")`).

const std = @import("std");
const jinja = @import("jinja");

test "public API: render con contexto" {
    const allocator = std.testing.allocator;
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    try ctx.set("name", .{ .string = .{ .value = "Ana", .is_input = false } });

    const out = try jinja.runtime.render(allocator, "Hola {{ name }}!", &ctx);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("Hola Ana!", out);
}

test "public API: parse + renderAst" {
    const allocator = std.testing.allocator;
    var parsed = try jinja.parser.parse(allocator, "{% if n > 2 %}mayor{% endif %}");
    defer parsed.deinit();

    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    try ctx.set("n", .{ .int = 3 });

    const out = try jinja.runtime.renderAst(allocator, parsed.root, &ctx);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("mayor", out);
}

test "public API: submódulos reexportados" {
    // Firma de tipos y funciones expuestas por root.zig.
    const TokenType = jinja.lexer.TokenType;
    const Kind = jinja.parser.Kind;
    const Value = jinja.value.Value;
    try std.testing.expectEqual(@intFromEnum(TokenType.text), @intFromEnum(jinja.parser.TokenType.text));
    try std.testing.expect(Kind.text != Kind.program);
    _ = jinja.builtins.applyFilter;
    _ = Value;
}
