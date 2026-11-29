//! Jinja2 runtime for zig-ai (Fase 4).
//!
//! Executes a parsed AST (from parser.zig) with a given context and produces
//! the output string. Mirrors `common/jinja/runtime.cpp` from llama.cpp.
//!
//! Scope: minimal viable runtime for chat templates. Handles:
//! - text, expressions, if/for/set, binary/unary ops, member access, calls, filters

const std = @import("std");
const parser = @import("parser.zig");
const value = @import("value.zig");
const builtins = @import("builtins.zig");
const lexer = @import("lexer.zig");

pub const Node = parser.Node;
pub const Kind = parser.Kind;
pub const Value = value.Value;

pub const RuntimeError = error{
    UndefinedVariable,
    TypeMismatch,
    DivisionByZero,
    InvalidOperation,
    OutOfMemory,
};

/// A macro definition: the `macro_stmt` node that holds it.
///
/// The node keeps the parameter list in `.args` (identifiers, or
/// `keyword_arg` for defaults) and the body in `.body`.
pub const MacroDef = struct {
    name: []const u8,
    node: *Node,
};

/// Execution context: holds variables and output buffer.
pub const Context = struct {
    allocator: std.mem.Allocator,
    env: std.StringHashMap(Value), // variables
    globals: std.StringHashMap(Value), // global functions
    macros: std.StringHashMap(MacroDef), // macro definitions
    output: std.ArrayList(u8),
    parent: ?*Context,
    current_time: i64,

    pub fn init(allocator: std.mem.Allocator) Context {
        var ctx = Context{
            .allocator = allocator,
            .env = std.StringHashMap(Value).init(allocator),
            .globals = std.StringHashMap(Value).init(allocator),
            .macros = std.StringHashMap(MacroDef).init(allocator),
            .output = std.ArrayList(u8).empty,
            .parent = null,
            .current_time = 0,
        };
        // Built-in constants
        ctx.env.put("true", .{ .bool = true }) catch {};
        ctx.env.put("True", .{ .bool = true }) catch {};
        ctx.env.put("false", .{ .bool = false }) catch {};
        ctx.env.put("False", .{ .bool = false }) catch {};
        ctx.env.put("none", .none) catch {};
        ctx.env.put("None", .none) catch {};
        ctx.env.put("undefined", .undefined) catch {};
        return ctx;
    }

    pub fn deinit(self: *Context) void {
        self.env.deinit();
        self.globals.deinit();
        self.macros.deinit();
        self.output.deinit(self.allocator);
    }

    pub fn get(self: *const Context, name: []const u8) Value {
        if (self.env.get(name)) |v| return v;
        if (self.parent) |p| return p.get(name);
        return .undefined;
    }

    pub fn set(self: *Context, name: []const u8, val: Value) !void {
        try self.env.put(name, val);
    }

    /// Mutable lookup: needed by `{% set ns.attr = v %}`, which has to mutate
    /// the object that lives in the scope, not a copy of it.
    pub fn getPtr(self: *Context, name: []const u8) ?*Value {
        if (self.env.getPtr(name)) |v| return v;
        if (self.parent) |p| return p.getPtr(name);
        return null;
    }

    /// Look up a macro definition by name (walks the scope chain).
    pub fn getMacro(self: *Context, name: []const u8) ?MacroDef {
        if (self.macros.get(name)) |m| return m;
        if (self.parent) |p| return p.getMacro(name);
        return null;
    }

    pub fn appendOutput(self: *Context, s: []const u8) !void {
        try self.output.appendSlice(self.allocator, s);
    }
};

/// Environment: holds filters and tests.
pub const Environment = struct {
    allocator: std.mem.Allocator,
    filters: std.StringHashMap(*const fn (Value, []Value) Value),
    tests: std.StringHashMap(*const fn (Value) bool),

    pub fn init(allocator: std.mem.Allocator) Environment {
        return Environment{
            .allocator = allocator,
            .filters = std.StringHashMap(*const fn (Value, []Value) Value).init(allocator),
            .tests = std.StringHashMap(*const fn (Value) bool).init(allocator),
        };
    }

    pub fn deinit(self: *Environment) void {
        self.filters.deinit();
        self.tests.deinit();
    }
};

fn isOutputNode(node: *Node) bool {
    return switch (node.kind) {
        .text, .comment, .noop, .if_stmt, .for_stmt, .set_stmt, .macro_stmt, .break_stmt, .continue_stmt, .call_stmt, .filter_stmt, .program => true,
        else => false,
    };
}

/// Execute a node and return its value.
pub fn execute(allocator: std.mem.Allocator, node: *Node, ctx: *Context) RuntimeError!Value {
    return executeNode(allocator, node, ctx);
}

fn executeNode(allocator: std.mem.Allocator, node: *Node, ctx: *Context) RuntimeError!Value {
    switch (node.kind) {
        .program => {
            for (node.body orelse &.{}) |stmt| {
                if (isOutputNode(stmt)) {
                    _ = try executeNode(allocator, stmt, ctx);
                } else {
                    const val = try executeNode(allocator, stmt, ctx);
                    const str = try valueToString(allocator, val);
                    defer allocator.free(str);
                    try ctx.appendOutput(str);
                }
            }
            return .none;
        },
        .text => {
            if (node.str) |s| try ctx.appendOutput(s);
            return .none;
        },
        .comment => return .none,
        .identifier => {
            if (node.name) |name| {
                return ctx.get(name);
            }
            return .undefined;
        },
        .integer => return .{ .int = node.int_val },
        .float => return .{ .float = node.float_val },
        .string => {
            if (node.str) |s| return .{ .string = .{ .value = s, .is_input = false } };
            return .{ .string = .{ .value = "", .is_input = false } };
        },
        .unary => {
            const operand = try executeNode(allocator, node.left orelse node.expr orelse return .undefined, ctx);
            const op = if (node.op) |o| o.value else "";
            if (std.mem.eql(u8, op, "not")) {
                return .{ .bool = !isTruthy(operand) };
            }
            if (std.mem.eql(u8, op, "-")) {
                return negateValue(operand);
            }
            if (std.mem.eql(u8, op, "+")) {
                return operand;
            }
            return .undefined;
        },
        .binary => {
            // Short-circuit for and/or
            const op = if (node.op) |o| o.value else "";
            if (std.mem.eql(u8, op, "and")) {
                const left = try executeNode(allocator, node.left orelse return .undefined, ctx);
                if (!isTruthy(left)) return left;
                return executeNode(allocator, node.right orelse return .undefined, ctx);
            }
            if (std.mem.eql(u8, op, "or")) {
                const left = try executeNode(allocator, node.left orelse return .undefined, ctx);
                if (isTruthy(left)) return left;
                return executeNode(allocator, node.right orelse return .undefined, ctx);
            }
            const left = try executeNode(allocator, node.left orelse return .undefined, ctx);
            const right = try executeNode(allocator, node.right orelse return .undefined, ctx);
            if (std.mem.eql(u8, op, "~")) {
                const ls = try valueToString(allocator, left);
                defer allocator.free(ls);
                const rs = try valueToString(allocator, right);
                defer allocator.free(rs);
                const combined = try std.fmt.allocPrint(allocator, "{s}{s}", .{ ls, rs });
                return .{ .string = .{ .value = combined, .is_input = false } };
            }
            if (std.mem.eql(u8, op, "+")) {
                // String concatenation
                if (left == .string or right == .string) {
                    const ls = try valueToString(allocator, left);
                    defer allocator.free(ls);
                    const rs = try valueToString(allocator, right);
                    defer allocator.free(rs);
                    const combined = try std.fmt.allocPrint(allocator, "{s}{s}", .{ ls, rs });
                    return .{ .string = .{ .value = combined, .is_input = false } };
                }
            }
            return evalBinary(op, left, right);
        },
        .ternary => {
            const test_val = try executeNode(allocator, node.test_expr_child orelse return .undefined, ctx);
            if (isTruthy(test_val)) {
                return executeNode(allocator, node.left orelse node.expr orelse return .undefined, ctx);
            } else {
                if (node.false_expr) |fe| return executeNode(allocator, fe, ctx);
                return .none;
            }
        },
        .select_expr => {
            // select expression: a if test
            const a = try executeNode(allocator, node.left orelse node.expr orelse return .undefined, ctx);
            const test_val = try executeNode(allocator, node.test_expr_child orelse return .undefined, ctx);
            if (isTruthy(test_val)) return a;
            return .undefined;
        },
        .if_stmt => {
            const cond_node = node.test_expr_child orelse node.expr orelse return .undefined;
            const cond = try executeNode(allocator, cond_node, ctx);
            if (isTruthy(cond)) {
                for (node.body orelse &.{}) |stmt| {
                    if (isOutputNode(stmt)) {
                        _ = try executeNode(allocator, stmt, ctx);
                    } else {
                        const val = try executeNode(allocator, stmt, ctx);
                        const str = try valueToString(allocator, val);
                        defer allocator.free(str);
                        try ctx.appendOutput(str);
                    }
                }
            } else {
                if (node.alternate) |alt| {
                    for (alt) |stmt| {
                        if (isOutputNode(stmt)) {
                            _ = try executeNode(allocator, stmt, ctx);
                        } else {
                            const val = try executeNode(allocator, stmt, ctx);
                            const str = try valueToString(allocator, val);
                            defer allocator.free(str);
                            try ctx.appendOutput(str);
                        }
                    }
                }
            }
            return .none;
        },
        .for_stmt => {
            const iterable = try executeNode(allocator, node.iterable orelse return .undefined, ctx);
            var child_ctx = Context.init(allocator);
            child_ctx.parent = ctx;
            child_ctx.current_time = ctx.current_time;
            defer child_ctx.deinit();

            const items = valueToSlice(iterable);
            if (items.len == 0) {
                if (node.alternate) |alt| {
                    for (alt) |stmt| {
                        if (isOutputNode(stmt)) {
                            _ = try executeNode(allocator, stmt, ctx);
                        } else {
                            const val = try executeNode(allocator, stmt, ctx);
                            const str = try valueToString(allocator, val);
                            defer allocator.free(str);
                            try ctx.appendOutput(str);
                        }
                    }
                }
                return .none;
            }
            for (items, 0..) |item, idx| {
                // Bind loop variable(s)
                try bindLoopVar(allocator, &child_ctx, node.loopvar, item);
                // Loop object
                var loop_obj = std.StringHashMap(Value).init(allocator);
                loop_obj.put("index", .{ .int = @intCast(idx + 1) }) catch {};
                loop_obj.put("index0", .{ .int = @intCast(idx) }) catch {};
                loop_obj.put("first", .{ .bool = idx == 0 }) catch {};
                loop_obj.put("last", .{ .bool = idx == items.len - 1 }) catch {};
                loop_obj.put("length", .{ .int = @intCast(items.len) }) catch {};
                loop_obj.put("previtem", if (idx > 0) items[idx - 1] else .undefined) catch {};
                loop_obj.put("nextitem", if (idx + 1 < items.len) items[idx + 1] else .undefined) catch {};
                loop_obj.put("revindex", .{ .int = @intCast(items.len - idx) }) catch {};
                loop_obj.put("revindex0", .{ .int = @intCast(items.len - idx - 1) }) catch {};
                try child_ctx.set("loop", .{ .object = loop_obj });

                for (node.body orelse &.{}) |stmt| {
                    if (isOutputNode(stmt)) {
                        _ = try executeNode(allocator, stmt, &child_ctx);
                    } else {
                        const val = try executeNode(allocator, stmt, &child_ctx);
                        const str = try valueToString(allocator, val);
                        defer allocator.free(str);
                        try child_ctx.appendOutput(str);
                    }
                }
                loop_obj.deinit();
                try child_ctx.set("loop", .undefined);
                try ctx.appendOutput(child_ctx.output.items);
                child_ctx.output.clearRetainingCapacity();
            }
            return .none;
        },
        .set_stmt => {
            if (node.value) |v| {
                const val = try executeNode(allocator, v, ctx);
                if (node.left) |left| {
                    try assignValue(allocator, left, val, ctx);
                }
            } else if (node.body) |body| {
                // {% set x %}...{% endset %} - capture body output
                var cap_ctx = Context.init(allocator);
                cap_ctx.parent = ctx;
                cap_ctx.current_time = ctx.current_time;
                defer {
                    cap_ctx.env.deinit();
                    cap_ctx.globals.deinit();
                    cap_ctx.macros.deinit();
                    cap_ctx.output.deinit(allocator);
                }
                for (body) |stmt| {
                    if (isOutputNode(stmt)) {
                        _ = try executeNode(allocator, stmt, &cap_ctx);
                    } else {
                        const val = try executeNode(allocator, stmt, &cap_ctx);
                        const str = try valueToString(allocator, val);
                        defer allocator.free(str);
                        try cap_ctx.appendOutput(str);
                    }
                }
                const captured = try allocator.dupe(u8, cap_ctx.output.items);
                if (node.left) |left| {
                    try assignValue(allocator, left, .{ .string = .{ .value = captured, .is_input = false } }, ctx);
                }
            }
            return .none;
        },
        .macro_stmt => {
            // Register macro. Parser stores name in left (identifier node).
            if (node.left) |name_node| {
                if (name_node.kind == .identifier) {
                    if (name_node.name) |macro_name| {
                        try ctx.macros.put(macro_name, .{ .name = macro_name, .node = node });
                        // Also make it visible as a value so identifier lookup finds it? not needed
                    }
                }
            }
            return .none;
        },
        .call_stmt => {
            // Execute call statement
            if (node.callee) |c| {
                _ = try executeNode(allocator, c, ctx);
            }
            return .none;
        },
        .filter_stmt => {
            // Apply filter to body
            return .none;
        },
        .member => {
            const obj = try executeNode(allocator, node.object orelse return .undefined, ctx);
            if (node.property) |prop| {
                if (node.computed) {
                    if (prop.kind == .slice) {
                        return evalSlice(allocator, obj, prop, ctx);
                    }
                    // Evaluate index/key expression
                    const key = try executeNode(allocator, prop, ctx);
                    return getSubscript(obj, key);
                }
                if (prop.kind == .identifier) {
                    const pname = prop.name orelse prop.str orelse "";
                    if (pname.len > 0) return getAttribute(obj, pname);
                } else if (prop.kind == .integer) {
                    return getSubscript(obj, .{ .int = prop.int_val });
                } else if (prop.kind == .string) {
                    if (prop.str) |s| return getAttribute(obj, s);
                }
                // fallback: evaluate property
                const key = try executeNode(allocator, prop, ctx);
                if (key == .string) return getAttribute(obj, key.string.value);
                return getSubscript(obj, key);
            }
            return .undefined;
        },
        .call => {
            if (node.callee) |c| {
                // Method call: obj.method(...)
                if (c.kind == .member) {
                    const obj = try executeNode(allocator, c.object orelse return .undefined, ctx);
                    const method_name = if (c.property) |p| (p.name orelse p.str orelse "") else "";
                    var args = std.ArrayList(Value).empty;
                    defer args.deinit(allocator);
                    if (node.args) |arg_nodes| {
                        for (arg_nodes) |arg| {
                            if (arg.kind == .keyword_arg) {
                                const v = if (arg.value) |av| try executeNode(allocator, av, ctx) else .undefined;
                                try args.append(allocator, v);
                            } else {
                                const v = try executeNode(allocator, arg, ctx);
                                try args.append(allocator, v);
                            }
                        }
                    }
                    return callMethod(allocator, obj, method_name, args.items);
                }
                // Direct call: name(...)
                if (c.kind == .identifier) {
                    const fname = c.name orelse c.str orelse "";
                    // Evaluate args
                    var args = std.ArrayList(Value).empty;
                    defer args.deinit(allocator);
                    if (node.args) |arg_nodes| {
                        for (arg_nodes) |arg| {
                            if (arg.kind == .keyword_arg) {
                                const v = if (arg.value) |av| try executeNode(allocator, av, ctx) else .undefined;
                                try args.append(allocator, v);
                            } else {
                                const v = try executeNode(allocator, arg, ctx);
                                try args.append(allocator, v);
                            }
                        }
                    }
                    // namespace(...)
                    if (std.mem.eql(u8, fname, "namespace")) {
                        var obj = std.StringHashMap(Value).init(allocator);
                        if (node.args) |arg_nodes| {
                            var ai: usize = 0;
                            for (arg_nodes) |arg| {
                                if (arg.kind == .keyword_arg) {
                                    if (arg.key) |k| {
                                        const kn = k.name orelse k.str orelse "";
                                        if (kn.len > 0 and ai < args.items.len) {
                                            try obj.put(kn, args.items[ai]);
                                        }
                                    }
                                }
                                ai += 1;
                            }
                        }
                        return .{ .object = obj };
                    }
                    // raise_exception
                    if (std.mem.eql(u8, fname, "raise_exception")) {
                        return RuntimeError.InvalidOperation;
                    }
                    // Macro call
                    if (ctx.getMacro(fname)) |macro_def| {
                        return callMacro(allocator, macro_def, node.args orelse &.{}, ctx);
                    }
                    // range, etc. handled as filters/builtins
                    return applyFilterOrBuiltin(allocator, fname, args.items, ctx);
                }
                // General callee evaluation fallback
                _ = try executeNode(allocator, c, ctx);
            }
            return .undefined;
        },
        .array => {
            var arr = std.ArrayList(Value).empty;
            defer arr.deinit(allocator);
            if (node.values) |vals| {
                for (vals) |v| {
                    try arr.append(allocator, try executeNode(allocator, v, ctx));
                }
            }
            const slice = try arr.toOwnedSlice(allocator);
            return .{ .array = slice };
        },
        .object => {
            var obj = std.StringHashMap(Value).init(allocator);
            if (node.pair_keys) |keys| {
                if (node.pair_vals) |vals| {
                    for (keys, vals) |k, v| {
                        const kv = try executeNode(allocator, k, ctx);
                        const vv = try executeNode(allocator, v, ctx);
                        if (kv == .string) {
                            try obj.put(kv.string.value, vv);
                        }
                    }
                }
            }
            return .{ .object = obj };
        },
        .slice => {
            return .undefined; // slices are evaluated in computed member access
        },
        .spread => {
            return .undefined; // TODO
        },
        .keyword_arg => {
            return .undefined; // TODO
        },
        .tuple => {
            return .undefined; // TODO
        },
        .blank => return .none,
        .noop => return .none,
        .test_expr => {
            // is tests. Parser stores operand in .left and test id in .right.
            const operand = try executeNode(allocator, node.left orelse node.operand orelse return .undefined, ctx);
            const test_node = node.right orelse node.test_expr_child;
            var result = false;
            if (test_node) |te| {
                const test_name = blk: {
                    if (te.kind == .identifier) {
                        if (te.name) |n| break :blk n;
                        if (te.str) |s| break :blk s;
                    }
                    if (te.kind == .call) {
                        // is equalto(x), is divisibleby(n) etc - get callee name
                        if (te.callee) |c| {
                            if (c.kind == .identifier) {
                                if (c.name) |n| break :blk n;
                                if (c.str) |s| break :blk s;
                            }
                        }
                    }
                    break :blk "";
                };
                if (std.mem.eql(u8, test_name, "defined")) {
                    result = operand != .undefined;
                } else if (std.mem.eql(u8, test_name, "undefined")) {
                    result = operand == .undefined;
                } else if (std.mem.eql(u8, test_name, "none")) {
                    result = operand == .none;
                } else if (std.mem.eql(u8, test_name, "string")) {
                    result = operand == .string;
                } else if (std.mem.eql(u8, test_name, "number")) {
                    result = operand == .int or operand == .float;
                } else if (std.mem.eql(u8, test_name, "integer")) {
                    result = operand == .int;
                } else if (std.mem.eql(u8, test_name, "float")) {
                    result = operand == .float;
                } else if (std.mem.eql(u8, test_name, "boolean")) {
                    result = operand == .bool;
                } else if (std.mem.eql(u8, test_name, "iterable")) {
                    result = operand == .array or operand == .string or operand == .object;
                } else if (std.mem.eql(u8, test_name, "mapping")) {
                    result = operand == .object;
                } else if (std.mem.eql(u8, test_name, "sequence")) {
                    result = operand == .array or operand == .string;
                } else if (std.mem.eql(u8, test_name, "true")) {
                    result = operand == .bool and operand.bool == true;
                } else if (std.mem.eql(u8, test_name, "false")) {
                    result = operand == .bool and operand.bool == false;
                } else if (std.mem.eql(u8, test_name, "equalto") or std.mem.eql(u8, test_name, "eq") or std.mem.eql(u8, test_name, "sameas")) {
                    if (te.kind == .call and te.args != null and te.args.?.len >= 1) {
                        const arg = try executeNode(allocator, te.args.?[0], ctx);
                        result = valueEqual(operand, arg);
                    }
                } else {
                    result = builtins.runTest(test_name, operand);
                }
            }
            if (node.negate) result = !result;
            return .{ .bool = result };
        },
        .filter_expr => {
            const operand = try executeNode(allocator, node.operand orelse return .undefined, ctx);
            if (node.filter) |f| {
                var fargs_list = std.ArrayList(Value).empty;
                defer fargs_list.deinit(allocator);
                try fargs_list.append(allocator, operand);
                var fname: []const u8 = "";
                if (f.kind == .call) {
                    if (f.callee) |c| {
                        if (c.kind == .identifier) {
                            fname = c.name orelse c.str orelse "";
                        }
                    }
                    if (f.args) |fa_nodes| {
                        for (fa_nodes) |fa| {
                            if (fa.kind == .keyword_arg) {
                                // skip kwargs for now in simple filters
                                if (fa.value) |v| try fargs_list.append(allocator, try executeNode(allocator, v, ctx));
                            } else {
                                try fargs_list.append(allocator, try executeNode(allocator, fa, ctx));
                            }
                        }
                    }
                } else if (f.kind == .identifier) {
                    fname = f.name orelse f.str orelse "";
                }
                if (fname.len > 0) {
                    return applyFilterOrBuiltin(allocator, fname, fargs_list.items, ctx);
                }
            }
            return operand;
        },
        else => return .undefined,
    }
}

fn isTruthy(v: Value) bool {
    return switch (v) {
        .none, .undefined => false,
        .bool => |b| b,
        .int => |i| i != 0,
        .float => |f| f != 0.0,
        .string => |s| s.value.len > 0,
        .array => |a| a.len > 0,
        .object => |o| o.count() > 0,
    };
}

fn negateValue(v: Value) Value {
    return switch (v) {
        .int => |i| .{ .int = -i },
        .float => |f| .{ .float = -f },
        else => .undefined,
    };
}

fn evalBinary(op: []const u8, left: Value, right: Value) Value {
    // Arithmetic
    if (std.mem.eql(u8, op, "+")) {
        if (left == .int and right == .int) return .{ .int = left.int + right.int };
        if (left == .float or right == .float) {
            const lf: f64 = if (left == .int) @floatFromInt(left.int) else if (left == .float) left.float else 0;
            const rf: f64 = if (right == .int) @floatFromInt(right.int) else if (right == .float) right.float else 0;
            return .{ .float = lf + rf };
        }
        // String concatenation (Jinja uses + for strings too in some contexts)
        if (left == .string and right == .string) {
            return .undefined; // needs allocator
        }
    }
    if (std.mem.eql(u8, op, "-")) {
        if (left == .int and right == .int) return .{ .int = left.int - right.int };
        const lf: f64 = if (left == .int) @floatFromInt(left.int) else if (left == .float) left.float else 0;
        const rf: f64 = if (right == .int) @floatFromInt(right.int) else if (right == .float) right.float else 0;
        return .{ .float = lf - rf };
    }
    if (std.mem.eql(u8, op, "*")) {
        if (left == .int and right == .int) return .{ .int = left.int * right.int };
        const lf: f64 = if (left == .int) @floatFromInt(left.int) else if (left == .float) left.float else 0;
        const rf: f64 = if (right == .int) @floatFromInt(right.int) else if (right == .float) right.float else 0;
        return .{ .float = lf * rf };
    }
    if (std.mem.eql(u8, op, "/")) {
        const lf: f64 = if (left == .int) @floatFromInt(left.int) else if (left == .float) left.float else 0;
        const rf: f64 = if (right == .int) @floatFromInt(right.int) else if (right == .float) right.float else 0;
        if (rf == 0) return .undefined; // division by zero
        return .{ .float = lf / rf };
    }
    if (std.mem.eql(u8, op, "//")) {
        if (left == .int and right == .int) {
            if (right.int == 0) return .undefined;
            return .{ .int = @divTrunc(left.int, right.int) };
        }
    }
    if (std.mem.eql(u8, op, "%")) {
        if (left == .int and right == .int) {
            if (right.int == 0) return .undefined;
            return .{ .int = @rem(left.int, right.int) };
        }
    }
    if (std.mem.eql(u8, op, "**")) {
        if (left == .int and right == .int) {
            // Simple integer power
            var result: i64 = 1;
            const base = left.int;
            var exp = right.int;
            if (exp < 0) return .undefined;
            while (exp > 0) : (exp -= 1) {
                result *= base;
            }
            return .{ .int = result };
        }
    }
    // Comparison
    if (std.mem.eql(u8, op, "==")) {
        return .{ .bool = valueEqual(left, right) };
    }
    if (std.mem.eql(u8, op, "!=")) {
        return .{ .bool = !valueEqual(left, right) };
    }
    if (std.mem.eql(u8, op, "<")) {
        return .{ .bool = compareValues(left, right) < 0 };
    }
    if (std.mem.eql(u8, op, ">")) {
        return .{ .bool = compareValues(left, right) > 0 };
    }
    if (std.mem.eql(u8, op, "<=")) {
        return .{ .bool = compareValues(left, right) <= 0 };
    }
    if (std.mem.eql(u8, op, ">=")) {
        return .{ .bool = compareValues(left, right) >= 0 };
    }
    // Logical
    if (std.mem.eql(u8, op, "and")) {
        if (!isTruthy(left)) return left;
        return right;
    }
    if (std.mem.eql(u8, op, "or")) {
        if (isTruthy(left)) return left;
        return right;
    }
    // Membership
    if (std.mem.eql(u8, op, "in")) {
        return .{ .bool = containsValue(right, left) };
    }
    if (std.mem.eql(u8, op, "not in")) {
        return .{ .bool = !containsValue(right, left) };
    }
    return .undefined;
}

fn valueEqual(a: Value, b: Value) bool {
    if (a == .int and b == .int) return a.int == b.int;
    if (a == .float and b == .float) return a.float == b.float;
    if (a == .string and b == .string) return std.mem.eql(u8, a.string.value, b.string.value);
    if (a == .bool and b == .bool) return a.bool == b.bool;
    if (a == .none and b == .none) return true;
    if (a == .undefined and b == .undefined) return true;
    return false;
}

fn compareValues(a: Value, b: Value) i32 {
    if (a == .int and b == .int) {
        if (a.int < b.int) return -1;
        if (a.int > b.int) return 1;
        return 0;
    }
    if (a == .string and b == .string) {
        const o = std.mem.order(u8, a.string.value, b.string.value);
        return switch (o) {
            .lt => -1,
            .gt => 1,
            .eq => 0,
        };
    }
    return 0;
}

fn containsValue(container: Value, item: Value) bool {
    switch (container) {
        .array => |arr| {
            for (arr) |v| {
                if (valueEqual(v, item)) return true;
            }
            return false;
        },
        .string => |s| {
            if (item == .string) {
                return std.mem.indexOf(u8, s.value, item.string.value) != null;
            }
            return false;
        },
        .object => |o| {
            if (item == .string) {
                return o.contains(item.string.value);
            }
            return false;
        },
        else => return false,
    }
}

fn valueToSlice(v: Value) []const Value {
    switch (v) {
        .array => |a| return a,
        .string => |s| {
            // Return empty for strings (iteration over chars not implemented)
            _ = s;
            return &.{};
        },
        else => return &.{},
    }
}

fn getAttribute(obj: Value, name: []const u8) Value {
    switch (obj) {
        .object => |o| {
            if (o.get(name)) |v| return v;
            return .undefined;
        },
        .array => |a| {
            if (std.mem.eql(u8, name, "length") or std.mem.eql(u8, name, "__len__")) {
                return .{ .int = @intCast(a.len) };
            }
            return .undefined;
        },
        .string => |s| {
            if (std.mem.eql(u8, name, "length") or std.mem.eql(u8, name, "__len__")) {
                return .{ .int = @intCast(s.value.len) };
            }
            return .undefined;
        },
        else => return .undefined,
    }
}

fn valueToString(allocator: std.mem.Allocator, v: Value) ![]u8 {
    return switch (v) {
        .none, .undefined => try allocator.dupe(u8, ""),
        .bool => |b| try allocator.dupe(u8, if (b) "True" else "False"),
        .int => |i| try std.fmt.allocPrint(allocator, "{d}", .{i}),
        .float => |f| try std.fmt.allocPrint(allocator, "{d}", .{f}),
        .string => |s| try allocator.dupe(u8, s.value),
        .array, .object => try allocator.dupe(u8, ""),
    };
}

fn assignValue(allocator: std.mem.Allocator, target: *Node, val: Value, ctx: *Context) RuntimeError!void {
    switch (target.kind) {
        .identifier => {
            if (target.name) |name| {
                try ctx.set(name, val);
            }
        },
        .member => {
            // ns.attr = val  -> mutate the object in-place
            const obj_node = target.object orelse return;
            if (obj_node.kind == .identifier) {
                const obj_name = obj_node.name orelse return;
                if (ctx.getPtr(obj_name)) |obj_ptr| {
                    if (obj_ptr.* == .object) {
                        if (target.property) |prop| {
                            const pname = prop.name orelse prop.str orelse "";
                            if (pname.len > 0) {
                                try obj_ptr.object.put(pname, val);
                            }
                        }
                    }
                }
            }
        },
        .tuple => {
            // tuple unpacking: (a, b) = ...
            if (target.values) |vals| {
                if (val == .array) {
                    for (vals, 0..) |v_node, i| {
                        if (i < val.array.len) {
                            try assignValue(allocator, v_node, val.array[i], ctx);
                        } else {
                            try assignValue(allocator, v_node, .undefined, ctx);
                        }
                    }
                }
            }
        },
        else => {},
    }
}

fn bindLoopVar(allocator: std.mem.Allocator, ctx: *Context, loopvar: ?*Node, item: Value) RuntimeError!void {
    if (loopvar) |lv| {
        if (lv.kind == .identifier) {
            const name = lv.name orelse "_";
            try ctx.set(name, item);
        } else if (lv.kind == .tuple) {
            if (lv.values) |vals| {
                if (item == .array) {
                    for (vals, 0..) |v_node, i| {
                        if (v_node.kind == .identifier) {
                            const name = v_node.name orelse "_";
                            if (i < item.array.len) {
                                try ctx.set(name, item.array[i]);
                            } else {
                                try ctx.set(name, .undefined);
                            }
                        }
                    }
                } else {
                    // single value fallback
                    for (vals, 0..) |v_node, i| {
                        if (v_node.kind == .identifier) {
                            const name = v_node.name orelse "_";
                            if (i == 0) {
                                try ctx.set(name, item);
                            } else {
                                try ctx.set(name, .undefined);
                            }
                        }
                    }
                }
            }
        } else {
            try ctx.set("_", item);
        }
    } else {
        try ctx.set("_", item);
    }
    _ = allocator;
}

fn callMacro(allocator: std.mem.Allocator, macro_def: MacroDef, arg_nodes: []const *Node, caller_ctx: *Context) RuntimeError!Value {
    var macro_ctx = Context.init(allocator);
    macro_ctx.parent = caller_ctx;
    macro_ctx.current_time = caller_ctx.current_time;
    defer {
        macro_ctx.env.deinit();
        macro_ctx.globals.deinit();
        macro_ctx.macros.deinit();
        macro_ctx.output.deinit(allocator);
    }

    // Bind parameters: evaluate defaults and positional/keyword args
    const params = macro_def.node.args orelse &.{};
    // First pass: set defaults
    for (params) |param| {
        if (param.kind == .keyword_arg) {
            if (param.key) |k| {
                const pname = k.name orelse k.str orelse "";
                if (pname.len > 0) {
                    const defval = if (param.value) |v| try executeNode(allocator, v, caller_ctx) else .undefined;
                    try macro_ctx.set(pname, defval);
                }
            }
        } else if (param.kind == .identifier) {
            if (param.name) |pname| {
                try macro_ctx.set(pname, .undefined);
            }
        }
    }
    // Bind positional args
    var pos_idx: usize = 0;
    var param_names = std.ArrayList([]const u8).empty;
    defer param_names.deinit(allocator);
    for (params) |param| {
        if (param.kind == .identifier) {
            try param_names.append(allocator, param.name orelse "");
        } else if (param.kind == .keyword_arg) {
            if (param.key) |k| {
                try param_names.append(allocator, k.name orelse k.str orelse "");
            } else {
                try param_names.append(allocator, "");
            }
        } else {
            try param_names.append(allocator, "");
        }
    }
    for (arg_nodes) |arg| {
        if (arg.kind == .keyword_arg) {
            if (arg.key) |k| {
                const kn = k.name orelse k.str orelse "";
                if (kn.len > 0) {
                    const v = if (arg.value) |av| try executeNode(allocator, av, caller_ctx) else .undefined;
                    try macro_ctx.set(kn, v);
                }
            }
        } else {
            const v = try executeNode(allocator, arg, caller_ctx);
            if (pos_idx < param_names.items.len and param_names.items[pos_idx].len > 0) {
                try macro_ctx.set(param_names.items[pos_idx], v);
            }
            pos_idx += 1;
        }
    }

    // Execute body
    for (macro_def.node.body orelse &.{}) |stmt| {
        if (isOutputNode(stmt)) {
            _ = try executeNode(allocator, stmt, &macro_ctx);
        } else {
            const val = try executeNode(allocator, stmt, &macro_ctx);
            const str = try valueToString(allocator, val);
            defer allocator.free(str);
            try macro_ctx.appendOutput(str);
        }
    }
    const captured = try allocator.dupe(u8, macro_ctx.output.items);
    return .{ .string = .{ .value = captured, .is_input = false } };
}

fn callMethod(allocator: std.mem.Allocator, obj: Value, method: []const u8, args: []const Value) RuntimeError!Value {
    if (obj == .string) {
        const s = obj.string.value;
        if (std.mem.eql(u8, method, "startswith")) {
            if (args.len >= 1 and args[0] == .string) {
                return .{ .bool = std.mem.startsWith(u8, s, args[0].string.value) };
            }
            return .{ .bool = false };
        }
        if (std.mem.eql(u8, method, "endswith")) {
            if (args.len >= 1 and args[0] == .string) {
                return .{ .bool = std.mem.endsWith(u8, s, args[0].string.value) };
            }
            return .{ .bool = false };
        }
        if (std.mem.eql(u8, method, "split")) {
            const sep = if (args.len >= 1 and args[0] == .string) args[0].string.value else null;
            var result = std.ArrayList(Value).empty;
            if (sep) |sep_str| {
                if (sep_str.len == 0) {
                    // split on empty string not really valid but handle
                    const duped = allocator.dupe(u8, s) catch return .undefined;
                    result.append(allocator, .{ .string = .{ .value = duped, .is_input = false } }) catch return .undefined;
                } else {
                    var it = std.mem.splitSequence(u8, s, sep_str);
                    while (it.next()) |part| {
                        const duped = allocator.dupe(u8, part) catch return .undefined;
                        result.append(allocator, .{ .string = .{ .value = duped, .is_input = false } }) catch return .undefined;
                    }
                }
            } else {
                // split on whitespace
                var it = std.mem.tokenizeAny(u8, s, " \t\n\r");
                while (it.next()) |part| {
                    const duped = allocator.dupe(u8, part) catch return .undefined;
                    result.append(allocator, .{ .string = .{ .value = duped, .is_input = false } }) catch return .undefined;
                }
            }
            const slice = result.toOwnedSlice(allocator) catch return .undefined;
            return .{ .array = slice };
        }
        if (std.mem.eql(u8, method, "rstrip")) {
            const chars = if (args.len >= 1 and args[0] == .string) args[0].string.value else " \t\n\r";
            var end = s.len;
            while (end > 0) {
                const c = s[end - 1];
                var found = false;
                for (chars) |ch| {
                    if (ch == c) {
                        found = true;
                        break;
                    }
                }
                if (!found) break;
                end -= 1;
            }
            const duped = allocator.dupe(u8, s[0..end]) catch return .undefined;
            return .{ .string = .{ .value = duped, .is_input = false } };
        }
        if (std.mem.eql(u8, method, "lstrip")) {
            const chars = if (args.len >= 1 and args[0] == .string) args[0].string.value else " \t\n\r";
            var start: usize = 0;
            while (start < s.len) {
                const c = s[start];
                var found = false;
                for (chars) |ch| {
                    if (ch == c) {
                        found = true;
                        break;
                    }
                }
                if (!found) break;
                start += 1;
            }
            const duped = allocator.dupe(u8, s[start..]) catch return .undefined;
            return .{ .string = .{ .value = duped, .is_input = false } };
        }
        if (std.mem.eql(u8, method, "strip")) {
            const chars = if (args.len >= 1 and args[0] == .string) args[0].string.value else " \t\n\r";
            var start: usize = 0;
            while (start < s.len) {
                var found = false;
                for (chars) |ch| {
                    if (ch == s[start]) {
                        found = true;
                        break;
                    }
                }
                if (!found) break;
                start += 1;
            }
            var end = s.len;
            while (end > start) {
                var found = false;
                for (chars) |ch| {
                    if (ch == s[end - 1]) {
                        found = true;
                        break;
                    }
                }
                if (!found) break;
                end -= 1;
            }
            const duped = allocator.dupe(u8, s[start..end]) catch return .undefined;
            return .{ .string = .{ .value = duped, .is_input = false } };
        }
        if (std.mem.eql(u8, method, "upper")) {
            const buf = allocator.alloc(u8, s.len) catch return .undefined;
            for (s, 0..) |c, i| buf[i] = std.ascii.toUpper(c);
            return .{ .string = .{ .value = buf, .is_input = false } };
        }
        if (std.mem.eql(u8, method, "lower")) {
            const buf = allocator.alloc(u8, s.len) catch return .undefined;
            for (s, 0..) |c, i| buf[i] = std.ascii.toLower(c);
            return .{ .string = .{ .value = buf, .is_input = false } };
        }
        if (std.mem.eql(u8, method, "replace")) {
            if (args.len >= 2 and args[0] == .string and args[1] == .string) {
                const old_s = args[0].string.value;
                const new_s = args[1].string.value;
                var result = std.ArrayList(u8).empty;
                defer result.deinit(allocator);
                var i: usize = 0;
                while (i < s.len) {
                    if (old_s.len > 0 and i + old_s.len <= s.len and std.mem.eql(u8, s[i .. i + old_s.len], old_s)) {
                        result.appendSlice(allocator, new_s) catch return .undefined;
                        i += old_s.len;
                    } else {
                        result.append(allocator, s[i]) catch return .undefined;
                        i += 1;
                    }
                }
                const buf = result.toOwnedSlice(allocator) catch return .undefined;
                return .{ .string = .{ .value = buf, .is_input = false } };
            }
            return obj;
        }
    }
    // Object/dict methods
    if (obj == .object) {
        if (std.mem.eql(u8, method, "get")) {
            if (args.len >= 1 and args[0] == .string) {
                if (obj.object.get(args[0].string.value)) |v| return v;
                if (args.len >= 2) return args[1];
                return .none;
            }
        }
        if (std.mem.eql(u8, method, "items")) {
            return builtins.applyFilter(allocator, "items", &.{obj});
        }
        if (std.mem.eql(u8, method, "keys")) {
            return builtins.applyFilter(allocator, "keys", &.{obj});
        }
        if (std.mem.eql(u8, method, "values")) {
            return builtins.applyFilter(allocator, "values", &.{obj});
        }
    }
    if (obj == .array) {
        if (std.mem.eql(u8, method, "append")) {
            // Not directly mutable through value; best effort no-op
            return .none;
        }
    }
    return .undefined;
}

fn getSubscript(obj: Value, key: Value) Value {
    switch (obj) {
        .array => |a| {
            if (key == .int) {
                var idx = key.int;
                if (idx < 0) idx = @as(i64, @intCast(a.len)) + idx;
                if (idx < 0 or idx >= @as(i64, @intCast(a.len))) return .undefined;
                return a[@intCast(idx)];
            }
        },
        .object => |o| {
            if (key == .string) {
                if (o.get(key.string.value)) |v| return v;
            }
        },
        .string => |s| {
            if (key == .int) {
                var idx = key.int;
                if (idx < 0) idx = @as(i64, @intCast(s.value.len)) + idx;
                if (idx < 0 or idx >= @as(i64, @intCast(s.value.len))) return .undefined;
                // return single-char string
                return .{ .string = .{ .value = s.value[@intCast(idx) .. @as(usize, @intCast(idx)) + 1], .is_input = false } };
            }
        },
        else => {},
    }
    return .undefined;
}

fn evalSlice(allocator: std.mem.Allocator, obj: Value, slice_node: *Node, ctx: *Context) RuntimeError!Value {
    if (obj != .array) return .undefined;
    const arr = obj.array;
    const len_i: i64 = @intCast(arr.len);

    var step: i64 = 1;
    if (slice_node.slice_step) |s| {
        const sv = try executeNode(allocator, s, ctx);
        if (sv == .int) step = sv.int else if (sv != .undefined and sv != .none) step = 1;
    }
    if (step == 0) return .{ .array = &.{} };

    var start: i64 = if (step > 0) 0 else len_i - 1;
    var stop: i64 = if (step > 0) len_i else -len_i - 1;

    if (slice_node.slice_start) |s| {
        const sv = try executeNode(allocator, s, ctx);
        if (sv == .int) {
            start = sv.int;
            if (start < 0) start += len_i;
            if (step > 0) {
                if (start < 0) start = 0;
                if (start > len_i) start = len_i;
            } else {
                if (start >= len_i) start = len_i - 1;
                if (start < -1) start = -1;
            }
        }
    } else {
        if (step < 0) start = len_i - 1 else start = 0;
    }

    if (slice_node.slice_stop) |s| {
        const sv = try executeNode(allocator, s, ctx);
        if (sv == .int) {
            stop = sv.int;
            if (stop < 0) stop += len_i;
            if (step > 0) {
                if (stop < 0) stop = 0;
                if (stop > len_i) stop = len_i;
            } else {
                // for negative step, stop bound is -1 (exclusive in python terms)
                if (stop < -1) stop = -1;
                if (stop >= len_i) stop = len_i - 1;
            }
        }
    } else {
        if (step < 0) stop = -1 else stop = len_i;
    }

    var result = std.ArrayList(Value).empty;
    if (step > 0) {
        var i = start;
        while (i < stop) : (i += step) {
            if (i >= 0 and i < len_i) {
                result.append(allocator, arr[@intCast(i)]) catch return .undefined;
            }
        }
    } else {
        var i = start;
        while (i > stop) : (i += step) {
            if (i >= 0 and i < len_i) {
                result.append(allocator, arr[@intCast(i)]) catch return .undefined;
            }
        }
    }
    const slice = result.toOwnedSlice(allocator) catch return .undefined;
    return .{ .array = slice };
}

fn applyFilterOrBuiltin(allocator: std.mem.Allocator, name: []const u8, args: []const Value, ctx: *Context) RuntimeError!Value {
    _ = ctx;
    // safe filter: no-op (marks as safe in Jinja, we don't have autoescape)
    if (std.mem.eql(u8, name, "safe")) {
        if (args.len > 0) return args[0];
        return .undefined;
    }
    // e filter (escape) - basic
    if (std.mem.eql(u8, name, "e") or std.mem.eql(u8, name, "escape")) {
        if (args.len > 0) return args[0];
        return .undefined;
    }
    return builtins.applyFilter(allocator, name, args);
}

/// Render a template to a string.
pub fn render(allocator: std.mem.Allocator, source: []const u8, ctx: *Context) ![]const u8 {
    var parse_result = try parser.parse(allocator, source);
    defer parse_result.deinit();
    return renderAst(allocator, parse_result.root, ctx);
}

/// Render a pre-parsed AST into `ctx` and return the output string.
/// The caller owns the returned slice. `ctx.output` is cleared before rendering.
pub fn renderAst(allocator: std.mem.Allocator, root: *Node, ctx: *Context) ![]const u8 {
    ctx.output.clearRetainingCapacity();
    // El dag de evaluación produce strings temporales (concatenaciones,
    // filtros, salida de macros) que se consumen en expresiones anidadas y no
    // tienen un punto de liberación único: liberarlos en su sitio exige saber
    // si escapan, y liberarlos en el llamador era imposible. Una arena por
    // render los libera todos de golpe; solo la salida final se copia al
    // allocator del llamador, que es el único dueño de lo que se devuelve.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    _ = try executeNode(arena.allocator(), root, ctx);
    return try allocator.dupe(u8, ctx.output.items);
}

test "runtime: basic text" {
    const allocator = std.testing.allocator;
    var ctx = Context.init(allocator);
    defer ctx.deinit();
    var res = try parser.parse(allocator, "Hello world");
    defer res.deinit();
    const out = try render(allocator, "Hello world", &ctx);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("Hello world", out);
}

test "runtime: expression" {
    const allocator = std.testing.allocator;
    var ctx = Context.init(allocator);
    defer ctx.deinit();
    try ctx.set("name", .{ .string = .{ .value = "Alice", .is_input = false } });
    const out = try render(allocator, "Hello {{ name }}!", &ctx);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("Hello Alice!", out);
}

test "runtime: if statement" {
    const allocator = std.testing.allocator;
    var ctx = Context.init(allocator);
    defer ctx.deinit();
    try ctx.set("x", .{ .int = 5 });
    const out = try render(allocator, "{% if x > 3 %}big{% else %}small{% endif %}", &ctx);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("big", out);
}

test "runtime: for loop" {
    const allocator = std.testing.allocator;
    var ctx = Context.init(allocator);
    defer ctx.deinit();
    var arr = [_]Value{ .{ .int = 1 }, .{ .int = 2 }, .{ .int = 3 } };
    try ctx.set("items", .{ .array = &arr });
    const out = try render(allocator, "{% for i in items %}{{ i }}{% endfor %}", &ctx);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("123", out);
}

test "runtime: set variable" {
    const allocator = std.testing.allocator;
    var ctx = Context.init(allocator);
    defer ctx.deinit();
    const out = try render(allocator, "{% set x = 5 %}{{ x }}", &ctx);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("5", out);
}

test "runtime: macro output no filtra memoria (arena por render)" {
    // Regresión del leak de `callMacro`: los strings que produce una macro se
    // consumen en expresiones anidadas (`~`, filtros) y no tienen un punto de
    // liberación único. testing.allocator falla si queda una asignación viva.
    const allocator = std.testing.allocator;
    var ctx = Context.init(allocator);
    defer ctx.deinit();
    const tpl =
        "{% macro saludo(n) %}Hola {{ n }}{% endmacro %}" ++
        "{{ saludo('Ana') ~ ' y ' ~ saludo('Luis') }}";
    const out = try render(allocator, tpl, &ctx);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("Hola Ana y Hola Luis", out);
}
