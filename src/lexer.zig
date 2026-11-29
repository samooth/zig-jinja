//! Jinja2 lexer for zig-jinja.
//!
//! Los tokens son **vistas** sobre un único buffer de source normalizado: no
//! se hace `dupe` por token. Las cadenas con escapes son la única excepción y
//! se asignan en un `ArenaAllocator` contenido en `LexerResult`, que se libera
//! de una vez en `deinit`.
//!
//! Cada token expone posición (`pos`, `line`, `column`, `loc`) para poder
//! producir diagnósticos `archivo:línea:columna`, y la keyword reconocida
//! mediante un `StaticStringMap` construido en comptime.

const std = @import("std");

pub const TokenType = enum {
    eof,
    text,
    numeric_literal,
    string_literal,
    identifier,
    equals,
    open_paren,
    close_paren,
    open_statement,
    close_statement,
    open_expression,
    close_expression,
    open_square_bracket,
    close_square_bracket,
    open_curly_bracket,
    close_curly_bracket,
    comma,
    dot,
    colon,
    pipe,
    additive_binary_operator,
    multiplicative_binary_operator,
    comparison_binary_operator,
    unary_operator,
    comment,
};

/// Palabras reservadas de Jinja reconocidas durante la tokenización.
/// Los nombres en mayúsculas evitan colisionar con keywords de Zig.
pub const Keyword = enum {
    SET,
    IF,
    ELIF,
    ELSE,
    ENDIF,
    MACRO,
    ENDMACRO,
    FOR,
    ENDFOR,
    BREAK,
    CONTINUE,
    CALL,
    ENDCALL,
    FILTER,
    ENDFILTER,
    WITH,
    ENDWITH,
    BLOCK,
    ENDBLOCK,
    EXTENDS,
    INCLUDE,
    IMPORT,
    FROM,
    RAW,
    ENDRAW,
    GENERATION,
    ENDGENERATION,
    IN,
    NOT,
    IS,
    AND,
    OR,
    NONE,
    TRUE,
    FALSE,
};

/// Tabla de keywords compilada en tiempo de compilación: `O(1)` por
/// identificador, frente a la cadena de `std.mem.eql` que había en el parser.
pub const keywords = std.StaticStringMap(Keyword).initComptime(.{
    .{ "set", .SET },
    .{ "if", .IF },
    .{ "elif", .ELIF },
    .{ "else", .ELSE },
    .{ "endif", .ENDIF },
    .{ "macro", .MACRO },
    .{ "endmacro", .ENDMACRO },
    .{ "for", .FOR },
    .{ "endfor", .ENDFOR },
    .{ "break", .BREAK },
    .{ "continue", .CONTINUE },
    .{ "call", .CALL },
    .{ "endcall", .ENDCALL },
    .{ "filter", .FILTER },
    .{ "endfilter", .ENDFILTER },
    .{ "with", .WITH },
    .{ "endwith", .ENDWITH },
    .{ "block", .BLOCK },
    .{ "endblock", .ENDBLOCK },
    .{ "extends", .EXTENDS },
    .{ "include", .INCLUDE },
    .{ "import", .IMPORT },
    .{ "from", .FROM },
    .{ "raw", .RAW },
    .{ "endraw", .ENDRAW },
    .{ "generation", .GENERATION },
    .{ "endgeneration", .ENDGENERATION },
    .{ "in", .IN },
    .{ "not", .NOT },
    .{ "is", .IS },
    .{ "and", .AND },
    .{ "or", .OR },
    .{ "none", .NONE },
    .{ "None", .NONE },
    .{ "null", .NONE },
    .{ "true", .TRUE },
    .{ "True", .TRUE },
    .{ "false", .FALSE },
    .{ "False", .FALSE },
});

/// Rango `[start, end)` del token dentro del source normalizado.
pub const Loc = struct {
    start: usize = 0,
    end: usize = 0,
};

pub const Token = struct {
    t: TokenType,
    /// Vista sobre el source (o sobre la arena, si la cadena tenía escapes).
    /// El llamador NO debe liberarla: `LexerResult.deinit` se encarga.
    value: []const u8,
    pos: usize,
    /// 1-indexed. Campo nuevo, con valor por defecto para no romper_API.
    line: usize = 1,
    /// 1-indexed.
    column: usize = 1,
    loc: Loc = .{},
    keyword: ?Keyword = null,

    pub fn dump(self: Token) void {
        std.debug.print("{s} \"{s}\" @{d}:{d}\n", .{ @tagName(self.t), self.value, self.line, self.column });
    }
};

pub const LexerResult = struct {
    tokens: []Token,
    /// Slice normalizado (sin CRLF ni '\n' final) sobre `owned_source`.
    source: []const u8,
    /// Buffer ORIGINAL de `dupe`: la normalización recorta `source`, pero el
    /// free debe usar la longitud asignada. Dos campos, no uno.
    owned_source: []u8,
    allocator: std.mem.Allocator,
    /// Solo para las cadenas con escapes; se libera entera en `deinit`.
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *const LexerResult) void {
        self.allocator.free(self.tokens);
        self.allocator.free(self.owned_source);
        var arena = self.arena;
        arena.deinit();
    }
};

pub const LexerException = error{
    UnexpectedChar,
    UnexpectedEof,
    UnknownEscape,
    MissingCommentEnd,
};

/// Delimitadores y operadores, indexados por longitud. Se prueba primero la
/// longitud 3 ({%- , -%} , {{- , -}}) para que las variantes con `-` ganen a
/// las simples, igual que hacía el recorrido ordenado anterior.
const token_map = std.StaticStringMap(TokenType).initComptime(.{
    .{ "{%-", .open_statement },
    .{ "-%}", .close_statement },
    .{ "{{-", .open_expression },
    .{ "-}}", .close_expression },
    .{ "{%", .open_statement },
    .{ "%}", .close_statement },
    .{ "{{", .open_expression },
    .{ "}}", .close_expression },
    .{ "(", .open_paren },
    .{ ")", .close_paren },
    .{ "{", .open_curly_bracket },
    .{ "}", .close_curly_bracket },
    .{ "[", .open_square_bracket },
    .{ "]", .close_square_bracket },
    .{ ",", .comma },
    .{ ".", .dot },
    .{ ":", .colon },
    .{ "|", .pipe },
    .{ "<=", .comparison_binary_operator },
    .{ ">=", .comparison_binary_operator },
    .{ "==", .comparison_binary_operator },
    .{ "!=", .comparison_binary_operator },
    .{ "<", .comparison_binary_operator },
    .{ ">", .comparison_binary_operator },
    .{ "+", .additive_binary_operator },
    .{ "-", .additive_binary_operator },
    .{ "~", .additive_binary_operator },
    .{ "*", .multiplicative_binary_operator },
    .{ "/", .multiplicative_binary_operator },
    .{ "%", .multiplicative_binary_operator },
    .{ "=", .equals },
});

const Mapping = struct { typ: TokenType, len: usize };

fn matchToken(src: []const u8, pos: usize) ?Mapping {
    inline for (.{ @as(usize, 3), @as(usize, 2), @as(usize, 1) }) |len| {
        if (pos + len <= src.len) {
            if (token_map.get(src[pos .. pos + len])) |typ| {
                return .{ .typ = typ, .len = len };
            }
        }
    }
    return null;
}

/// Traduce desplazamientos a línea/columna avanzando como máximo `source.len`
/// bytes en total durante toda la tokenización.
const LocTracker = struct {
    source: []const u8,
    cursor: usize = 0,
    line: usize = 1,
    column: usize = 1,

    fn at(self: *LocTracker, pos: usize) struct { line: usize, column: usize } {
        while (self.cursor < pos and self.cursor < self.source.len) : (self.cursor += 1) {
            if (self.source[self.cursor] == '\n') {
                self.line += 1;
                self.column = 1;
            } else {
                self.column += 1;
            }
        }
        return .{ .line = self.line, .column = self.column };
    }
};

fn emit(
    tokens: *std.ArrayList(Token),
    allocator: std.mem.Allocator,
    tracker: *LocTracker,
    typ: TokenType,
    pos: usize,
    value: []const u8,
    loc_start: usize,
    loc_end: usize,
) !void {
    const lc = tracker.at(loc_start);
    try tokens.append(allocator, .{
        .t = typ,
        .value = value,
        .pos = pos,
        .line = lc.line,
        .column = lc.column,
        .loc = .{ .start = loc_start, .end = loc_end },
        .keyword = if (typ == .identifier) keywords.get(value) else null,
    });
}

pub fn tokenize(allocator: std.mem.Allocator, source: []const u8) !LexerResult {
    const owned_source = try allocator.dupe(u8, source);
    errdefer allocator.free(owned_source);
    var src: []u8 = owned_source;

    {
        var i: usize = 0;
        while (i < src.len) {
            if (src[i] == '\r') {
                if (i + 1 < src.len and src[i + 1] == '\n') {
                    std.mem.copyForwards(u8, src[i..], src[i + 1 ..]);
                    src = src[0 .. src.len - 1];
                } else {
                    src[i] = '\n';
                }
            }
            i += 1;
        }
    }

    if (src.len > 0 and src[src.len - 1] == '\n') {
        src = src[0 .. src.len - 1];
    }

    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    var tokens = std.ArrayList(Token).empty;
    errdefer tokens.deinit(allocator);
    try tokens.ensureTotalCapacity(allocator, source.len / 4 + 8);

    var tracker = LocTracker{ .source = src };
    var pos: usize = 0;
    const n = src.len;

    const isWord = struct {
        fn f(c: u8) bool {
            return std.ascii.isAlphanumeric(c) or c == '_';
        }
    }.f;

    const isDigit = struct {
        fn f(c: u8) bool {
            return c >= '0' and c <= '9';
        }
    }.f;

    var curly_depth: usize = 0;
    var last_token_type: TokenType = .close_statement;
    // Set when a close tag ended with '-': the next text token is lstripped.
    var strip_next_text: bool = false;

    while (pos < n) {
        if (last_token_type == .close_statement or
            last_token_type == .close_expression or
            last_token_type == .comment)
        {
            const start = pos;
            var end = start;
            while (pos < n) {
                if (src[pos] == '{' and pos + 1 < n and
                    (src[pos + 1] == '%' or src[pos + 1] == '{' or src[pos + 1] == '#'))
                {
                    break;
                }
                end = pos + 1;
                pos += 1;
            }

            // Un `-}}` / `-%}` recorta el texto que sigue: solo ajustamos el
            // slice, sin asignar ni copiar.
            var loc_start = start;
            var text: []const u8 = src[start..end];
            if (strip_next_text and text.len > 0) {
                text = std.mem.trimStart(u8, text, " \t\r\n");
                loc_start = end - text.len;
            }
            if (text.len > 0) {
                try emit(&tokens, allocator, &tracker, .text, start, text, loc_start, end);
            }
            if (pos >= n) break;

            if (src[pos] == '{' and pos + 1 < n and src[pos + 1] == '#') {
                pos += 2;
                const comment_start = pos;
                while (pos + 1 < n and !(src[pos] == '#' and src[pos + 1] == '}')) {
                    pos += 1;
                }
                if (pos + 1 >= n) return error.MissingCommentEnd;
                const comment = src[comment_start..pos];
                try emit(&tokens, allocator, &tracker, .comment, comment_start, comment, comment_start, pos);
                pos += 2;
                last_token_type = .comment;
                continue;
            }
        }

        while (pos < n and (src[pos] == ' ' or src[pos] == '\t' or src[pos] == '\n' or src[pos] == '\r')) {
            pos += 1;
        }
        if (pos >= n) break;

        const ch = src[pos];

        // Unary + / - handling (reference: llama.cpp lexer)
        if ((ch == '-' or ch == '+') and
            !(last_token_type == .identifier or last_token_type == .numeric_literal or
                last_token_type == .string_literal or last_token_type == .close_paren or
                last_token_type == .close_square_bracket or last_token_type == .close_curly_bracket))
        {
            const unary_ctx = last_token_type == .open_statement or last_token_type == .open_expression or
                last_token_type == .open_paren or last_token_type == .open_square_bracket or
                last_token_type == .open_curly_bracket or last_token_type == .comma or
                last_token_type == .colon or last_token_type == .pipe or
                last_token_type == .equals or last_token_type == .additive_binary_operator or
                last_token_type == .multiplicative_binary_operator or last_token_type == .comparison_binary_operator or
                last_token_type == .unary_operator;
            if (unary_ctx) {
                const start = pos;
                pos += 1;
                var num_end = pos;
                while (num_end < n and ((src[num_end] >= '0' and src[num_end] <= '9') or src[num_end] == '.')) : (num_end += 1) {}
                if (num_end > pos) {
                    // El signo ya está en el source: basta con extender el slice.
                    try emit(&tokens, allocator, &tracker, .numeric_literal, start, src[start..num_end], start, num_end);
                    pos = num_end;
                    last_token_type = .numeric_literal;
                    continue;
                }
                try emit(&tokens, allocator, &tracker, .unary_operator, start, src[start .. start + 1], start, start + 1);
                last_token_type = .unary_operator;
                continue;
            }
        }

        if (matchToken(src, pos)) |m| {
            var typ = m.typ;
            var len = m.len;
            // Dentro de un objeto JSON, `}}` cierra dos llaves: se tokeniza
            // como dos `}` sueltos, igual que en el recorrido orden original.
            if (m.len == 2 and m.typ == .close_expression and curly_depth > 0) {
                typ = .close_curly_bracket;
                len = 1;
            }

            if (m.typ == .close_expression or m.typ == .close_statement) {
                strip_next_text = m.len == 3;
            } else if (m.typ == .open_expression or m.typ == .open_statement) {
                if (m.len == 3) {
                    strip_next_text = false;
                    if (tokens.items.len > 0 and tokens.items[tokens.items.len - 1].t == .text) {
                        const last = &tokens.items[tokens.items.len - 1];
                        const trimmed = std.mem.trimEnd(u8, last.value, " \t\r\n");
                        last.value = trimmed;
                        last.loc.end = last.loc.start + trimmed.len;
                    }
                }
            }
            if (typ == .open_expression) {
                curly_depth = 0;
            } else if (typ == .open_curly_bracket) {
                curly_depth += 1;
            } else if (typ == .close_curly_bracket) {
                if (curly_depth > 0) curly_depth -= 1;
            }

            try emit(&tokens, allocator, &tracker, typ, pos, src[pos .. pos + len], pos, pos + len);
            pos += len;
            last_token_type = typ;
            continue;
        }

        if (ch == '\'' or ch == '"') {
            const quote = ch;
            pos += 1;
            const str_start = pos;
            var buf = std.ArrayList(u8).empty;
            defer buf.deinit(allocator);
            var has_escapes = false;
            while (pos < n and src[pos] != quote) {
                if (src[pos] == '\\' and pos + 1 < n) {
                    has_escapes = true;
                    const esc = src[pos + 1];
                    const known = switch (esc) {
                        'n', 'r', 't', '\\', '\'', '"', '0', '/', 'b', 'f' => true,
                        else => false,
                    };
                    // Los escapes desconocidos se conservan tal cual (`\x`).
                    if (!known) try buf.append(allocator, '\\');
                    const unescaped: u8 = switch (esc) {
                        'n' => '\n',
                        'r' => '\r',
                        't' => '\t',
                        '\\' => '\\',
                        '\'' => '\'',
                        '"' => '"',
                        '0' => 0,
                        '/' => '/',
                        'b' => 0x08,
                        'f' => 0x0C,
                        else => esc,
                    };
                    try buf.append(allocator, unescaped);
                    pos += 2;
                    continue;
                }
                try buf.append(allocator, src[pos]);
                pos += 1;
            }
            if (pos >= n) return error.UnexpectedEof;

            const value = if (has_escapes)
                try arena.allocator().dupe(u8, buf.items)
            else
                src[str_start..pos];
            try emit(&tokens, allocator, &tracker, .string_literal, str_start, value, str_start, pos);
            pos += 1;
            last_token_type = .string_literal;
            continue;
        }

        if (isDigit(ch)) {
            const num_start = pos;
            while (pos < n and isDigit(src[pos])) pos += 1;
            if (pos < n and src[pos] == '.' and pos + 1 < n and isDigit(src[pos + 1])) {
                pos += 1;
                while (pos < n and isDigit(src[pos])) pos += 1;
            }
            try emit(&tokens, allocator, &tracker, .numeric_literal, num_start, src[num_start..pos], num_start, pos);
            last_token_type = .numeric_literal;
            continue;
        }

        if (isWord(ch)) {
            const id_start = pos;
            while (pos < n and isWord(src[pos])) pos += 1;
            try emit(&tokens, allocator, &tracker, .identifier, id_start, src[id_start..pos], id_start, pos);
            last_token_type = .identifier;
            continue;
        }

        return error.UnexpectedChar;
    }

    try emit(&tokens, allocator, &tracker, .eof, pos, "", pos, pos);

    return LexerResult{
        .tokens = try tokens.toOwnedSlice(allocator),
        .source = src,
        .owned_source = owned_source,
        .allocator = allocator,
        .arena = arena,
    };
}

test "lexer: basic text" {
    const allocator = std.testing.allocator;
    const res = try tokenize(allocator, "Hello world");
    defer res.deinit();
    try std.testing.expectEqual(@as(usize, 2), res.tokens.len);
    try std.testing.expectEqual(TokenType.text, res.tokens[0].t);
    try std.testing.expectEqualStrings("Hello world", res.tokens[0].value);
}

test "lexer: expression" {
    const allocator = std.testing.allocator;
    const res = try tokenize(allocator, "Hello {{ name }}!");
    defer res.deinit();
    var found_expr = false;
    for (res.tokens) |tok| {
        if (tok.t == .open_expression) found_expr = true;
    }
    try std.testing.expect(found_expr);
}

test "lexer: statement" {
    const allocator = std.testing.allocator;
    const res = try tokenize(allocator, "{% if x %}yes{% endif %}");
    defer res.deinit();
    var found_stmt = false;
    for (res.tokens) |tok| {
        if (tok.t == .open_statement) found_stmt = true;
    }
    try std.testing.expect(found_stmt);
}

test "lexer: comment" {
    const allocator = std.testing.allocator;
    const res = try tokenize(allocator, "Hello {# comment #} world");
    defer res.deinit();
    var found_comment = false;
    for (res.tokens) |tok| {
        if (tok.t == .comment) found_comment = true;
    }
    try std.testing.expect(found_comment);
}

test "lexer: string literal" {
    const allocator = std.testing.allocator;
    const res = try tokenize(allocator, "{{ 'hello' }}");
    defer res.deinit();
    var found_str = false;
    for (res.tokens) |tok| {
        if (tok.t == .string_literal) {
            found_str = true;
            try std.testing.expectEqualStrings("hello", tok.value);
        }
    }
    try std.testing.expect(found_str);
}

test "lexer: number" {
    const allocator = std.testing.allocator;
    const res = try tokenize(allocator, "{{ 42 }}");
    defer res.deinit();
    var found_num = false;
    for (res.tokens) |tok| {
        if (tok.t == .numeric_literal) {
            found_num = true;
            try std.testing.expectEqualStrings("42", tok.value);
        }
    }
    try std.testing.expect(found_num);
}

test "lexer: operators" {
    const allocator = std.testing.allocator;
    const res = try tokenize(allocator, "{{ a + b * c }}");
    defer res.deinit();
    var has_add = false;
    var has_mul = false;
    for (res.tokens) |tok| {
        if (tok.t == .additive_binary_operator) has_add = true;
        if (tok.t == .multiplicative_binary_operator) has_mul = true;
    }
    try std.testing.expect(has_add);
    try std.testing.expect(has_mul);
}

test "lexer: real template" {
    const allocator = std.testing.allocator;
    const template = "{% if tools %}\n{% for tool in tools %}\n{{ tool.name }}\n{% endfor %}\n{% endif %}";
    const res = try tokenize(allocator, template);
    defer res.deinit();
    try std.testing.expect(res.tokens.len > 0);
}

test "F6-IMG-03: CRLF + newline final — el free usa la longitud asignada" {
    const allocator = std.testing.allocator;
    const template = "system\r\nComprehend and analyze the provided prompt.\r\nuser\r\nA capybara wearing a wizard hat\r\nassistant\r\n";
    const res = try tokenize(allocator, template);
    try std.testing.expect(res.source.len < res.owned_source.len);
    try std.testing.expect(!std.mem.containsAtLeast(u8, res.source, 1, "\r"));
    defer res.deinit();
    try std.testing.expect(res.tokens.len > 0);
}

test "lexer: tokens son vistas sobre source (sin dupe por token)" {
    const allocator = std.testing.allocator;
    const res = try tokenize(allocator, "Hi {{ name }}!");
    defer res.deinit();
    const lo = @intFromPtr(res.source.ptr);
    const hi = lo + res.source.len;
    for (res.tokens) |tok| {
        if (tok.value.len == 0) continue;
        const p = @intFromPtr(tok.value.ptr);
        try std.testing.expect(p >= lo and p + tok.value.len <= hi);
    }
}

test "lexer: línea, columna y loc" {
    const allocator = std.testing.allocator;
    const res = try tokenize(allocator, "{{ name }}\n{{ other }}");
    defer res.deinit();
    var ids: [2]Token = undefined;
    var count: usize = 0;
    for (res.tokens) |tok| {
        if (tok.t == .identifier and count < 2) {
            ids[count] = tok;
            count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqual(@as(usize, 1), ids[0].line);
    try std.testing.expectEqual(@as(usize, 4), ids[0].column);
    try std.testing.expectEqual(@as(usize, 3), ids[0].loc.start);
    try std.testing.expectEqual(@as(usize, 7), ids[0].loc.end);
    try std.testing.expectEqual(@as(usize, 2), ids[1].line);
    try std.testing.expectEqual(@as(usize, 4), ids[1].column);
    try std.testing.expectEqual(@as(usize, 14), ids[1].loc.start);
    try std.testing.expectEqual(@as(usize, 19), ids[1].loc.end);
}

test "lexer: keywords clasificados con StaticStringMap" {
    const allocator = std.testing.allocator;
    const res = try tokenize(allocator, "{% if x %}");
    defer res.deinit();
    for (res.tokens) |tok| {
        if (tok.t != .identifier) continue;
        if (std.mem.eql(u8, tok.value, "if")) {
            try std.testing.expectEqual(Keyword.IF, tok.keyword.?);
        } else {
            try std.testing.expectEqual(@as(?Keyword, null), tok.keyword);
        }
    }
}

test "lexer: escapes viven en la arena y no fugan" {
    const allocator = std.testing.allocator;
    const res = try tokenize(allocator, "{{ 'a\\nb' }}");
    defer res.deinit();
    for (res.tokens) |tok| {
        if (tok.t == .string_literal) {
            try std.testing.expectEqualStrings("a\nb", tok.value);
            return;
        }
    }
    return error.TestUnexpectedResult;
}

test "lexer: escapes desconocidos conservan la barra" {
    const allocator = std.testing.allocator;
    const res = try tokenize(allocator, "{{ 'a\\qb' }}");
    defer res.deinit();
    for (res.tokens) |tok| {
        if (tok.t == .string_literal) {
            try std.testing.expectEqualStrings("a\\qb", tok.value);
            return;
        }
    }
    return error.TestUnexpectedResult;
}

test "lexer: real chat template (Qwenputer)" {
    const allocator = std.testing.allocator;
    const res = try tokenize(allocator, @embedFile("../tests/fixtures/qwenputer_chat_template.jinja"));
    defer res.deinit();
    try std.testing.expect(res.tokens.len > 100);
    var has_expr = false;
    var has_stmt = false;
    var has_keyword = false;
    for (res.tokens) |tok| {
        if (tok.t == .open_expression) has_expr = true;
        if (tok.t == .open_statement) has_stmt = true;
        if (tok.keyword != null) has_keyword = true;
    }
    try std.testing.expect(has_expr);
    try std.testing.expect(has_stmt);
    try std.testing.expect(has_keyword);
}

test "lexer: plantilla real con bucles y literales (turns)" {
    const allocator = std.testing.allocator;
    const res = try tokenize(allocator, @embedFile("../tests/fixtures/turns.jinja"));
    defer res.deinit();
    try std.testing.expect(res.tokens.len > 10);
    var has_expr = false;
    var has_string = false;
    for (res.tokens) |tok| {
        if (tok.t == .open_expression) has_expr = true;
        if (tok.t == .string_literal) has_string = true;
    }
    // Esta plantilla no tiene texto literal fuera de las etiquetas.
    try std.testing.expect(has_expr);
    try std.testing.expect(has_string);
}
