//! Fuzz determinista: entradas aleatorias (bytes, fragmentos de plantilla y
//! plantillas gramaticales) no deben provocar panic, UB, fugas ni bucles sin
//! cota. Semilla fija para que CI sea reproducible.

const std = @import("std");
const jinja = @import("jinja");

const names = [_][]const u8{ "x", "xs", "obj", "s", "n", "messages", "true", "false", "none", "loop", "v" };
const attrs = [_][]const u8{ "length", "k", "role", "content", "__class__", "missing", "upper", "items" };
const filters = [_][]const u8{
    "upper",             "lower",   "length",             "join",         "list",
    "string",            "int",     "float",              "default('d')", "tojson",
    "items",             "first",   "last",               "map('upper')", "selectattr('k', 'defined')",
    "safe",              "e",       "trim",               "indent(2)",    "batch(2)",
    "replace('a', 'b')", "xmlattr", "map(attribute='k')", "groupby('k')",
};
const ops = [_][]const u8{ "+", "-", "*", "/", "~", "==", "!=", "<", ">", "and", "or", "in" };
const literals = [_][]const u8{
    "hola",      " ",    "\n",  "<b>",   "</b>",    "<a href=\"", "\">", "<script>",
    "</script>", "<!--", "-->", "&amp;", "<style>", "</style>",   "x",
};
const fragments = [_][]const u8{
    "{{",        "}}",                    "{%",     "%}",       "{#",        "#}",          " ",
    "\n",        "if",                    "endif",  "else",     "for",       "in",          "endfor",
    "set",       "=",                     "macro",  "endmacro", "call",      "endcall",     "filter",
    "endfilter", "raw",                   "endraw", "x",        "xs",        "obj",         "s",
    "n",         "true",                  "false",  "none",     "loop",      "0",           "1",
    "-1",        "999999999999999999999", "'a'",    "\"b\"",    "'{{'",      "'\\n'",       ".",
    "[",         "]",                     "(",      ")",        "{",         "}",           ",",
    ":",         "|",                     "~",      "+",        "-",         "*",           "/",
    "%",         "upper",                 "length", "join",     "safe",      "e",           "tojson",
    "map",       "selectattr",            "attr",   "format",   "__class__", "__globals__", "namespace",
    "range",     "cycler",                "lipsum", "self",     "caller",    "varargs",     "kwargs",
};

fn appendInt(allocator: std.mem.Allocator, out: *std.ArrayList(u8), n: i64) !void {
    var tmp: [32]u8 = undefined;
    const lit = try std.fmt.bufPrint(&tmp, "{d}", .{n});
    try out.appendSlice(allocator, lit);
}

fn genExpr(rng: std.Random, allocator: std.mem.Allocator, out: *std.ArrayList(u8), depth: usize) !void {
    const choice = rng.uintLessThan(u8, if (depth >= 3) 3 else 10);
    switch (choice) {
        0 => try out.appendSlice(allocator, names[rng.uintLessThan(usize, names.len)]),
        1 => try appendInt(allocator, out, @as(i64, @intCast(rng.uintLessThan(u64, 10))) - 2),
        2 => try out.appendSlice(allocator, if (rng.boolean()) "'abc'" else "\"<x>&\\\"'\""),
        3 => {
            try out.appendSlice(allocator, "(");
            try genExpr(rng, allocator, out, depth + 1);
            try out.appendSlice(allocator, ")");
        },
        4 => {
            try genExpr(rng, allocator, out, depth + 1);
            try out.appendSlice(allocator, ".");
            try out.appendSlice(allocator, attrs[rng.uintLessThan(usize, attrs.len)]);
        },
        5 => {
            try genExpr(rng, allocator, out, depth + 1);
            try out.appendSlice(allocator, "[");
            try genExpr(rng, allocator, out, depth + 1);
            try out.appendSlice(allocator, "]");
        },
        6 => {
            try genExpr(rng, allocator, out, depth + 1);
            try out.appendSlice(allocator, "|");
            try out.appendSlice(allocator, filters[rng.uintLessThan(usize, filters.len)]);
        },
        7 => {
            try genExpr(rng, allocator, out, depth + 1);
            try out.append(allocator, ' ');
            try out.appendSlice(allocator, ops[rng.uintLessThan(usize, ops.len)]);
            try out.append(allocator, ' ');
            try genExpr(rng, allocator, out, depth + 1);
        },
        8 => {
            try out.appendSlice(allocator, "range(");
            try appendInt(allocator, out, @intCast(rng.uintLessThan(u64, 5)));
            try out.appendSlice(allocator, ")");
        },
        else => try out.appendSlice(allocator, "x"),
    }
}

fn genTemplate(rng: std.Random, allocator: std.mem.Allocator, out: *std.ArrayList(u8), depth: usize) !void {
    const parts = 1 + rng.uintLessThan(usize, 4);
    for (0..parts) |_| {
        switch (rng.uintLessThan(u8, if (depth >= 3) 3 else 8)) {
            0 => try out.appendSlice(allocator, literals[rng.uintLessThan(usize, literals.len)]),
            1 => {
                try out.appendSlice(allocator, "{{ ");
                try genExpr(rng, allocator, out, 0);
                try out.appendSlice(allocator, " }}");
            },
            2 => {
                try out.appendSlice(allocator, "{% set v = ");
                try genExpr(rng, allocator, out, 0);
                try out.appendSlice(allocator, " %}{{ v }}");
            },
            3 => {
                try out.appendSlice(allocator, "{% if ");
                try genExpr(rng, allocator, out, 0);
                try out.appendSlice(allocator, " %}");
                try genTemplate(rng, allocator, out, depth + 1);
                try out.appendSlice(allocator, "{% else %}");
                try genTemplate(rng, allocator, out, depth + 1);
                try out.appendSlice(allocator, "{% endif %}");
            },
            4 => {
                try out.appendSlice(allocator, "{% for i in ");
                try genExpr(rng, allocator, out, 0);
                try out.appendSlice(allocator, " %}");
                try genTemplate(rng, allocator, out, depth + 1);
                try out.appendSlice(allocator, "{% endfor %}");
            },
            5 => {
                try out.appendSlice(allocator, "{% macro m(a) %}");
                try genTemplate(rng, allocator, out, depth + 1);
                try out.appendSlice(allocator, "{% endmacro %}{{ m(1) }}");
            },
            6 => {
                try out.appendSlice(allocator, "{% filter upper %}");
                try genTemplate(rng, allocator, out, depth + 1);
                try out.appendSlice(allocator, "{% endfilter %}");
            },
            else => {
                try out.appendSlice(allocator, "{{ ");
                try genExpr(rng, allocator, out, 0);
                try out.appendSlice(allocator, " }}");
            },
        }
    }
}

fn randomFragments(rng: std.Random, allocator: std.mem.Allocator, out: *std.ArrayList(u8), max_parts: usize) !void {
    const parts = rng.uintLessThan(usize, max_parts);
    for (0..parts) |_| {
        try out.appendSlice(allocator, fragments[rng.uintLessThan(usize, fragments.len)]);
    }
}

fn renderNoCrash(allocator: std.mem.Allocator, src: []const u8, autoescape: jinja.escape.Autoescape) !void {
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    ctx.autoescape = autoescape;
    // Mantiene el fuzz rápido y acotado.
    ctx.limits.max_steps = 10_000;
    ctx.limits.max_arena_bytes = 8 * 1024 * 1024;

    var arr = [_]jinja.value.Value{ .{ .int = 1 }, .{ .int = 2 }, .{ .int = 3 } };
    try ctx.set("xs", .{ .array = &arr });
    try ctx.set("messages", .{ .array = &arr });
    try ctx.set("x", .{ .int = 7 });
    try ctx.set("n", .{ .int = 0 });
    try ctx.set("s", .{ .string = .{ .value = "<b>&\"'", .is_input = true } });
    try ctx.set("v", .{ .string = .{ .value = "data", .is_input = true } });

    var obj = std.StringHashMap(jinja.value.Value).init(allocator);
    defer obj.deinit();
    try obj.put("k", .{ .int = 42 });
    try obj.put("role", .{ .string = .{ .value = "user", .is_input = false } });
    try ctx.set("obj", .{ .object = obj });

    if (jinja.runtime.render(allocator, src, &ctx)) |out| {
        allocator.free(out);
    } else |_| {}
}

test "fuzz determinista: fragmentos aleatorios" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5EED_2026);
    const rng = prng.random();
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    for (0..300) |_| {
        buf.clearRetainingCapacity();
        try randomFragments(rng, allocator, &buf, 80);
        for ([_]jinja.escape.Autoescape{ .off, .html }) |ae| {
            try renderNoCrash(allocator, buf.items, ae);
        }
    }
}

test "fuzz determinista: plantillas gramaticales" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x6A1A_2026);
    const rng = prng.random();
    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    for (0..200) |_| {
        buf.clearRetainingCapacity();
        try genTemplate(rng, allocator, &buf, 0);
        for ([_]jinja.escape.Autoescape{ .off, .html }) |ae| {
            try renderNoCrash(allocator, buf.items, ae);
        }
    }
}

test "fuzz determinista: bytes aleatorios en lexer/parser" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xB17E_5000);
    const rng = prng.random();
    var buf: [256]u8 = undefined;
    for (0..300) |_| {
        const len = rng.uintLessThan(usize, buf.len);
        rng.bytes(buf[0..len]);
        const lr = jinja.lexer.tokenize(allocator, buf[0..len]) catch continue;
        defer lr.deinit();
        var pr = jinja.parser.parseFromLexer(allocator, lr) catch continue;
        defer pr.deinit();
        var ctx = jinja.runtime.Context.init(allocator);
        defer ctx.deinit();
        if (jinja.runtime.renderAst(allocator, pr.root, &ctx)) |out| {
            allocator.free(out);
        } else |_| {}
    }
}

fn isNameByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == ':' or c == '.' or c == '-';
}

test "fuzz determinista: HtmlContext escapa siempre '<'" {
    const allocator = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0xE5CA_9E00);
    const rng = prng.random();
    for (0..2000) |_| {
        var html = jinja.escape.HtmlContext{};
        var prefix: [64]u8 = undefined;
        const plen = rng.uintLessThan(usize, prefix.len);
        rng.bytes(prefix[0..plen]);
        html.feed(prefix[0..plen]);

        var data: [64]u8 = undefined;
        const dlen = rng.uintLessThan(usize, data.len);
        rng.bytes(data[0..dlen]);

        const state = html.state;
        const escaped = try html.escapeValue(allocator, data[0..dlen]);
        defer allocator.free(escaped);

        // Invariante global: el dato escapado nunca contiene '<'.
        try std.testing.expect(std.mem.indexOfScalar(u8, escaped, '<') == null);

        switch (state) {
            .attr_value_dq => try std.testing.expect(std.mem.indexOfScalar(u8, escaped, '"') == null),
            .attr_value_sq => try std.testing.expect(std.mem.indexOfScalar(u8, escaped, '\'') == null),
            .attr_value_unquoted, .before_attr_value => {
                for (escaped) |c| {
                    try std.testing.expect(!std.ascii.isWhitespace(c));
                    try std.testing.expect(c != '=' and c != '"' and c != '\'' and c != '`' and c != '>');
                }
            },
            .tag_open, .end_tag_open, .tag_name, .before_attr, .attr_name, .after_attr_name => {
                for (escaped) |c| try std.testing.expect(isNameByte(c));
                // Los nombres peligrosos quedan neutralizados con `data-`.
                try std.testing.expect(!std.ascii.startsWithIgnoreCase(escaped, "on"));
            },
            else => {},
        }
    }
}
