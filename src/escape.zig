//! Escapado consciente del contexto HTML para el modo opt-in.
//!
//! El texto literal de la plantilla es código de confianza y no se escapa.
//! Los valores del contexto sí: `HtmlContext` sigue el estado del marcado que
//! produce el render (texto, atributo, URL, `<script>`, `<style>`, comentario)
//! y elige el escaper adecuado para cada expresión.
//!
//! Límites conocidos (documentados, no silenciosos):
//! - No es un parser HTML completo: ante marcado malformado escapa de forma
//!   conservadora, pero el autor de la plantilla es de confianza.
//! - Dentro de `<script>`/`<style>` se escapa como fragmento de string: para
//!   datos en posición de código JS usa `|tojson`.
//! - `data:` URLs se bloquean siempre (también para imágenes).

const std = @import("std");

/// Modo de escapado de la salida de un render.
pub const Autoescape = enum { off, html };

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0b or c == 0x0c;
}

fn isNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == ':' or c == '.' or c == '-';
}

/// Nombres de atributo válidos para `xmlattr`: empiezan por letra o `_` y
/// solo contienen letras, dígitos, `_`, `:`, `.` o `-`.
pub fn isValidAttrName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name) |c| {
        if (!isNameChar(c)) return false;
    }
    return true;
}

/// `onclick`, `onerror`... (case-insensitive, como HTML).
pub fn isEventHandlerName(name: []const u8) bool {
    return name.len > 2 and std.ascii.eqlIgnoreCase(name[0..2], "on");
}

fn isUrlAttr(name: []const u8) bool {
    const url_attrs = [_][]const u8{
        "href",     "src",        "action",     "formaction", "cite",     "data",
        "poster",   "background", "xlink:href", "srcset",     "manifest", "ping",
        "longdesc", "usemap",     "profile",    "codebase",   "archive",  "classid",
    };
    for (url_attrs) |a| {
        if (std.ascii.eqlIgnoreCase(name, a)) return true;
    }
    return false;
}

fn hexNibble(n: u8) u8 {
    return "0123456789abcdef"[n & 0xf];
}

// ---- escapadores por contexto ----

/// Escapa para texto HTML (mismo conjunto que MarkupSafe): `& < > ' "`.
pub fn escapeHtml(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    for (s) |c| {
        switch (c) {
            '&' => try out.appendSlice(allocator, "&amp;"),
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            '\'' => try out.appendSlice(allocator, "&#39;"),
            '"' => try out.appendSlice(allocator, "&#34;"),
            else => try out.append(allocator, c),
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Valor de atributo entre comillas: el conjunto de HTML basta porque las
/// comillas también se escapan.
pub fn escapeAttrQuoted(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    return escapeHtml(allocator, s);
}

/// Valor de atributo sin comillas: además hay que neutralizar los caracteres
/// que terminan el valor o inician otro atributo.
pub fn escapeAttrUnquoted(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    for (s) |c| {
        switch (c) {
            '&' => try out.appendSlice(allocator, "&amp;"),
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            '\'' => try out.appendSlice(allocator, "&#39;"),
            '"' => try out.appendSlice(allocator, "&#34;"),
            ' ' => try out.appendSlice(allocator, "&#32;"),
            '\t' => try out.appendSlice(allocator, "&#9;"),
            '\n' => try out.appendSlice(allocator, "&#10;"),
            '\r' => try out.appendSlice(allocator, "&#13;"),
            0x0c => try out.appendSlice(allocator, "&#12;"),
            '=' => try out.appendSlice(allocator, "&#61;"),
            '`' => try out.appendSlice(allocator, "&#96;"),
            else => try out.append(allocator, c),
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Contenido de un comentario HTML: además de escapar el texto, `-` se
/// convierte en entidad para que no pueda cerrar el comentario (`-->`).
pub fn escapeComment(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    const html = try escapeHtml(allocator, s);
    defer allocator.free(html);
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    for (html) |c| {
        if (c == '-') {
            try out.appendSlice(allocator, "&#45;");
        } else {
            try out.append(allocator, c);
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Fragmento de string JS: no rompe comillas ni cierra `</script>`.
pub fn escapeJsString(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == 0xE2 and i + 2 < s.len and s[i + 1] == 0x80 and (s[i + 2] == 0xA8 or s[i + 2] == 0xA9)) {
            try out.appendSlice(allocator, if (s[i + 2] == 0xA8) "\\u2028" else "\\u2029");
            i += 2;
            continue;
        }
        switch (c) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\'' => try out.appendSlice(allocator, "\\'"),
            '"' => try out.appendSlice(allocator, "\\\""),
            '`' => try out.appendSlice(allocator, "\\x60"),
            '$' => try out.appendSlice(allocator, "\\x24"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            '<' => try out.appendSlice(allocator, "\\x3c"),
            '>' => try out.appendSlice(allocator, "\\x3e"),
            '&' => try out.appendSlice(allocator, "\\x26"),
            '=' => try out.appendSlice(allocator, "\\x3d"),
            '/' => try out.appendSlice(allocator, "\\/"),
            else => {
                if (c < 0x20 or c == 0x7f) {
                    const esc = [4]u8{ '\\', 'x', hexNibble(c >> 4), hexNibble(c) };
                    try out.appendSlice(allocator, &esc);
                } else {
                    try out.append(allocator, c);
                }
            },
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Fragmento CSS: todo lo que no sea alfanumérico, `_` o `-` se convierte en
/// un escape hexadecimal de CSS (`\3c `), que es inerte en posición de código.
pub fn escapeCss(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    for (s) |c| {
        if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-') {
            try out.append(allocator, c);
        } else {
            try out.append(allocator, '\\');
            if (c >> 4 != 0) try out.append(allocator, hexNibble(c >> 4));
            try out.append(allocator, hexNibble(c));
            try out.append(allocator, ' ');
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Nombre de atributo generado por una expresión dentro de una etiqueta:
/// se sanea el charset y se neutralizan nombres peligrosos (`on*`, `style`,
/// `srcdoc`) con prefijo `data-`.
pub fn escapeTagContext(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    for (s) |c| {
        try out.append(allocator, if (isNameChar(c)) c else '_');
    }
    const name = out.items;
    if (name.len == 0) return out.toOwnedSlice(allocator);
    const dangerous = isEventHandlerName(name) or
        std.ascii.eqlIgnoreCase(name, "style") or
        std.ascii.eqlIgnoreCase(name, "srcdoc");
    if (dangerous) {
        const prefixed = try std.fmt.allocPrint(allocator, "data-{s}", .{name});
        out.deinit(allocator);
        return prefixed;
    }
    return out.toOwnedSlice(allocator);
}

const allowed_schemes = [_][]const u8{
    "http", "https", "mailto", "tel",    "ftp",  "ftps",   "sms",  "irc",
    "ircs", "xmpp",  "geo",    "magnet", "news", "webcal", "feed", "bitcoin",
};

fn isAllowedScheme(scheme: []const u8) bool {
    if (scheme.len == 0) return true;
    for (allowed_schemes) |a| {
        if (std.mem.eql(u8, scheme, a)) return true;
    }
    return false;
}

/// ¿La URL usa un esquema peligroso? Normaliza espacios, controles y
/// mayúsculas como hacen los navegadores antes de decidir.
pub fn isDangerousUrl(s: []const u8) bool {
    const trimmed = std.mem.trim(u8, s, " \t\r\n\x0b\x0c");
    var scheme_buf: [32]u8 = undefined;
    var scheme_len: usize = 0;
    var has_scheme = false;
    for (trimmed) |c| {
        if (c == ':') {
            has_scheme = true;
            break;
        }
        if (c == '/' or c == '?' or c == '#') break;
        // Los navegadores ignoran controles y espacios dentro del esquema.
        if (c <= 0x20 or c == 0x7f) continue;
        if (scheme_len < scheme_buf.len) {
            scheme_buf[scheme_len] = std.ascii.toLower(c);
            scheme_len += 1;
        }
    }
    return has_scheme and !isAllowedScheme(scheme_buf[0..scheme_len]);
}

/// URL para `href`/`src`/...: esquemas no permitidos (`javascript:`, `data:`,
/// `file:`...) → `#`; después escapa como atributo entre comillas.
pub fn sanitizeUrl(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    return escapeAttrQuoted(allocator, if (isDangerousUrl(s)) "#" else s);
}

/// Neutraliza espacios en un valor de atributo SIN comillas: las entidades se
/// decodifican en el valor pero no terminan el atributo en el HTML.
fn escapeWhitespaceEntities(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    for (s) |c| {
        switch (c) {
            ' ' => try out.appendSlice(allocator, "&#32;"),
            '\t' => try out.appendSlice(allocator, "&#9;"),
            '\n' => try out.appendSlice(allocator, "&#10;"),
            '\r' => try out.appendSlice(allocator, "&#13;"),
            0x0c => try out.appendSlice(allocator, "&#12;"),
            else => try out.append(allocator, c),
        }
    }
    return out.toOwnedSlice(allocator);
}

// ---- máquina de estados HTML ----

pub const State = enum {
    data,
    tag_open,
    end_tag_open,
    tag_name,
    before_attr,
    attr_name,
    after_attr_name,
    before_attr_value,
    attr_value_dq,
    attr_value_sq,
    attr_value_unquoted,
    bang,
    comment,
    script,
    script_end,
    style,
    style_end,
    bogus,
};

fn isTagState(state: State) bool {
    return switch (state) {
        .tag_open, .end_tag_open, .tag_name, .before_attr, .attr_name, .after_attr_name => true,
        else => false,
    };
}

/// Sigue el estado del marcado que produce el render para elegir el escaper
/// de la siguiente expresión.
pub const HtmlContext = struct {
    state: State = .data,
    tag_buf: [32]u8 = undefined,
    tag_len: usize = 0,
    attr_buf: [32]u8 = undefined,
    attr_len: usize = 0,
    is_end_tag: bool = false,
    close_match: u8 = 0,
    dashes: u8 = 0,

    pub fn feed(self: *HtmlContext, text: []const u8) void {
        for (text) |c| self.feedChar(c);
    }

    fn tagName(self: *const HtmlContext) []const u8 {
        return self.tag_buf[0..self.tag_len];
    }

    fn attrName(self: *const HtmlContext) []const u8 {
        return self.attr_buf[0..self.attr_len];
    }

    fn beginTag(self: *HtmlContext, c: u8) void {
        self.tag_len = 0;
        self.appendTag(c);
        self.state = .tag_name;
    }

    fn appendTag(self: *HtmlContext, c: u8) void {
        if (self.tag_len < self.tag_buf.len) {
            self.tag_buf[self.tag_len] = std.ascii.toLower(c);
            self.tag_len += 1;
        }
    }

    fn beginAttr(self: *HtmlContext, c: u8) void {
        self.attr_len = 0;
        self.appendAttr(c);
    }

    fn appendAttr(self: *HtmlContext, c: u8) void {
        if (self.attr_len < self.attr_buf.len) {
            self.attr_buf[self.attr_len] = std.ascii.toLower(c);
            self.attr_len += 1;
        }
    }

    fn closeTag(self: *HtmlContext) void {
        if (!self.is_end_tag and std.mem.eql(u8, self.tagName(), "script")) {
            self.state = .script;
            self.close_match = 0;
        } else if (!self.is_end_tag and std.mem.eql(u8, self.tagName(), "style")) {
            self.state = .style;
            self.close_match = 0;
        } else {
            self.state = .data;
        }
        self.is_end_tag = false;
    }

    fn feedRaw(self: *HtmlContext, c: u8, comptime closing: []const u8, comptime end_state: State) void {
        if (self.close_match == 0) {
            if (c == '<') self.close_match = 1;
            return;
        }
        if (std.ascii.toLower(c) == closing[self.close_match]) {
            self.close_match += 1;
            if (self.close_match == closing.len) {
                self.state = end_state;
                self.close_match = 0;
            }
        } else {
            self.close_match = if (c == '<') 1 else 0;
        }
    }

    fn feedChar(self: *HtmlContext, c: u8) void {
        switch (self.state) {
            .data => {
                if (c == '<') self.state = .tag_open;
            },
            .tag_open => {
                if (c == '/') {
                    self.is_end_tag = true;
                    self.state = .end_tag_open;
                } else if (c == '!') {
                    self.state = .bang;
                    self.dashes = 0;
                } else if (c == '?') {
                    self.state = .bogus;
                } else if (std.ascii.isAlphabetic(c)) {
                    self.is_end_tag = false;
                    self.beginTag(c);
                } else {
                    self.state = .data;
                }
            },
            .end_tag_open => {
                if (std.ascii.isAlphabetic(c)) self.beginTag(c) else self.state = .data;
            },
            .tag_name => {
                if (isSpace(c)) {
                    self.state = .before_attr;
                } else if (c == '>') {
                    self.closeTag();
                } else if (c == '/') {
                    self.state = .before_attr;
                } else {
                    self.appendTag(c);
                }
            },
            .before_attr => {
                if (isSpace(c) or c == '/') {
                    // sigue
                } else if (c == '>') {
                    self.closeTag();
                } else {
                    self.beginAttr(c);
                    self.state = .attr_name;
                }
            },
            .attr_name => {
                if (isSpace(c)) {
                    self.state = .after_attr_name;
                } else if (c == '=') {
                    self.state = .before_attr_value;
                } else if (c == '>') {
                    self.closeTag();
                } else if (c == '/') {
                    self.state = .before_attr;
                } else {
                    self.appendAttr(c);
                }
            },
            .after_attr_name => {
                if (isSpace(c)) {
                    // sigue
                } else if (c == '=') {
                    self.state = .before_attr_value;
                } else if (c == '>') {
                    self.closeTag();
                } else if (c == '/') {
                    self.state = .before_attr;
                } else {
                    self.beginAttr(c);
                    self.state = .attr_name;
                }
            },
            .before_attr_value => {
                if (isSpace(c)) {
                    // sigue
                } else if (c == '"') {
                    self.state = .attr_value_dq;
                } else if (c == '\'') {
                    self.state = .attr_value_sq;
                } else if (c == '>') {
                    self.closeTag();
                } else {
                    self.state = .attr_value_unquoted;
                }
            },
            .attr_value_dq => {
                if (c == '"') self.state = .before_attr;
            },
            .attr_value_sq => {
                if (c == '\'') self.state = .before_attr;
            },
            .attr_value_unquoted => {
                if (isSpace(c)) {
                    self.state = .before_attr;
                } else if (c == '>') {
                    self.closeTag();
                }
            },
            .bang => {
                if (c == '-') {
                    self.dashes += 1;
                    if (self.dashes >= 2) self.state = .comment;
                } else if (c == '>') {
                    self.state = .data;
                } else {
                    self.dashes = 0;
                }
            },
            .comment => {
                if (c == '-') {
                    self.dashes += 1;
                } else if (c == '>' and self.dashes >= 2) {
                    self.state = .data;
                    self.dashes = 0;
                } else {
                    self.dashes = 0;
                }
            },
            .script => self.feedRaw(c, "</script", .script_end),
            .script_end => {
                if (c == '>') {
                    self.state = .data;
                } else if (isSpace(c) or c == '/') {
                    // sigue dentro del cierre
                } else {
                    self.state = .script;
                    self.close_match = if (c == '<') 1 else 0;
                }
            },
            .style => self.feedRaw(c, "</style", .style_end),
            .style_end => {
                if (c == '>') {
                    self.state = .data;
                } else if (isSpace(c) or c == '/') {
                    // sigue dentro del cierre
                } else {
                    self.state = .style;
                    self.close_match = if (c == '<') 1 else 0;
                }
            },
            .bogus => {
                if (c == '>') self.state = .data;
            },
        }
    }

    /// Escapa un valor según el contexto actual. Si la expresión cae en la
    /// zona de nombre de etiqueta/atributo, el nombre saneado se vuelve a
    /// alimentar a la máquina de estados (así `href="{{ x }}"` reconoce `href`).
    pub fn escapeValue(self: *HtmlContext, allocator: std.mem.Allocator, v: []const u8) ![]u8 {
        const out = try self.escape(allocator, v);
        if (isTagState(self.state)) self.feed(out);
        return out;
    }

    fn escape(self: *HtmlContext, allocator: std.mem.Allocator, v: []const u8) ![]u8 {
        return switch (self.state) {
            .data, .bogus, .bang => escapeHtml(allocator, v),
            .comment => escapeComment(allocator, v),
            .script, .script_end => escapeJsString(allocator, v),
            .style, .style_end => escapeCss(allocator, v),
            .attr_value_dq, .attr_value_sq => self.escapeAttrValue(allocator, v, false),
            .attr_value_unquoted, .before_attr_value => self.escapeAttrValue(allocator, v, true),
            .tag_open, .end_tag_open, .tag_name, .before_attr, .attr_name, .after_attr_name => escapeTagContext(allocator, v),
        };
    }

    fn escapeAttrValue(self: *HtmlContext, allocator: std.mem.Allocator, v: []const u8, unquoted: bool) ![]u8 {
        const attr = self.attrName();
        if (isUrlAttr(attr)) {
            const url = if (isDangerousUrl(v)) "#" else v;
            return if (unquoted) escapeAttrUnquoted(allocator, url) else escapeAttrQuoted(allocator, url);
        }
        if (isEventHandlerName(attr)) {
            const js = try escapeJsString(allocator, v);
            if (!unquoted) return js;
            defer allocator.free(js);
            return escapeWhitespaceEntities(allocator, js);
        }
        if (std.ascii.eqlIgnoreCase(attr, "style")) {
            const css = try escapeCss(allocator, v);
            if (!unquoted) return css;
            defer allocator.free(css);
            return escapeWhitespaceEntities(allocator, css);
        }
        return if (unquoted) escapeAttrUnquoted(allocator, v) else escapeAttrQuoted(allocator, v);
    }
};

// ---- tests ----

test "escape: html y atributos" {
    const a = std.testing.allocator;
    const h = try escapeHtml(a, "<a href=\"x\">&'");
    defer a.free(h);
    try std.testing.expectEqualStrings("&lt;a href=&#34;x&#34;&gt;&amp;&#39;", h);

    const uq = try escapeAttrUnquoted(a, "a b=c`");
    defer a.free(uq);
    try std.testing.expectEqualStrings("a&#32;b&#61;c&#96;", uq);
}

test "escape: url bloquea esquemas peligrosos" {
    const a = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "javascript:alert(1)", "#" },
        .{ "JaVaScRiPt:alert(1)", "#" },
        .{ "java\tscript:alert(1)", "#" },
        .{ " javascript:alert(1)", "#" },
        .{ "data:text/html,<script>", "#" },
        .{ "file:///etc/passwd", "#" },
        .{ "https://ok/?a=1&b=2", "https://ok/?a=1&amp;b=2" },
        .{ "/relative/path", "/relative/path" },
        .{ "#frag", "#frag" },
        .{ "//host/path", "//host/path" },
        .{ "mailto:x@y", "mailto:x@y" },
    };
    for (cases) |c| {
        const out = try sanitizeUrl(a, c[0]);
        defer a.free(out);
        try std.testing.expectEqualStrings(c[1], out);
    }
}

test "escape: js, css y comentario" {
    const a = std.testing.allocator;
    const js = try escapeJsString(a, "\"</script>");
    defer a.free(js);
    try std.testing.expectEqualStrings("\\\"\\x3c\\/script\\x3e", js);

    const css = try escapeCss(a, "1;}");
    defer a.free(css);
    try std.testing.expectEqualStrings("1\\3b \\7d ", css);

    const com = try escapeComment(a, "-->x");
    defer a.free(com);
    try std.testing.expectEqualStrings("&#45;&#45;&gt;x", com);
}

test "escape: nombre de atributo dinámico" {
    const a = std.testing.allocator;
    const on = try escapeTagContext(a, "onclick=alert(1)");
    defer a.free(on);
    try std.testing.expectEqualStrings("data-onclick_alert_1_", on);

    const cls = try escapeTagContext(a, "class");
    defer a.free(cls);
    try std.testing.expectEqualStrings("class", cls);

    const style = try escapeTagContext(a, "style");
    defer a.free(style);
    try std.testing.expectEqualStrings("data-style", style);
}

test "escape: contexto sigue el marcado" {
    var ctx = HtmlContext{};
    ctx.feed("<a href=\"");
    try std.testing.expectEqual(State.attr_value_dq, ctx.state);
    const a = std.testing.allocator;
    const url = try ctx.escapeValue(a, "javascript:alert(1)");
    defer a.free(url);
    try std.testing.expectEqualStrings("#", url);

    ctx = .{};
    ctx.feed("<div title=\"");
    const attr = try ctx.escapeValue(a, "\"><script>");
    defer a.free(attr);
    try std.testing.expectEqualStrings("&#34;&gt;&lt;script&gt;", attr);

    ctx = .{};
    ctx.feed("<script>var x = \"");
    try std.testing.expectEqual(State.script, ctx.state);
    const js = try ctx.escapeValue(a, "\";alert(1)//");
    defer a.free(js);
    try std.testing.expectEqualStrings("\\\";alert(1)\\/\\/", js);

    ctx = .{};
    ctx.feed("<style>a { color: ");
    try std.testing.expectEqual(State.style, ctx.state);
    const css = try ctx.escapeValue(a, "red");
    defer a.free(css);
    try std.testing.expectEqualStrings("red", css);
}
