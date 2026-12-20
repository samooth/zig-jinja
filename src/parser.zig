//! Jinja2 parser for zig-ai (Fase 2).

const std = @import("std");
const lexer = @import("lexer.zig");

pub const Token = lexer.Token;
pub const TokenType = lexer.TokenType;
pub const LexerResult = lexer.LexerResult;

pub const Kind = enum {
    program,
    text,
    comment,
    identifier,
    integer,
    float,
    string,
    array,
    object,
    unary,
    binary,
    ternary,
    select_expr,
    test_expr,
    filter_expr,
    call,
    member,
    slice,
    spread,
    keyword_arg,
    tuple,
    blank,
    if_stmt,
    for_stmt,
    set_stmt,
    macro_stmt,
    break_stmt,
    continue_stmt,
    noop,
    call_stmt,
    filter_stmt,
};

pub const Node = struct {
    kind: Kind,
    pos: usize = 0,
    str: ?[]const u8 = null,
    int_val: i64 = 0,
    float_val: f64 = 0,
    name: ?[]const u8 = null,
    op: ?Token = null,
    negate: bool = false,
    computed: bool = false,
    expr: ?*Node = null,
    left: ?*Node = null,
    right: ?*Node = null,
    test_expr_child: ?*Node = null,
    false_expr: ?*Node = null,
    callee: ?*Node = null,
    filter: ?*Node = null,
    operand: ?*Node = null,
    object: ?*Node = null,
    property: ?*Node = null,
    loopvar: ?*Node = null,
    iterable: ?*Node = null,
    body: ?[]*Node = null,
    alternate: ?[]*Node = null,
    default_block: ?[]*Node = null,
    args: ?[]*Node = null,
    caller_args: ?[]*Node = null,
    values: ?[]*Node = null,
    pair_keys: ?[]*Node = null,
    pair_vals: ?[]*Node = null,
    slice_start: ?*Node = null,
    slice_stop: ?*Node = null,
    slice_step: ?*Node = null,
    key: ?*Node = null,
    value: ?*Node = null,
};

pub const ParseResult = struct {
    root: *Node,
    allocator: std.mem.Allocator,
    /// Arena dueña del AST completo. El allocator vive en el heap para que
    /// `allocator` siga siendo válido aunque el ParseResult se mueva.
    arena: *std.heap.ArenaAllocator,
    pub fn deinit(self: *ParseResult) void {
        self.arena.deinit();
        self.arena.child_allocator.destroy(self.arena);
    }
};

const Parser = struct {
    tokens: []const Token,
    current: usize = 0,
    allocator: std.mem.Allocator,
    depth: usize = 0,

    /// Cota de anidamiento del parser: evita desbordar la pila con entradas
    /// hostiles (`((((...`, `----...`, `{% if %}` anidados, `f()()()`...).
    const max_depth: usize = 512;

    fn enter(self: *Parser) !void {
        if (self.depth >= max_depth) return error.RecursionLimit;
        self.depth += 1;
    }
    fn leave(self: *Parser) void {
        self.depth -= 1;
    }

    fn peek(self: *const Parser, offset: usize) Token {
        if (self.current + offset >= self.tokens.len) {
            return .{ .t = .eof, .value = "", .pos = if (self.tokens.len > 0) self.tokens[self.tokens.len - 1].pos else 0 };
        }
        return self.tokens[self.current + offset];
    }
    fn next(self: *Parser) !Token {
        if (self.current >= self.tokens.len) return error.UnexpectedEof;
        const t = self.tokens[self.current];
        self.current += 1;
        return t;
    }
    fn expect(self: *Parser, typ: TokenType, msg: []const u8) !Token {
        _ = msg;
        const t = self.peek(0);
        if (t.t != typ) return error.UnexpectedToken;
        return try self.next();
    }
    fn is(self: *const Parser, typ: TokenType) bool {
        return self.peek(0).t == typ;
    }
    fn isIdent(self: *const Parser, name: []const u8) bool {
        const t = self.peek(0);
        return t.t == .identifier and std.mem.eql(u8, t.value, name);
    }
    fn isStatement(self: *const Parser, names: []const []const u8) bool {
        if (self.peek(0).t != .open_statement) return false;
        if (self.peek(1).t != .identifier) return false;
        for (names) |n| {
            if (std.mem.eql(u8, self.peek(1).value, n)) return true;
        }
        return false;
    }
    fn newNode(self: *Parser, kind: Kind) anyerror!*Node {
        const n = try self.allocator.create(Node);
        n.* = .{ .kind = kind, .pos = 0 };
        return n;
    }
    fn setPos(self: *Parser, node: *Node, start_pos: usize) void {
        if (start_pos < self.tokens.len) node.pos = self.tokens[start_pos].pos;
    }
    fn dupeStr(self: *Parser, s: []const u8) ![]const u8 {
        return try self.allocator.dupe(u8, s);
    }
    fn dupeToken(self: *Parser, t: Token) !Token {
        var out = t;
        if (t.value.len > 0) out.value = try self.allocator.dupe(u8, t.value);
        return out;
    }

    pub fn parse(self: *Parser) anyerror!*Node {
        var body = std.ArrayList(*Node).empty;
        defer body.deinit(self.allocator);
        while (self.peek(0).t != .eof) {
            const n = try self.parseAny();
            try body.append(self.allocator, n);
        }
        const prog = try self.newNode(.program);
        prog.body = try body.toOwnedSlice(self.allocator);
        return prog;
    }

    fn parseAny(self: *Parser) anyerror!*Node {
        try self.enter();
        defer self.leave();
        switch (self.peek(0).t) {
            .comment => {
                const t = try self.next();
                const n = try self.newNode(.comment);
                n.str = try self.dupeStr(t.value);
                n.pos = t.pos;
                return n;
            },
            .text => {
                const t = try self.next();
                const n = try self.newNode(.text);
                n.str = try self.dupeStr(t.value);
                n.pos = t.pos;
                return n;
            },
            .open_statement => return self.parseJinjaStatement(),
            .open_expression => return self.parseJinjaExpression(),
            else => return error.UnexpectedToken,
        }
    }

    fn parseJinjaExpression(self: *Parser) anyerror!*Node {
        _ = try self.expect(.open_expression, "Expected {{");
        const result = try self.parseExpression();
        _ = try self.expect(.close_expression, "Expected }}");
        return result;
    }

    fn parseJinjaStatement(self: *Parser) anyerror!*Node {
        _ = try self.expect(.open_statement, "Expected {%");
        if (self.peek(0).t != .identifier) return error.UnknownStatement;
        const stmt_start = self.current - 1;
        const name_tok = try self.next();

        // El lexer ya clasificó el identificador con un StaticStringMap:
        // despacho O(1) en vez de la cadena de std.mem.eql de antes.
        const kw = name_tok.keyword orelse return error.UnknownStatement;
        switch (kw) {
            .SET => return self.parseSet(stmt_start),
            .IF => {
                const n = try self.parseIf(stmt_start);
                _ = try self.expect(.open_statement, "Expected {%");
                if (!self.isIdent("endif")) return error.ExpectedEndif;
                _ = try self.next();
                _ = try self.expect(.close_statement, "Expected %}");
                return n;
            },
            .MACRO => {
                const n = try self.parseMacro(stmt_start);
                _ = try self.expect(.open_statement, "Expected {%");
                if (!self.isIdent("endmacro")) return error.ExpectedEndmacro;
                _ = try self.next();
                _ = try self.expect(.close_statement, "Expected %}");
                return n;
            },
            .FOR => {
                const n = try self.parseFor(stmt_start);
                _ = try self.expect(.open_statement, "Expected {%");
                if (!self.isIdent("endfor")) return error.ExpectedEndfor;
                _ = try self.next();
                _ = try self.expect(.close_statement, "Expected %}");
                return n;
            },
            .BREAK => {
                const n = try self.newNode(.break_stmt);
                self.setPos(n, stmt_start);
                _ = try self.expect(.close_statement, "Expected %}");
                return n;
            },
            .CONTINUE => {
                const n = try self.newNode(.continue_stmt);
                self.setPos(n, stmt_start);
                _ = try self.expect(.close_statement, "Expected %}");
                return n;
            },
            .CALL => return self.parseCallStatement(stmt_start),
            .FILTER => return self.parseFilterStatement(stmt_start),
            .GENERATION, .ENDGENERATION => {
                const n = try self.newNode(.noop);
                self.setPos(n, stmt_start);
                while (!self.is(.close_statement)) _ = try self.next();
                _ = try self.expect(.close_statement, "Expected %}");
                return n;
            },
            else => return error.UnknownStatement,
        }
    }

    fn parseSet(self: *Parser, start_pos: usize) anyerror!*Node {
        const left = try self.parseExpressionSequence(false);
        var value: ?*Node = null;
        var body: ?[]*Node = null;
        if (self.is(.equals)) {
            _ = try self.next();
            value = try self.parseExpressionSequence(false);
        } else {
            _ = try self.expect(.close_statement, "Expected %}");
            var b = std.ArrayList(*Node).empty;
            defer b.deinit(self.allocator);
            while (!self.isStatement(&.{"endset"})) {
                const n = try self.parseAny();
                try b.append(self.allocator, n);
            }
            _ = try self.expect(.open_statement, "Expected {%");
            if (!self.isIdent("endset")) return error.ExpectedEndset;
            _ = try self.next();
            body = try b.toOwnedSlice(self.allocator);
        }
        _ = try self.expect(.close_statement, "Expected %}");
        const n = try self.newNode(.set_stmt);
        self.setPos(n, start_pos);
        n.left = left;
        n.value = value;
        n.body = body;
        return n;
    }

    fn parseIf(self: *Parser, start_pos: usize) anyerror!*Node {
        try self.enter();
        defer self.leave();
        const test_expr = try self.parseExpression();
        _ = try self.expect(.close_statement, "Expected %}");
        var body = std.ArrayList(*Node).empty;
        defer body.deinit(self.allocator);
        while (!self.isStatement(&.{ "elif", "else", "endif" })) {
            const n = try self.parseAny();
            try body.append(self.allocator, n);
        }
        var alternate: ?[]*Node = null;
        if (self.isStatement(&.{"elif"})) {
            _ = try self.next();
            if (!self.isIdent("elif")) return error.ExpectedElif;
            _ = try self.next();
            const nested = try self.parseIf(start_pos);
            var alt = std.ArrayList(*Node).empty;
            defer alt.deinit(self.allocator);
            try alt.append(self.allocator, nested);
            alternate = try alt.toOwnedSlice(self.allocator);
        } else if (self.isStatement(&.{"else"})) {
            _ = try self.next();
            if (!self.isIdent("else")) return error.ExpectedElse;
            _ = try self.next();
            _ = try self.expect(.close_statement, "Expected %}");
            var alt = std.ArrayList(*Node).empty;
            defer alt.deinit(self.allocator);
            while (!self.isStatement(&.{"endif"})) {
                const n = try self.parseAny();
                try alt.append(self.allocator, n);
            }
            alternate = try alt.toOwnedSlice(self.allocator);
        }
        const n = try self.newNode(.if_stmt);
        self.setPos(n, start_pos);
        n.test_expr_child = test_expr;
        n.body = try body.toOwnedSlice(self.allocator);
        n.alternate = alternate;
        return n;
    }

    fn parseMacro(self: *Parser, start_pos: usize) anyerror!*Node {
        const name = try self.parsePrimaryExpression();
        const args = try self.parseArgs();
        _ = try self.expect(.close_statement, "Expected %}");
        var body = std.ArrayList(*Node).empty;
        defer body.deinit(self.allocator);
        while (!self.isStatement(&.{"endmacro"})) {
            const n = try self.parseAny();
            try body.append(self.allocator, n);
        }
        const n = try self.newNode(.macro_stmt);
        self.setPos(n, start_pos);
        n.left = name;
        n.args = args;
        n.body = try body.toOwnedSlice(self.allocator);
        return n;
    }

    fn parseFor(self: *Parser, start_pos: usize) anyerror!*Node {
        const loopvar = try self.parseExpressionSequence(true);
        if (!self.isIdent("in")) return error.ExpectedIn;
        _ = try self.next();
        const iterable = try self.parseExpression();
        _ = try self.expect(.close_statement, "Expected %}");
        var body = std.ArrayList(*Node).empty;
        defer body.deinit(self.allocator);
        while (!self.isStatement(&.{ "endfor", "else" })) {
            const n = try self.parseAny();
            try body.append(self.allocator, n);
        }
        var alternate: ?[]*Node = null;
        if (self.isStatement(&.{"else"})) {
            _ = try self.next();
            if (!self.isIdent("else")) return error.ExpectedElse;
            _ = try self.next();
            _ = try self.expect(.close_statement, "Expected %}");
            var alt = std.ArrayList(*Node).empty;
            defer alt.deinit(self.allocator);
            while (!self.isStatement(&.{"endfor"})) {
                const n = try self.parseAny();
                try alt.append(self.allocator, n);
            }
            alternate = try alt.toOwnedSlice(self.allocator);
        }
        const n = try self.newNode(.for_stmt);
        self.setPos(n, start_pos);
        n.loopvar = loopvar;
        n.iterable = iterable;
        n.body = try body.toOwnedSlice(self.allocator);
        n.alternate = alternate;
        return n;
    }

    fn parseCallStatement(self: *Parser, start_pos: usize) anyerror!*Node {
        var caller_args: ?[]*Node = null;
        if (self.is(.open_paren)) {
            caller_args = try self.parseArgs();
        }
        const callee = try self.parsePrimaryExpression();
        const args = try self.parseArgs();
        _ = try self.expect(.close_statement, "Expected %}");
        var body = std.ArrayList(*Node).empty;
        defer body.deinit(self.allocator);
        while (!self.isStatement(&.{"endcall"})) {
            const n = try self.parseAny();
            try body.append(self.allocator, n);
        }
        _ = try self.expect(.open_statement, "Expected {%");
        if (!self.isIdent("endcall")) return error.ExpectedEndcall;
        _ = try self.next();
        _ = try self.expect(.close_statement, "Expected %}");
        const call_expr = try self.newNode(.call);
        self.setPos(call_expr, start_pos);
        call_expr.callee = callee;
        call_expr.args = args;
        const n = try self.newNode(.call_stmt);
        self.setPos(n, start_pos);
        n.callee = call_expr;
        n.caller_args = caller_args;
        n.body = try body.toOwnedSlice(self.allocator);
        return n;
    }

    fn parseFilterStatement(self: *Parser, start_pos: usize) anyerror!*Node {
        var filter_node = try self.parsePrimaryExpression();
        if (filter_node.kind == .identifier and self.is(.open_paren)) {
            filter_node = try self.parseCallExpression(filter_node);
        }
        _ = try self.expect(.close_statement, "Expected %}");
        var body = std.ArrayList(*Node).empty;
        defer body.deinit(self.allocator);
        while (!self.isStatement(&.{"endfilter"})) {
            const n = try self.parseAny();
            try body.append(self.allocator, n);
        }
        _ = try self.expect(.open_statement, "Expected {%");
        if (!self.isIdent("endfilter")) return error.ExpectedEndfilter;
        _ = try self.next();
        _ = try self.expect(.close_statement, "Expected %}");
        const n = try self.newNode(.filter_stmt);
        self.setPos(n, start_pos);
        n.filter = filter_node;
        n.body = try body.toOwnedSlice(self.allocator);
        return n;
    }

    fn parseExpressionSequence(self: *Parser, primary: bool) anyerror!*Node {
        const first = if (primary) try self.parsePrimaryExpression() else try self.parseExpression();
        if (!self.is(.comma)) return first;
        var exprs = std.ArrayList(*Node).empty;
        defer exprs.deinit(self.allocator);
        try exprs.append(self.allocator, first);
        while (self.is(.comma)) {
            _ = try self.next();
            const e = if (primary) try self.parsePrimaryExpression() else try self.parseExpression();
            try exprs.append(self.allocator, e);
        }
        const t = try self.newNode(.tuple);
        t.values = try exprs.toOwnedSlice(self.allocator);
        return t;
    }

    fn parseExpression(self: *Parser) anyerror!*Node {
        try self.enter();
        defer self.leave();
        return self.parseIfExpression();
    }

    fn parseIfExpression(self: *Parser) anyerror!*Node {
        try self.enter();
        defer self.leave();
        const a = try self.parseLogicalOr();
        if (self.isIdent("if")) {
            const start_pos = self.current;
            _ = try self.next();
            const test_expr = try self.parseLogicalOr();
            if (self.isIdent("else")) {
                const pos0 = self.current;
                _ = try self.next();
                const false_expr = try self.parseIfExpression();
                const n = try self.newNode(.ternary);
                self.setPos(n, pos0);
                n.left = a;
                n.test_expr_child = test_expr;
                n.false_expr = false_expr;
                return n;
            } else {
                const n = try self.newNode(.select_expr);
                self.setPos(n, start_pos);
                n.left = a;
                n.test_expr_child = test_expr;
                return n;
            }
        }
        return a;
    }

    fn parseLogicalOr(self: *Parser) anyerror!*Node {
        var left = try self.parseLogicalAnd();
        while (self.isIdent("or")) {
            const sp = self.current;
            const op = try self.next();
            const right = try self.parseLogicalAnd();
            const n = try self.newNode(.binary);
            self.setPos(n, sp);
            n.op = try self.dupeToken(op);
            n.left = left;
            n.right = right;
            left = n;
        }
        return left;
    }

    fn parseLogicalAnd(self: *Parser) anyerror!*Node {
        var left = try self.parseLogicalNegation();
        while (self.isIdent("and")) {
            const sp = self.current;
            const op = try self.next();
            const right = try self.parseLogicalNegation();
            const n = try self.newNode(.binary);
            self.setPos(n, sp);
            n.op = try self.dupeToken(op);
            n.left = left;
            n.right = right;
            left = n;
        }
        return left;
    }

    fn parseLogicalNegation(self: *Parser) anyerror!*Node {
        try self.enter();
        defer self.leave();
        if (self.is(.unary_operator) or (self.is(.additive_binary_operator) and (std.mem.eql(u8, self.peek(0).value, "-") or std.mem.eql(u8, self.peek(0).value, "+")))) {
            const sp = self.current;
            const op = try self.next();
            const operand = try self.parseLogicalNegation();
            const n = try self.newNode(.unary);
            self.setPos(n, sp);
            n.op = try self.dupeToken(op);
            n.left = operand;
            return n;
        }
        if (self.isIdent("not")) {
            const sp = self.current;
            const op = try self.next();
            const operand = try self.parseLogicalNegation();
            const n = try self.newNode(.unary);
            self.setPos(n, sp);
            n.op = try self.dupeToken(op);
            n.left = operand;
            return n;
        }
        return self.parseComparison();
    }

    fn parseComparison(self: *Parser) anyerror!*Node {
        var left = try self.parseAdditive();
        while (true) {
            var op: ?Token = null;
            var op_owned: bool = false;
            var sp: usize = self.current;
            if (self.isIdent("not") and self.peek(1).t == .identifier and std.mem.eql(u8, self.peek(1).value, "in")) {
                const t1 = try self.next();
                const t2 = try self.next();
                var val = try self.allocator.alloc(u8, 6);
                @memcpy(val[0..3], "not");
                val[3] = ' ';
                @memcpy(val[4..6], "in");
                op = .{ .t = .identifier, .value = val, .pos = t1.pos };
                op_owned = true;
                sp = self.current - 2;
                _ = t2;
            } else if (self.isIdent("in")) {
                op = try self.next();
            } else if (self.is(.comparison_binary_operator)) {
                op = try self.next();
            } else break;
            const right = try self.parseAdditive();
            const n = try self.newNode(.binary);
            self.setPos(n, sp);
            if (op) |o| {
                n.op = try self.dupeToken(o);
                if (op_owned and o.value.len > 0) self.allocator.free(o.value);
            }
            n.left = left;
            n.right = right;
            left = n;
        }
        return left;
    }

    fn parseAdditive(self: *Parser) anyerror!*Node {
        var left = try self.parseMultiplicative();
        while (self.is(.additive_binary_operator)) {
            const sp = self.current;
            const op = try self.next();
            const right = try self.parseMultiplicative();
            const n = try self.newNode(.binary);
            self.setPos(n, sp);
            n.op = try self.dupeToken(op);
            n.left = left;
            n.right = right;
            left = n;
        }
        return left;
    }

    fn parseMultiplicative(self: *Parser) anyerror!*Node {
        var left = try self.parseTest();
        while (self.is(.multiplicative_binary_operator)) {
            const sp = self.current;
            const op = try self.next();
            const right = try self.parseTest();
            const n = try self.newNode(.binary);
            self.setPos(n, sp);
            n.op = try self.dupeToken(op);
            n.left = left;
            n.right = right;
            left = n;
        }
        return left;
    }

    fn parseTest(self: *Parser) anyerror!*Node {
        var operand = try self.parseFilter();
        while (self.isIdent("is")) {
            const sp = self.current;
            _ = try self.next();
            var negate = false;
            if (self.isIdent("not")) {
                _ = try self.next();
                negate = true;
            }
            var test_id = try self.parsePrimaryExpression();
            if (self.is(.open_paren)) {
                test_id = try self.parseCallExpression(test_id);
            }
            const n = try self.newNode(.test_expr);
            self.setPos(n, sp);
            n.negate = negate;
            n.left = operand;
            n.right = test_id;
            operand = n;
        }
        return operand;
    }

    fn parseFilter(self: *Parser) anyerror!*Node {
        var operand = try self.parseCallMember();
        while (self.is(.pipe)) {
            const sp = self.current;
            _ = try self.next();
            var filter = try self.parsePrimaryExpression();
            if (self.is(.open_paren)) {
                filter = try self.parseCallExpression(filter);
            }
            const n = try self.newNode(.filter_expr);
            self.setPos(n, sp);
            n.operand = operand;
            n.filter = filter;
            operand = n;
        }
        return operand;
    }

    fn parseCallMember(self: *Parser) anyerror!*Node {
        const member = try self.parseMemberExpression(try self.parsePrimaryExpression());
        if (self.is(.open_paren)) {
            return self.parseCallExpression(member);
        }
        return member;
    }

    fn parseCallExpression(self: *Parser, callee: *Node) anyerror!*Node {
        try self.enter();
        defer self.leave();
        const sp = self.current;
        const expr = try self.newNode(.call);
        self.setPos(expr, sp);
        expr.callee = callee;
        expr.args = try self.parseArgs();
        const member = try self.parseMemberExpression(expr);
        if (self.is(.open_paren)) {
            return self.parseCallExpression(member);
        }
        return member;
    }

    fn parseArgs(self: *Parser) ![]*Node {
        _ = try self.expect(.open_paren, "Expected (");
        var args = std.ArrayList(*Node).empty;
        defer args.deinit(self.allocator);
        while (!self.is(.close_paren)) {
            var arg: *Node = undefined;
            if (self.is(.multiplicative_binary_operator) and std.mem.eql(u8, self.peek(0).value, "*")) {
                const sp = self.current;
                _ = try self.next();
                const e = try self.parseExpression();
                const s = try self.newNode(.spread);
                self.setPos(s, sp);
                s.expr = e;
                arg = s;
            } else {
                arg = try self.parseExpression();
                if (self.is(.equals)) {
                    const sp = self.current;
                    _ = try self.next();
                    const val = try self.parseExpression();
                    const k = try self.newNode(.keyword_arg);
                    self.setPos(k, sp);
                    k.key = arg;
                    k.value = val;
                    arg = k;
                }
            }
            try args.append(self.allocator, arg);
            if (self.is(.comma)) _ = try self.next();
        }
        _ = try self.expect(.close_paren, "Expected )");
        return try args.toOwnedSlice(self.allocator);
    }

    fn parseMemberExpression(self: *Parser, object: *Node) anyerror!*Node {
        var obj = object;
        while (self.is(.dot) or self.is(.open_square_bracket)) {
            const sp = self.current;
            const op = try self.next();
            const computed = op.t == .open_square_bracket;
            var prop: *Node = undefined;
            if (computed) {
                prop = try self.parseMemberExpressionArguments();
                _ = try self.expect(.close_square_bracket, "Expected ]");
            } else {
                prop = try self.parsePrimaryExpression();
            }
            const n = try self.newNode(.member);
            self.setPos(n, sp);
            n.object = obj;
            n.property = prop;
            n.computed = computed;
            obj = n;
        }
        return obj;
    }

    fn parseMemberExpressionArguments(self: *Parser) anyerror!*Node {
        var slices = std.ArrayList(?*Node).empty;
        defer slices.deinit(self.allocator);
        var is_slice = false;
        while (!self.is(.close_square_bracket)) {
            if (self.is(.colon)) {
                try slices.append(self.allocator, null);
                _ = try self.next();
                is_slice = true;
            } else {
                const e = try self.parseExpression();
                try slices.append(self.allocator, e);
                if (self.is(.colon)) {
                    _ = try self.next();
                    is_slice = true;
                }
            }
        }
        if (is_slice) {
            const n = try self.newNode(.slice);
            if (slices.items.len > 0) n.slice_start = slices.items[0];
            if (slices.items.len > 1) n.slice_stop = slices.items[1];
            if (slices.items.len > 2) n.slice_step = slices.items[2];
            return n;
        }
        if (slices.items.len == 0) {
            const n = try self.newNode(.blank);
            return n;
        }
        return slices.items[0].?;
    }

    fn parsePrimaryExpression(self: *Parser) anyerror!*Node {
        const sp = self.current;
        const t = try self.next();
        switch (t.t) {
            .numeric_literal => {
                if (std.mem.indexOfScalar(u8, t.value, '.') != null) {
                    const n = try self.newNode(.float);
                    self.setPos(n, sp);
                    n.float_val = std.fmt.parseFloat(f64, t.value) catch 0;
                    return n;
                } else {
                    const n = try self.newNode(.integer);
                    self.setPos(n, sp);
                    n.int_val = std.fmt.parseInt(i64, t.value, 10) catch 0;
                    return n;
                }
            },
            .string_literal => {
                var buf = std.ArrayList(u8).empty;
                defer buf.deinit(self.allocator);
                try buf.appendSlice(self.allocator, t.value);
                while (self.is(.string_literal)) {
                    const t2 = try self.next();
                    try buf.appendSlice(self.allocator, t2.value);
                }
                const n = try self.newNode(.string);
                self.setPos(n, sp);
                n.str = try self.allocator.dupe(u8, buf.items);
                return n;
            },
            .identifier => {
                const n = try self.newNode(.identifier);
                self.setPos(n, sp);
                n.name = try self.dupeStr(t.value);
                return n;
            },
            .open_paren => {
                const expr = try self.parseExpressionSequence(false);
                _ = try self.expect(.close_paren, "Expected )");
                return expr;
            },
            .open_square_bracket => {
                var vals = std.ArrayList(*Node).empty;
                defer vals.deinit(self.allocator);
                while (!self.is(.close_square_bracket)) {
                    const e = try self.parseExpression();
                    try vals.append(self.allocator, e);
                    if (self.is(.comma)) _ = try self.next();
                }
                _ = try self.next();
                const n = try self.newNode(.array);
                self.setPos(n, sp);
                n.values = try vals.toOwnedSlice(self.allocator);
                return n;
            },
            .open_curly_bracket => {
                var keys = std.ArrayList(*Node).empty;
                defer keys.deinit(self.allocator);
                var vals = std.ArrayList(*Node).empty;
                defer vals.deinit(self.allocator);
                while (!self.is(.close_curly_bracket)) {
                    const k = try self.parseExpression();
                    _ = try self.expect(.colon, "Expected :");
                    const v = try self.parseExpression();
                    try keys.append(self.allocator, k);
                    try vals.append(self.allocator, v);
                    if (self.is(.comma)) _ = try self.next();
                }
                _ = try self.next();
                const n = try self.newNode(.object);
                self.setPos(n, sp);
                n.pair_keys = try keys.toOwnedSlice(self.allocator);
                n.pair_vals = try vals.toOwnedSlice(self.allocator);
                return n;
            },
            else => {
                return error.UnexpectedToken;
            },
        }
    }
};

pub fn parseTokens(allocator: std.mem.Allocator, tokens: []const Token) !ParseResult {
    // Arena en el heap: el `Allocator` que devuelve `arena.allocator()` apunta
    // a la propia arena, así que esta no puede moverse. Un error de parseo
    // libera el AST parcial en el `errdefer` en vez de filtrarlo.
    const arena = try allocator.create(std.heap.ArenaAllocator);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer {
        arena.deinit();
        allocator.destroy(arena);
    }
    var p = Parser{ .tokens = tokens, .allocator = arena.allocator() };
    const root = try p.parse();
    return .{ .root = root, .allocator = arena.allocator(), .arena = arena };
}

pub fn parseFromLexer(allocator: std.mem.Allocator, lr: LexerResult) !ParseResult {
    return parseTokens(allocator, lr.tokens);
}

/// `source` es la plantilla: CÓDIGO de confianza. La entrada del usuario no
/// debe concatenarse aquí; va en el `Context` del render como valor (ver
/// `runtime.render`), de donde nunca se reinterpreta como plantilla.
pub fn parse(allocator: std.mem.Allocator, source: []const u8) !ParseResult {
    var lr = try lexer.tokenize(allocator, source);
    defer lr.deinit();
    return parseFromLexer(allocator, lr);
}

pub const parse_from_tokens = parseTokens;
pub const parse_from_lexer = parseFromLexer;

test "parser: basic text" {
    const allocator = std.testing.allocator;
    var r = try parse(allocator, "Hello world");
    defer r.deinit();
    try std.testing.expectEqual(Kind.program, r.root.kind);
    try std.testing.expectEqual(@as(usize, 1), r.root.body.?.len);
    try std.testing.expectEqual(Kind.text, r.root.body.?[0].kind);
}

test "parser: expression" {
    const allocator = std.testing.allocator;
    var r = try parse(allocator, "Hello {{ name }}!");
    defer r.deinit();
    try std.testing.expectEqual(@as(usize, 3), r.root.body.?.len);
}

test "parser: if statement" {
    const allocator = std.testing.allocator;
    var r = try parse(allocator, "{% if x %}yes{% else %}no{% endif %}");
    defer r.deinit();
    try std.testing.expectEqual(Kind.if_stmt, r.root.body.?[0].kind);
}

test "parser: for statement" {
    const allocator = std.testing.allocator;
    var r = try parse(allocator, "{% for i in items %}{{ i }}{% endfor %}");
    defer r.deinit();
    try std.testing.expectEqual(Kind.for_stmt, r.root.body.?[0].kind);
}

test "parser: set statement" {
    const allocator = std.testing.allocator;
    var r = try parse(allocator, "{% set x = 5 %}");
    defer r.deinit();
    try std.testing.expectEqual(Kind.set_stmt, r.root.body.?[0].kind);
}

test "parser: vocabulario de nodos cerrado (revisar si cambia)" {
    // El AST es la superficie de auditoría del intérprete: cualquier nodo
    // nuevo debe pasar por este test y por una revisión de qué puede ejecutar.
    const expected = [_][]const u8{
        "program",     "text",       "comment",       "identifier", "integer",
        "float",       "string",     "array",         "object",     "unary",
        "binary",      "ternary",    "select_expr",   "test_expr",  "filter_expr",
        "call",        "member",     "slice",         "spread",     "keyword_arg",
        "tuple",       "blank",      "if_stmt",       "for_stmt",   "set_stmt",
        "macro_stmt",  "break_stmt", "continue_stmt", "noop",       "call_stmt",
        "filter_stmt",
    };
    const kinds = std.meta.tags(Kind);
    try std.testing.expectEqual(expected.len, kinds.len);
    for (kinds, expected) |k, name| {
        try std.testing.expectEqualStrings(name, @tagName(k));
    }
}

test "parser: real template" {
    const allocator = std.testing.allocator;
    const src = "{% if tools %}\n{% for tool in tools %}\n{{ tool.name }}\n{% endfor %}\n{% endif %}";
    var r = try parse(allocator, src);
    defer r.deinit();
    try std.testing.expect(r.root.body.?.len > 0);
}

test "parser: error de parseo no filtra el AST parcial" {
    // testing.allocator falla el test si queda una sola asignación viva.
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.UnexpectedToken, parse(allocator, "{{ 1 + }}"));
}

test "parser: real chat template (Qwenputer)" {
    const allocator = std.testing.allocator;
    var r = try parse(allocator, @embedFile("../tests/fixtures/qwenputer_chat_template.jinja"));
    defer r.deinit();
    try std.testing.expect(r.root.body.?.len > 10);
}

test "parser: plantilla real simple (simple)" {
    const allocator = std.testing.allocator;
    var r = try parse(allocator, @embedFile("../tests/fixtures/simple.jinja"));
    defer r.deinit();
    try std.testing.expect(r.root.body.?.len > 0);
}
