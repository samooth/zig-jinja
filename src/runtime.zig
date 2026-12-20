//! Jinja2 runtime for zig-ai (Fase 4).
//!
//! Executes a parsed AST (from parser.zig) with a given context and produces
//! the output string. Mirrors `common/jinja/runtime.cpp` from llama.cpp.
//!
//! Diseño: intérprete sobre un AST de datos con vocabulario cerrado de nodos
//! (`parser.Kind`). No hay generación de código, JIT ni compilación a código
//! nativo: la plantilla nunca se convierte en código ejecutable del host.
//!
//! Scope: minimal viable runtime for chat templates. Handles:
//! - text, expressions, if/for/set, binary/unary ops, member access, calls, filters

const std = @import("std");
const parser = @import("parser.zig");
const value = @import("value.zig");
const builtins = @import("builtins.zig");
const lexer = @import("lexer.zig");
const esc = @import("escape.zig");

pub const Node = parser.Node;
pub const Kind = parser.Kind;
pub const Value = value.Value;

pub const RuntimeError = error{
    UndefinedVariable,
    TypeMismatch,
    DivisionByZero,
    InvalidOperation,
    RecursionLimit,
    ResourceLimit,
    OutOfMemory,
};

/// Topes de recursos de un render. Ajustables por contexto
/// (`ctx.limits.max_steps = ...`); los valores por defecto acotan plantillas
/// hostiles sin molestar a chat templates normales.
pub const Limits = struct {
    /// Bytes acumulados en el buffer de salida de cada scope.
    max_output_bytes: usize = 16 * 1024 * 1024,
    /// Bytes reservados en la arena de evaluación del render.
    max_arena_bytes: usize = 64 * 1024 * 1024,
    /// Iteraciones de bucle y llamadas a macro de todo el render.
    max_steps: usize = 1_000_000,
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
    globals: std.StringHashMap(Value), // reservado: render no lo consulta
    macros: std.StringHashMap(MacroDef), // macro definitions
    output: std.ArrayList(u8),
    parent: ?*Context,
    current_time: i64,
    /// Profundidad de evaluación del AST en este contexto. Acota la recursión
    /// de `executeNode` (cadenas de miembros/binarias y macros recursivas).
    eval_depth: usize = 0,
    /// Identidades (metadata del hashmap) de los objetos creados por
    /// `namespace()` en este render. Solo esos objetos aceptan la asignación
    /// de atributos `{% set ns.attr = v %}`, como en Jinja.
    namespaces: std.ArrayListUnmanaged(*const anyopaque),
    /// Modo de escapado de la salida (opt-in; por defecto, sin autoescape).
    autoescape: esc.Autoescape = .off,
    /// Estado del marcado HTML cuando `autoescape == .html`.
    html: esc.HtmlContext = .{},
    /// Topes de recursos del render.
    limits: Limits = .{},
    /// Bytes ya emitidos en este buffer (para `max_output_bytes`).
    output_bytes: usize = 0,
    /// Contador compartido de pasos del render; null fuera de `renderAst`.
    steps: ?*usize = null,

    pub fn init(allocator: std.mem.Allocator) Context {
        var ctx = Context{
            .allocator = allocator,
            .env = std.StringHashMap(Value).init(allocator),
            .globals = std.StringHashMap(Value).init(allocator),
            .macros = std.StringHashMap(MacroDef).init(allocator),
            .output = std.ArrayList(u8).empty,
            .parent = null,
            .current_time = 0,
            .namespaces = .empty,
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
        self.namespaces.deinit(self.allocator);
    }

    /// Identidad estable de un objeto: su metadata de hashmap. Las copias del
    /// `Value` comparten la metadata; un `put` que crece el mapa la reasigna y
    /// el registro se actualiza con `rekeyNamespace`.
    fn objectIdentity(map: std.StringHashMap(Value)) ?*const anyopaque {
        const metadata = map.unmanaged.metadata orelse return null;
        return @ptrCast(metadata);
    }

    pub fn registerNamespace(self: *Context, map: std.StringHashMap(Value)) !void {
        // `namespace()` reserva capacidad antes de registrarse, así que la
        // metadata nunca es null aquí.
        const identity = objectIdentity(map) orelse return;
        try self.namespaces.append(self.allocator, identity);
    }

    pub fn isNamespace(self: *Context, map: std.StringHashMap(Value)) bool {
        const identity = objectIdentity(map) orelse return false;
        var scope: ?*Context = self;
        while (scope) |s| : (scope = s.parent) {
            for (s.namespaces.items) |known| {
                if (known == identity) return true;
            }
        }
        return false;
    }

    pub fn rekeyNamespace(self: *Context, old: *const anyopaque, map: std.StringHashMap(Value)) void {
        const new = objectIdentity(map) orelse return;
        if (old == new) return;
        var scope: ?*Context = self;
        while (scope) |s| : (scope = s.parent) {
            for (s.namespaces.items) |*known| {
                if (known.* == old) {
                    known.* = new;
                    return;
                }
            }
        }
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
        try self.reserveOutput(s.len);
        try self.output.appendSlice(self.allocator, s);
        // Marcado de confianza: mantiene el estado del contexto HTML.
        if (self.autoescape == .html) self.html.feed(s);
    }

    /// Añade texto ya escapado: es dato inerte, no altera el estado HTML.
    pub fn appendEscaped(self: *Context, s: []const u8) !void {
        try self.reserveOutput(s.len);
        try self.output.appendSlice(self.allocator, s);
    }

    fn reserveOutput(self: *Context, n: usize) RuntimeError!void {
        if (n > self.limits.max_output_bytes -| self.output_bytes) return error.ResourceLimit;
        self.output_bytes += n;
    }

    /// Cuenta un paso del render (iteración de bucle, llamada a macro).
    pub fn step(self: *Context) RuntimeError!void {
        if (self.steps) |steps| {
            if (steps.* >= self.limits.max_steps) return error.ResourceLimit;
            steps.* += 1;
        }
    }
};

/// Environment: holds filters and tests.
///
/// Reservado: `render` NO lo consulta, así que un filtro registrado aquí no
/// se ejecuta desde una plantilla. Si en el futuro se cablea, cada filtro es
/// código de confianza del host con sus privilegios completos (el motor no
/// puede sandboxear un function pointer): no expongas E/S de sistema ni
/// evaluación dinámica detrás de un filtro accesible por plantillas.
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
///
/// No aplica los presupuestos de `render`/`renderAst`: si ejecutas AST de
/// plantillas no confiables directamente, configura tu propio allocator con
/// límite. Para el camino normal usa `renderAst`.
pub fn execute(allocator: std.mem.Allocator, node: *Node, ctx: *Context) RuntimeError!Value {
    return executeNode(allocator, node, ctx);
}

const max_eval_depth: usize = 256;

fn executeNode(allocator: std.mem.Allocator, node: *Node, ctx: *Context) RuntimeError!Value {
    if (ctx.eval_depth >= max_eval_depth) return error.RecursionLimit;
    ctx.eval_depth += 1;
    defer ctx.eval_depth -= 1;
    switch (node.kind) {
        .program => {
            for (node.body orelse &.{}) |stmt| {
                if (isOutputNode(stmt)) {
                    _ = try executeNode(allocator, stmt, ctx);
                } else {
                    try emitValue(allocator, ctx, try executeNode(allocator, stmt, ctx));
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
                        try emitValue(allocator, ctx, try executeNode(allocator, stmt, ctx));
                    }
                }
            } else {
                if (node.alternate) |alt| {
                    for (alt) |stmt| {
                        if (isOutputNode(stmt)) {
                            _ = try executeNode(allocator, stmt, ctx);
                        } else {
                            try emitValue(allocator, ctx, try executeNode(allocator, stmt, ctx));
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
            child_ctx.eval_depth = ctx.eval_depth;
            child_ctx.autoescape = ctx.autoescape;
            child_ctx.html = ctx.html;
            child_ctx.limits = ctx.limits;
            child_ctx.steps = ctx.steps;
            defer child_ctx.deinit();

            const items = valueToSlice(iterable);
            if (items.len == 0) {
                if (node.alternate) |alt| {
                    for (alt) |stmt| {
                        if (isOutputNode(stmt)) {
                            _ = try executeNode(allocator, stmt, ctx);
                        } else {
                            try emitValue(allocator, ctx, try executeNode(allocator, stmt, ctx));
                        }
                    }
                }
                return .none;
            }
            for (items, 0..) |item, idx| {
                try ctx.step();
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
                        try emitValue(allocator, &child_ctx, try executeNode(allocator, stmt, &child_ctx));
                    }
                }
                loop_obj.deinit();
                try child_ctx.set("loop", .undefined);
                try ctx.appendOutput(child_ctx.output.items);
                child_ctx.output.clearRetainingCapacity();
                child_ctx.output_bytes = 0;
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
                cap_ctx.eval_depth = ctx.eval_depth;
                cap_ctx.autoescape = ctx.autoescape;
                cap_ctx.html = ctx.html;
                cap_ctx.limits = ctx.limits;
                cap_ctx.steps = ctx.steps;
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
                        try emitValue(allocator, &cap_ctx, try executeNode(allocator, stmt, &cap_ctx));
                    }
                }
                const captured = try allocator.dupe(u8, cap_ctx.output.items);
                if (node.left) |left| {
                    try assignValue(allocator, left, .{ .markup = .{ .value = captured, .is_input = false } }, ctx);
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
                    return callMethod(allocator, obj.demoteMarkup(), method_name, args.items);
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
                        // Capacidad mínima: la metadata debe existir para que
                        // `set ns.attr` pueda identificar el namespace.
                        try obj.ensureTotalCapacity(1);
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
                        try ctx.registerNamespace(obj);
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
                    result = operand.isStringLike();
                } else if (std.mem.eql(u8, test_name, "number")) {
                    result = operand == .int or operand == .float;
                } else if (std.mem.eql(u8, test_name, "integer")) {
                    result = operand == .int;
                } else if (std.mem.eql(u8, test_name, "float")) {
                    result = operand == .float;
                } else if (std.mem.eql(u8, test_name, "boolean")) {
                    result = operand == .bool;
                } else if (std.mem.eql(u8, test_name, "iterable")) {
                    result = operand == .array or operand.isStringLike() or operand == .object;
                } else if (std.mem.eql(u8, test_name, "mapping")) {
                    result = operand == .object;
                } else if (std.mem.eql(u8, test_name, "sequence")) {
                    result = operand == .array or operand.isStringLike();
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

/// Emite el valor de una expresión según el modo de escapado.
fn emitValue(allocator: std.mem.Allocator, ctx: *Context, val: Value) RuntimeError!void {
    if (ctx.autoescape == .off) {
        const str = try valueToString(allocator, val);
        defer allocator.free(str);
        try ctx.appendOutput(str);
        return;
    }
    if (val == .markup) {
        // Marcado de confianza: se emite tal cual y se sigue su estado.
        const str = try valueToString(allocator, val);
        defer allocator.free(str);
        try ctx.appendOutput(str);
        return;
    }
    const raw = try valueToString(allocator, val);
    defer allocator.free(raw);
    const escaped = try ctx.html.escapeValue(allocator, raw);
    try ctx.appendEscaped(escaped);
}

fn isTruthy(v: Value) bool {
    return switch (v) {
        .none, .undefined => false,
        .bool => |b| b,
        .int => |i| i != 0,
        .float => |f| f != 0.0,
        .string => |s| s.value.len > 0,
        .markup => |s| s.value.len > 0,
        .array => |a| a.len > 0,
        .object => |o| o.count() > 0,
    };
}

fn negateValue(v: Value) Value {
    return switch (v) {
        .int => |i| if (i == std.math.minInt(i64))
            .{ .float = -@as(f64, @floatFromInt(i)) }
        else
            .{ .int = -i },
        .float => |f| .{ .float = -f },
        else => .undefined,
    };
}

fn intAdd(a: i64, b: i64) Value {
    const r = @addWithOverflow(a, b);
    if (r[1] != 0) return .{ .float = @as(f64, @floatFromInt(a)) + @as(f64, @floatFromInt(b)) };
    return .{ .int = r[0] };
}

fn intSub(a: i64, b: i64) Value {
    const r = @subWithOverflow(a, b);
    if (r[1] != 0) return .{ .float = @as(f64, @floatFromInt(a)) - @as(f64, @floatFromInt(b)) };
    return .{ .int = r[0] };
}

fn intMul(a: i64, b: i64) Value {
    const r = @mulWithOverflow(a, b);
    if (r[1] != 0) return .{ .float = @as(f64, @floatFromInt(a)) * @as(f64, @floatFromInt(b)) };
    return .{ .int = r[0] };
}

/// Potencia entera con exponenciación rápida y comprobación de overflow.
/// (`**` no es alcanzable desde el lexer actual, pero la API debe ser segura.)
fn intPow(base: i64, exp: i64) Value {
    if (exp < 0) return .undefined;
    var result: i64 = 1;
    var b: i64 = base;
    var e: u64 = @intCast(exp);
    while (e > 0) {
        if ((e & 1) == 1) {
            const m = @mulWithOverflow(result, b);
            if (m[1] != 0) return .{ .float = floatPow(base, exp) };
            result = m[0];
        }
        e >>= 1;
        if (e > 0) {
            const sq = @mulWithOverflow(b, b);
            if (sq[1] != 0) return .{ .float = floatPow(base, exp) };
            b = sq[0];
        }
    }
    return .{ .int = result };
}

fn floatPow(base: i64, exp: i64) f64 {
    var result: f64 = 1;
    var b: f64 = @floatFromInt(base);
    var e: u64 = @intCast(exp);
    while (e > 0) {
        if ((e & 1) == 1) result *= b;
        e >>= 1;
        if (e > 0) b *= b;
    }
    return result;
}

fn evalBinary(op: []const u8, left: Value, right: Value) Value {
    // Arithmetic
    if (std.mem.eql(u8, op, "+")) {
        if (left == .int and right == .int) return intAdd(left.int, right.int);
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
        if (left == .int and right == .int) return intSub(left.int, right.int);
        const lf: f64 = if (left == .int) @floatFromInt(left.int) else if (left == .float) left.float else 0;
        const rf: f64 = if (right == .int) @floatFromInt(right.int) else if (right == .float) right.float else 0;
        return .{ .float = lf - rf };
    }
    if (std.mem.eql(u8, op, "*")) {
        if (left == .int and right == .int) return intMul(left.int, right.int);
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
            // minInt / -1 no cabe en i64.
            if (left.int == std.math.minInt(i64) and right.int == -1) {
                return .{ .float = -@as(f64, @floatFromInt(left.int)) };
            }
            return .{ .int = @divTrunc(left.int, right.int) };
        }
    }
    if (std.mem.eql(u8, op, "%")) {
        if (left == .int and right == .int) {
            if (right.int == 0) return .undefined;
            // minInt % -1 es 0, pero el operador nativo lo trata como overflow.
            if (left.int == std.math.minInt(i64) and right.int == -1) return .{ .int = 0 };
            return .{ .int = @rem(left.int, right.int) };
        }
    }
    if (std.mem.eql(u8, op, "**")) {
        if (left == .int and right == .int) return intPow(left.int, right.int);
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
    if (a.isStringLike() and b.isStringLike()) return std.mem.eql(u8, a.asString().slice(), b.asString().slice());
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
    const needle = item.demoteMarkup();
    switch (container.demoteMarkup()) {
        .array => |arr| {
            for (arr) |v| {
                if (valueEqual(v, needle)) return true;
            }
            return false;
        },
        .string => |s| {
            if (needle == .string) {
                return std.mem.indexOf(u8, s.value, needle.string.value) != null;
            }
            return false;
        },
        .object => |o| {
            if (needle == .string) {
                return o.contains(needle.string.value);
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
    // Allowlist única en value.Value.getAttr (dunder nunca, claves propias,
    // `length`). Aquí solo se normaliza el resultado.
    return obj.getAttr(name) orelse .undefined;
}

fn valueToString(allocator: std.mem.Allocator, v: Value) ![]u8 {
    return switch (v) {
        .none, .undefined => try allocator.dupe(u8, ""),
        .bool => |b| try allocator.dupe(u8, if (b) "True" else "False"),
        .int => |i| try std.fmt.allocPrint(allocator, "{d}", .{i}),
        .float => |f| try std.fmt.allocPrint(allocator, "{d}", .{f}),
        .string => |s| try allocator.dupe(u8, s.value),
        .markup => |s| try allocator.dupe(u8, s.value),
        .array, .object => try allocator.dupe(u8, ""),
    };
}

/// Nombres tipo `__class__`: nunca se asignan ni se invocan desde una plantilla.
const isDunderName = value.isDunderName;

fn assignValue(allocator: std.mem.Allocator, target: *Node, val: Value, ctx: *Context) RuntimeError!void {
    switch (target.kind) {
        .identifier => {
            if (target.name) |name| {
                try ctx.set(name, val);
            }
        },
        .member => {
            // ns.attr = val -> solo sobre objetos creados por `namespace()`,
            // igual que Jinja. Sin esto una plantilla podría mutar objetos
            // del host (y dejar valores apuntando a la arena del render).
            const obj_node = target.object orelse return;
            if (obj_node.kind == .identifier) {
                const obj_name = obj_node.name orelse return;
                if (ctx.getPtr(obj_name)) |obj_ptr| {
                    if (obj_ptr.* == .object) {
                        if (target.property) |prop| {
                            const pname = prop.name orelse prop.str orelse "";
                            if (pname.len == 0 or isDunderName(pname)) return;
                            if (!ctx.isNamespace(obj_ptr.object)) return error.InvalidOperation;
                            const old_identity = Context.objectIdentity(obj_ptr.object);
                            try obj_ptr.object.put(pname, val);
                            if (old_identity) |old| ctx.rekeyNamespace(old, obj_ptr.object);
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
    macro_ctx.autoescape = caller_ctx.autoescape;
    macro_ctx.limits = caller_ctx.limits;
    macro_ctx.steps = caller_ctx.steps;
    try caller_ctx.step();
    // Hereda la profundidad: una macro que se llama a sí misma agota el
    // límite en vez de desbordar la pila.
    macro_ctx.eval_depth = caller_ctx.eval_depth;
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
            try emitValue(allocator, &macro_ctx, try executeNode(allocator, stmt, &macro_ctx));
        }
    }
    const captured = try allocator.dupe(u8, macro_ctx.output.items);
    return .{ .markup = .{ .value = captured, .is_input = false } };
}

fn callMethod(allocator: std.mem.Allocator, obj: Value, method: []const u8, args: []const Value) RuntimeError!Value {
    // Defensa en profundidad: la allowlist de abajo ya es cerrada, pero un
    // dunder no debe llegar ni siquiera a compararse.
    if (isDunderName(method)) return .undefined;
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
    if (obj == .markup) return getSubscript(.{ .string = obj.markup }, key);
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
    // |step| > len visita los mismos índices que |step| = len, y así
    // `i += step` no puede desbordar i64.
    if (len_i > 0) step = std.math.clamp(step, -len_i, len_i);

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
    // safe: marca la cadena como segura (tipo `markup`, no un flag).
    if (std.mem.eql(u8, name, "safe")) {
        if (args.len == 0) return .undefined;
        if (args[0] == .markup) return args[0];
        const raw = try valueToString(allocator, args[0]);
        return .{ .markup = .{ .value = raw, .is_input = false } };
    }
    // e/escape: escapa HTML y devuelve markup (idempotente sobre markup).
    if (std.mem.eql(u8, name, "e") or std.mem.eql(u8, name, "escape")) {
        if (args.len == 0) return .undefined;
        if (args[0] == .markup) return args[0];
        const raw = try valueToString(allocator, args[0]);
        defer allocator.free(raw);
        const bytes = try esc.escapeHtml(allocator, raw);
        return .{ .markup = .{ .value = bytes, .is_input = false } };
    }
    return builtins.applyFilter(allocator, name, args);
}

/// Render a template to a string.
///
/// `source` es la plantilla (código de confianza). Los datos no confiables
/// van en `ctx` como valores: el motor los imprime literales y nunca los
/// interpreta como plantilla ni re-evalúa la salida.
pub fn render(allocator: std.mem.Allocator, source: []const u8, ctx: *Context) ![]const u8 {
    var parse_result = try parser.parse(allocator, source);
    defer parse_result.deinit();
    return renderAst(allocator, parse_result.root, ctx);
}

/// Render a pre-parsed AST into `ctx` and return the output string.
/// The caller owns the returned slice. `ctx.output` is cleared before rendering.
/// Las variables y macros creadas por la plantilla viven en un scope hijo:
/// `ctx` no se contamina entre renders (igual que Jinja, que crea un contexto
/// por render).
/// Allocator que impone un presupuesto acumulado de bytes sobre la arena del
/// render. La arena no libera hasta el final, así que los bytes reservados son
/// una cota superior fiel de la memoria viva.
const BudgetAllocator = struct {
    child: std.mem.Allocator,
    used: usize = 0,
    limit: usize,
    exhausted: bool = false,

    fn alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
        if (len > self.limit -| self.used) {
            self.exhausted = true;
            return null;
        }
        const result = self.child.rawAlloc(len, alignment, ret_addr) orelse return null;
        self.used += len;
        return result;
    }

    fn resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
        const grow = new_len -| memory.len;
        if (grow > self.limit -| self.used) {
            self.exhausted = true;
            return false;
        }
        if (!self.child.rawResize(memory, alignment, new_len, ret_addr)) return false;
        self.used += grow;
        return true;
    }

    fn remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
        const grow = new_len -| memory.len;
        if (grow > self.limit -| self.used) {
            self.exhausted = true;
            return null;
        }
        const result = self.child.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
        self.used += grow;
        return result;
    }

    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *BudgetAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(memory, alignment, ret_addr);
    }

    fn allocator(self: *BudgetAllocator) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn limitReached(self: *const BudgetAllocator) bool {
        return self.exhausted;
    }
};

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
    // Presupuesto acumulado: una plantilla hostil no puede amplificar
    // (`s ~ s` en bucle) más allá de `max_arena_bytes`.
    var budget = BudgetAllocator{ .child = arena.allocator(), .limit = ctx.limits.max_arena_bytes };
    var steps: usize = 0;
    var scope = Context.init(allocator);
    scope.parent = ctx;
    scope.current_time = ctx.current_time;
    // El modo de escapado es configuración del render; el estado HTML
    // empieza limpio en cada plantilla.
    scope.autoescape = ctx.autoescape;
    scope.limits = ctx.limits;
    scope.steps = &steps;
    defer scope.deinit();
    _ = executeNode(budget.allocator(), root, &scope) catch |err| {
        if (err == error.OutOfMemory and budget.limitReached()) return error.ResourceLimit;
        return err;
    };
    try ctx.output.appendSlice(allocator, scope.output.items);
    return try allocator.dupe(u8, scope.output.items);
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
