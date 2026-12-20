//! Robustez ante plantillas hostiles: ninguna entrada debe provocar panic,
//! UB ni desbordamiento de pila. Los casos fijan el comportamiento actual
//! (error tipado, `undefined` o valor aproximado), no un crash.

const std = @import("std");
const jinja = @import("jinja");

fn renderOwned(allocator: std.mem.Allocator, src: []const u8) ![]const u8 {
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    return jinja.runtime.render(allocator, src, &ctx);
}

fn renderDiscard(allocator: std.mem.Allocator, src: []const u8) !void {
    const out = try renderOwned(allocator, src);
    allocator.free(out);
}

fn expectRender(src: []const u8, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    const out = try renderOwned(allocator, src);
    defer allocator.free(out);
    try std.testing.expectEqualStrings(expected, out);
}

fn repeated(allocator: std.mem.Allocator, n: usize, chunk: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    for (0..n) |_| try out.appendSlice(allocator, chunk);
    return out.toOwnedSlice(allocator);
}

test "aritmética: overflow de i64 no hace panic" {
    // Al desbordar se continúa en coma flotante (lo más cercano al int
    // arbitrario de Python); nunca se ejecuta la operación con UB.
    try expectRender("{{ 9223372036854775807 + 1 }}", "9223372036854776000");
    try expectRender("{{ 9223372036854775807 * 2 }}", "18446744073709552000");
    try expectRender("{{ -9223372036854775807 - 2 }}", "-9223372036854776000");
    // minInt % -1 y minInt / -1 son overflow nativo pero matemáticamente finitos.
    try expectRender("{{ (-9223372036854775807 - 1) % -1 }}", "0");
    try expectRender("{{ -(-9223372036854775807 - 1) }}", "9223372036854776000");
}

test "casts: float→int fuera de rango y negativos no hacen panic" {
    try expectRender("{{ '1e300'|float|int }}", "0");
    try expectRender("{{ 'inf'|float|int }}", "0");
    try expectRender("{{ 'nan'|float|int }}", "0");
    try expectRender("{{ '42.9'|float|int }}", "42");
    try expectRender("{{ 'x'|indent(-1) }}", "x");
    try expectRender("{{ [1,2]|batch(-1) }}", "");
    try expectRender("{{ [1,2]|batch(0) }}", "");
}

test "recursos: range e indent acotados" {
    // 100k elementos es el tope; por encima, undefined (se imprime "").
    try expectRender("{{ range(100000)|length }}", "100000");
    try expectRender("{{ range(100001)|length }}", "");
    try expectRender("{{ range(1000000000000000000)|length }}", "");

    const allocator = std.testing.allocator;
    const out = try renderOwned(allocator, "{{ 'a\nb'|indent(1000000000) }}");
    defer allocator.free(out);
    // Ancho acotado a 1024 por línea, no a mil millones.
    try std.testing.expect(out.len < 4096);
}

test "slices: step enorme no desborda i64" {
    try expectRender("{{ [1,2,3][1:3:9223372036854775807]|length }}", "1");
    try expectRender("{{ [1,2,3][2:0:-9223372036854775807]|length }}", "1");
    try expectRender("{{ [1,2,3][0:3:9223372036854775807]|length }}", "1");
}

test "profundidad: anidamiento excesivo devuelve error, no segfault" {
    const allocator = std.testing.allocator;
    const n = 4096;

    const open = try repeated(allocator, n, "(");
    defer allocator.free(open);
    const close = try repeated(allocator, n, ")");
    defer allocator.free(close);
    const parens = try std.fmt.allocPrint(allocator, "{{{{ {s}1{s} }}}}", .{ open, close });
    defer allocator.free(parens);
    try std.testing.expectError(error.RecursionLimit, renderDiscard(allocator, parens));

    const nots = try repeated(allocator, n, "not ");
    defer allocator.free(nots);
    const negation = try std.fmt.allocPrint(allocator, "{{{{ {s}true }}}}", .{nots});
    defer allocator.free(negation);
    try std.testing.expectError(error.RecursionLimit, renderDiscard(allocator, negation));

    const arr_open = try repeated(allocator, n, "[");
    defer allocator.free(arr_open);
    const arr_close = try repeated(allocator, n, "]");
    defer allocator.free(arr_close);
    const nested = try std.fmt.allocPrint(allocator, "{{{{ {s}1{s} }}}}", .{ arr_open, arr_close });
    defer allocator.free(nested);
    try std.testing.expectError(error.RecursionLimit, renderDiscard(allocator, nested));

    const if_open = try repeated(allocator, n, "{% if true %}");
    defer allocator.free(if_open);
    const if_close = try repeated(allocator, n, "{% endif %}");
    defer allocator.free(if_close);
    const ifs = try std.fmt.allocPrint(allocator, "{s}x{s}", .{ if_open, if_close });
    defer allocator.free(ifs);
    try std.testing.expectError(error.RecursionLimit, renderDiscard(allocator, ifs));
}

test "profundidad: cadenas planas profundas del AST" {
    // El parser es iterativo para miembros y binarias: el AST queda
    // izquierda-profundo y la cota la aplica el runtime.
    const allocator = std.testing.allocator;
    const n = 4096;

    const members = try repeated(allocator, n, ".b");
    defer allocator.free(members);
    const member_src = try std.fmt.allocPrint(allocator, "{{{{ a{s} }}}}", .{members});
    defer allocator.free(member_src);
    try std.testing.expectError(error.RecursionLimit, renderDiscard(allocator, member_src));

    const sums = try repeated(allocator, n, "+1");
    defer allocator.free(sums);
    const sum_src = try std.fmt.allocPrint(allocator, "{{{{ 1{s} }}}}", .{sums});
    defer allocator.free(sum_src);
    try std.testing.expectError(error.RecursionLimit, renderDiscard(allocator, sum_src));
}

test "profundidad: macro recursiva devuelve error, no segfault" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(
        error.RecursionLimit,
        renderDiscard(allocator, "{% macro m() %}{{ m() }}{% endmacro %}{{ m() }}"),
    );
}

test "profundidad: plantillas normales siguen funcionando" {
    const allocator = std.testing.allocator;
    // 100 niveles de paréntesis, muy por debajo de la cota.
    const open = try repeated(allocator, 100, "(");
    defer allocator.free(open);
    const close = try repeated(allocator, 100, ")");
    defer allocator.free(close);
    const src = try std.fmt.allocPrint(allocator, "{{{{ {s}1{s} }}}}", .{ open, close });
    defer allocator.free(src);
    const out = try renderOwned(allocator, src);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("1", out);
}

test "recuperación: un error de profundidad no corrompe el contexto" {
    const allocator = std.testing.allocator;
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();

    const open = try repeated(allocator, 4096, "(");
    defer allocator.free(open);
    const close = try repeated(allocator, 4096, ")");
    defer allocator.free(close);
    const src = try std.fmt.allocPrint(allocator, "{{{{ {s}1{s} }}}}", .{ open, close });
    defer allocator.free(src);
    try std.testing.expectError(error.RecursionLimit, jinja.runtime.render(allocator, src, &ctx));

    const out = try jinja.runtime.render(allocator, "ok", &ctx);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("ok", out);
}

test "límites: presupuesto de salida" {
    const allocator = std.testing.allocator;
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    ctx.limits.max_output_bytes = 100;
    try std.testing.expectError(
        error.ResourceLimit,
        jinja.runtime.render(allocator, "{% for i in range(1000) %}xxxxxxxxxx{% endfor %}", &ctx),
    );
}

test "límites: presupuesto de arena contra amplificación" {
    const allocator = std.testing.allocator;
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    ctx.limits.max_arena_bytes = 64 * 1024;
    // s ~ s duplica: 10 → ~10 MB, muy por encima del presupuesto.
    try std.testing.expectError(
        error.ResourceLimit,
        jinja.runtime.render(
            allocator,
            "{% set s = 'abcdefghij' %}{% for i in range(20) %}{% set s = s ~ s %}{% endfor %}{{ s|length }}",
            &ctx,
        ),
    );
}

test "límites: pasos de bucle" {
    const allocator = std.testing.allocator;
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    ctx.limits.max_steps = 10;
    try std.testing.expectError(
        error.ResourceLimit,
        jinja.runtime.render(allocator, "{% for i in range(100) %}x{% endfor %}", &ctx),
    );
}

test "límites: el host puede ampliarlos" {
    const allocator = std.testing.allocator;
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    ctx.limits.max_steps = 10_000;
    const out = try jinja.runtime.render(allocator, "{% for i in range(100) %}x{% endfor %}", &ctx);
    defer allocator.free(out);
    try std.testing.expectEqual(@as(usize, 100), out.len);
}
