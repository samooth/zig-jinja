//! Modo opt-in de autoescape HTML y tipo `markup` (SafeString).
//!
//! La plantilla es código de confianza: su texto literal no se escapa. Los
//! valores del contexto sí, según el contexto del marcado (texto, atributo,
//! URL, script, style, comentario).

const std = @import("std");
const jinja = @import("jinja");

fn S(s: []const u8) jinja.value.Value {
    return .{ .string = .{ .value = s, .is_input = false } };
}

fn expectHtml(src: []const u8, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    ctx.autoescape = .html;
    const out = try jinja.runtime.render(allocator, src, &ctx);
    defer allocator.free(out);
    try std.testing.expectEqualStrings(expected, out);
}

fn expectHtmlValue(src: []const u8, name: []const u8, val: jinja.value.Value, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    ctx.autoescape = .html;
    try ctx.set(name, val);
    const out = try jinja.runtime.render(allocator, src, &ctx);
    defer allocator.free(out);
    try std.testing.expectEqualStrings(expected, out);
}

test "autoescape: desactivado por defecto" {
    const allocator = std.testing.allocator;
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    const out = try jinja.runtime.render(allocator, "{{ '<b>' }}", &ctx);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("<b>", out);
}

test "html: texto escapado, plantilla literal intacta" {
    try expectHtmlValue("<p>{{ v }}</p>", "v", S("<b>\"x\"&</b>"), "<p>&lt;b&gt;&#34;x&#34;&amp;&lt;/b&gt;</p>");
    try expectHtml("<b>{{ 1 }}</b>", "<b>1</b>");
}

test "markup: tipo propio, no un booleano" {
    // `safe` produce markup; `e` escapa y produce markup; son idempotentes.
    try expectHtml("{{ '<b>'|safe }}", "<b>");
    try expectHtml("{{ '<b>'|e }}", "&lt;b&gt;");
    try expectHtml("{{ '<b>'|e|safe }}", "&lt;b&gt;");
    try expectHtml("{{ '<b>'|safe|e }}", "<b>");
    try expectHtml("{% set x = '<b>'|safe %}{{ x }}", "<b>");
    // La marca no se hereda de un string normal.
    try expectHtml("{% set x = '<b>' %}{{ x }}", "&lt;b&gt;");
}

test "markup: el host decide qué es seguro" {
    const allocator = std.testing.allocator;
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    ctx.autoescape = .html;
    try ctx.set("s", S("<b>"));
    try ctx.set("m", .{ .markup = .{ .value = "<b>", .is_input = false } });
    const out = try jinja.runtime.render(allocator, "{{ s }}|{{ m }}", &ctx);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("&lt;b&gt;|<b>", out);
}

test "atributos: comillas, sin comillas y nombre inyectado" {
    try expectHtmlValue("<div title=\"{{ v }}\">", "v", S("\"><script>"), "<div title=\"&#34;&gt;&lt;script&gt;\">");
    try expectHtmlValue("<div title={{ v }}>", "v", S("a b"), "<div title=a&#32;b>");
    // En posición de nombre no puede aparecer un atributo nuevo ni un evento.
    try expectHtmlValue("<div {{ v }}>", "v", S("onclick=alert(1)"), "<div data-onclick_alert_1_>");
    try expectHtml("<div {{ 'class' }}>", "<div class>");
    // Un nombre de atributo generado se reconoce para el contexto del valor.
    try expectHtml("<div {{ 'href' }}=\"{{ 'javascript:alert(1)' }}\">", "<div href=\"#\">");
}

test "atributos sin comillas: el valor no termina el atributo" {
    try expectHtmlValue("<a href={{ u }}>", "u", S("https://x/ onclick=x"), "<a href=https://x/&#32;onclick&#61;x>");
    try expectHtmlValue("<div onclick={{ v }}>", "v", S("alert(1) x"), "<div onclick=alert(1)&#32;x>");
}

test "url: esquemas peligrosos bloqueados" {
    try expectHtmlValue("<a href=\"{{ u }}\">{{ u }}</a>", "u", S("javascript:alert(1)"), "<a href=\"#\">javascript:alert(1)</a>");
    try expectHtmlValue("<a href=\"{{ u }}\">x</a>", "u", S("java\tscript:alert(1)"), "<a href=\"#\">x</a>");
    try expectHtml("<img src=\"{{ 'data:text/html,x' }}\">", "<img src=\"#\">");
    try expectHtml("<a href=\"{{ 'https://x/?a=1&b=2' }}\">x</a>", "<a href=\"https://x/?a=1&amp;b=2\">x</a>");
}

test "script: no rompe el string ni cierra la etiqueta" {
    try expectHtmlValue(
        "<script>var x = \"{{ v }}\";</script>",
        "v",
        S("\";alert(1)//"),
        "<script>var x = \"\\\";alert(1)\\/\\/\";</script>",
    );
    try expectHtmlValue(
        "<script>var x = \"{{ v }}\";</script>",
        "v",
        S("</script>"),
        "<script>var x = \"\\x3c\\/script\\x3e\";</script>",
    );
}

test "style: escape CSS inerte" {
    const allocator = std.testing.allocator;
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    ctx.autoescape = .html;
    try ctx.set("v", S("red;}</style><script>alert(1)</script>"));
    const out = try jinja.runtime.render(allocator, "<style>.x { color: {{ v }}; }</style>", &ctx);
    defer allocator.free(out);
    // No hay forma de cerrar el style ni de abrir una etiqueta.
    try std.testing.expect(std.mem.indexOf(u8, out, "</style><script>") == null);
    try std.testing.expect(std.mem.startsWith(u8, out, "<style>.x { color: red"));
}

test "comentario: no se puede cerrar antes de tiempo" {
    try expectHtmlValue("<!-- {{ v }} -->", "v", S("--><script>"), "<!-- &#45;&#45;&gt;&lt;script&gt; -->");
}

test "xmlattr: valida claves y escapa valores" {
    try expectHtml("{{ {'class': '<x>'}|xmlattr }}", " class=\"&lt;x&gt;\"");
    try expectHtml("{{ {'data-x': 'a\"b'}|xmlattr }}", " data-x=\"a&#34;b\"");
    // Event handlers nunca se emiten; valores none/undefined se omiten.
    try expectHtml("{{ {'onclick': 'x'}|xmlattr }}", "");
    try expectHtml("{{ {'x': none, 'y': undefined}|xmlattr }}", "");
    // Claves inválidas fallan cerrado (sin espacios, comillas, /, >, =).
    try expectHtml("{{ {'a b': 1}|xmlattr }}", "");
    try expectHtml("{{ {'a\"b': 1}|xmlattr }}", "");
    try expectHtml("{{ {'a/b': 1}|xmlattr }}", "");
    // En una etiqueta se integra con el contexto.
    try expectHtml("<div{{ {'x': 1}|xmlattr }}>", "<div x=\"1\">");
}

test "macro y captura de set son markup ya renderizado" {
    try expectHtml(
        "{% macro m(v) %}<i>{{ v }}</i>{% endmacro %}{{ m('<x>') }}",
        "<i>&lt;x&gt;</i>",
    );
    try expectHtml(
        "{% set x %}<b>{{ '<x>' }}</b>{% endset %}{{ x }}",
        "<b>&lt;x&gt;</b>",
    );
}

test "operaciones de string no propagan la marca (conservador)" {
    // `upper` devuelve texto plano: se vuelve a escapar.
    try expectHtml("{{ '<b>'|safe|upper }}", "&lt;B&gt;");
}
