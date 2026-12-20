//! Jinja2 value system for zig-ai (Fase 3).
//!
//! Tagged union of the dynamic types a Jinja template manipulates:
//! none, undefined, bool, int, float, string (with input marking),
//! array and object. Mirrors `common/jinja/value.h` in llama.cpp but adapted
//! to Zig idioms.

const std = @import("std");

/// A single fragment of a Jinja string, carrying its input-marking flag.
pub const Part = struct {
    val: []const u8 = "",
    is_input: bool = false,
};

/// Jinja string with input marking. A string is a list of parts; each part
/// remembers whether it originated from user input (relevant for token-injection
/// safety).
pub const JinjaString = struct {
    parts: []const Part = &.{},

    // Convenience aliases so callers can build a string from a plain slice
    // without having to wrap it in a Part first. When `parts` is empty these
    // are used as the (single, template-origin) payload.
    value: []const u8 = "",
    val: []const u8 = "",
    text: []const u8 = "",
    data: []const u8 = "",
    is_input: bool = false,

    pub fn init(allocator: std.mem.Allocator, s: []const u8, input: bool) !JinjaString {
        const parts = try allocator.alloc(Part, 1);
        parts[0] = .{ .val = try allocator.dupe(u8, s), .is_input = input };
        return .{ .parts = parts, .is_input = input, .value = s };
    }

    pub fn fromSlice(s: []const u8) JinjaString {
        return .{ .value = s, .val = s, .text = s, .data = s };
    }
    pub fn fromString(s: []const u8) JinjaString {
        return JinjaString.fromSlice(s);
    }
    pub fn fromText(s: []const u8) JinjaString {
        return JinjaString.fromSlice(s);
    }

    pub fn fromInput(s: []const u8) JinjaString {
        return .{ .value = s, .val = s, .text = s, .data = s, .is_input = true, .parts = &.{.{ .val = s, .is_input = true }} };
    }

    pub fn fromParts(parts: []const Part) JinjaString {
        var input = parts.len > 0;
        for (parts) |p| {
            if (!p.is_input) input = false;
        }
        // all parts must be input for the whole string to be input
        var all_input = parts.len > 0;
        for (parts) |p| {
            if (!p.is_input) all_input = false;
        }
        if (parts.len == 0) all_input = false;
        return .{ .parts = parts, .is_input = all_input };
    }

    /// Concatenate all parts into a single slice (owned by caller via allocator).
    pub fn strOwned(self: JinjaString, allocator: std.mem.Allocator) ![]u8 {
        var total: usize = 0;
        const sl = self.preferredSlice();
        if (self.parts.len == 0) {
            total = sl.len;
        } else {
            for (self.parts) |p| total += p.val.len;
        }
        const out = try allocator.alloc(u8, total);
        var pos: usize = 0;
        if (self.parts.len == 0) {
            @memcpy(out[0..sl.len], sl);
        } else {
            for (self.parts) |p| {
                @memcpy(out[pos .. pos + p.val.len], p.val);
                pos += p.val.len;
            }
        }
        return out;
    }

    /// Return a (possibly borrowed) view of the string contents. When the string
    /// was built from parts, only the first part is returned without allocation.
    pub fn slice(self: JinjaString) []const u8 {
        const s = self.preferredSlice();
        if (s.len > 0) return s;
        if (self.parts.len > 0) return self.parts[0].val;
        return "";
    }
    pub fn str(self: JinjaString) []const u8 {
        return self.slice();
    }

    fn preferredSlice(self: JinjaString) []const u8 {
        if (self.value.len > 0) return self.value;
        if (self.val.len > 0) return self.val;
        if (self.text.len > 0) return self.text;
        if (self.data.len > 0) return self.data;
        return "";
    }

    pub fn length(self: JinjaString) usize {
        if (self.parts.len == 0) return self.slice().len;
        var n: usize = 0;
        for (self.parts) |p| n += p.val.len;
        return n;
    }

    pub fn isEmpty(self: JinjaString) bool {
        return self.length() == 0;
    }

    pub fn allPartsAreInput(self: JinjaString) bool {
        if (self.parts.len == 0) return self.is_input;
        for (self.parts) |p| {
            if (!p.is_input) return false;
        }
        return self.parts.len > 0;
    }

    pub fn markInput(self: *JinjaString) void {
        self.is_input = true;
        for (self.parts) |*p| p.is_input = true;
    }

    pub fn mark_input(self: *JinjaString) void {
        self.markInput();
    }

    pub fn deinit(self: *JinjaString, allocator: std.mem.Allocator) void {
        _ = allocator;
        // Containers are freed by callers when owned; string data is treated as
        // borrowed by default to avoid freeing read-only literals.
        self.parts = &.{};
    }
};

/// Dynamic Jinja value (tagged union).
pub const Value = union(enum) {
    none,
    undefined,
    bool: bool,
    int: i64,
    float: f64,
    string: JinjaString,
    /// Cadena marcada como segura (el `Markup` de Jinja): se emite sin
    /// escapar cuando el autoescape está activo. Es un tipo distinto de
    /// `string`, no un flag: solo lo produce un constructor explícito o los
    /// filtros `safe`/`e`, nunca datos de plantilla.
    markup: JinjaString,
    array: []Value,
    object: std.StringHashMap(Value),

    // ---- constructors ----
    pub fn initNone() Value {
        return .none;
    }
    pub fn initUndefined() Value {
        return .undefined;
    }
    pub fn initBool(v: bool) Value {
        return .{ .bool = v };
    }
    pub fn initInt(v: i64) Value {
        return .{ .int = v };
    }
    pub fn initFloat(v: f64) Value {
        return .{ .float = v };
    }
    pub fn initString(s: JinjaString) Value {
        return .{ .string = s };
    }
    pub fn initStringSlice(s: []const u8) Value {
        return .{ .string = JinjaString.fromSlice(s) };
    }
    pub fn initMarkup(s: JinjaString) Value {
        return .{ .markup = s };
    }
    pub fn initMarkupSlice(s: []const u8) Value {
        return .{ .markup = JinjaString.fromSlice(s) };
    }
    pub fn initArray(items: []Value) Value {
        return .{ .array = items };
    }
    pub fn initObject(map: std.StringHashMap(Value)) Value {
        return .{ .object = map };
    }

    // aliases
    pub fn fromNone() Value {
        return .none;
    }
    pub fn fromUndefined() Value {
        return .undefined;
    }
    pub fn fromBool(v: bool) Value {
        return .{ .bool = v };
    }
    pub fn fromInt(v: i64) Value {
        return .{ .int = v };
    }
    pub fn fromFloat(v: f64) Value {
        return .{ .float = v };
    }
    pub fn fromString(s: JinjaString) Value {
        return .{ .string = s };
    }
    pub fn fromStringSlice(s: []const u8) Value {
        return .{ .string = JinjaString.fromSlice(s) };
    }
    pub fn fromMarkup(s: []const u8) Value {
        return .{ .markup = JinjaString.fromSlice(s) };
    }
    pub fn fromSlice(s: []const u8) Value {
        return Value.fromStringSlice(s);
    }
    pub fn fromArray(items: []Value) Value {
        return .{ .array = items };
    }
    pub fn fromObject(map: std.StringHashMap(Value)) Value {
        return .{ .object = map };
    }
    pub fn newBool(v: bool) Value {
        return .{ .bool = v };
    }
    pub fn newInt(v: i64) Value {
        return .{ .int = v };
    }
    pub fn newFloat(v: f64) Value {
        return .{ .float = v };
    }
    pub fn newString(s: []const u8) Value {
        return .{ .string = JinjaString.fromSlice(s) };
    }

    // ---- type queries ----
    pub fn isNone(self: Value) bool {
        return self == .none;
    }
    pub fn isUndefined(self: Value) bool {
        return self == .undefined;
    }
    pub fn isBool(self: Value) bool {
        return self == .bool;
    }
    pub fn isInt(self: Value) bool {
        return self == .int;
    }
    pub fn isFloat(self: Value) bool {
        return self == .float;
    }
    pub fn isString(self: Value) bool {
        return self == .string;
    }
    /// Cadena marcada como segura (tipo propio, no un flag).
    pub fn isMarkup(self: Value) bool {
        return self == .markup;
    }
    /// Texto en cualquiera de sus dos formas: plana o segura.
    pub fn isStringLike(self: Value) bool {
        return self == .string or self == .markup;
    }
    /// Degrada markup a string plano: las operaciones de string no propagan
    /// la marca de seguridad (política conservadora).
    pub fn demoteMarkup(self: Value) Value {
        return if (self == .markup) Value.initString(self.markup) else self;
    }
    pub fn isArray(self: Value) bool {
        return self == .array;
    }
    pub fn isObject(self: Value) bool {
        return self == .object;
    }
    pub fn isNumeric(self: Value) bool {
        return self == .int or self == .float or self == .bool;
    }
    pub fn isIterable(self: Value) bool {
        return self == .array or self == .object or self.isStringLike();
    }
    pub fn isMapping(self: Value) bool {
        return self == .object;
    }
    pub fn isSequence(self: Value) bool {
        return self == .array or self.isStringLike();
    }

    // snake_case aliases
    pub fn is_none(self: Value) bool {
        return self.isNone();
    }
    pub fn is_undefined(self: Value) bool {
        return self.isUndefined();
    }
    pub fn is_bool(self: Value) bool {
        return self.isBool();
    }
    pub fn is_int(self: Value) bool {
        return self.isInt();
    }
    pub fn is_float(self: Value) bool {
        return self.isFloat();
    }
    pub fn is_string(self: Value) bool {
        return self.isString();
    }
    pub fn is_markup(self: Value) bool {
        return self.isMarkup();
    }
    pub fn is_string_like(self: Value) bool {
        return self.isStringLike();
    }
    pub fn is_array(self: Value) bool {
        return self.isArray();
    }
    pub fn is_object(self: Value) bool {
        return self.isObject();
    }
    pub fn is_numeric(self: Value) bool {
        return self.isNumeric();
    }
    pub fn is_iterable(self: Value) bool {
        return self.isIterable();
    }
    pub fn is_mapping(self: Value) bool {
        return self.isMapping();
    }
    pub fn is_sequence(self: Value) bool {
        return self.isSequence();
    }

    pub fn typeName(self: Value) []const u8 {
        return switch (self) {
            .none => "None",
            .undefined => "Undefined",
            .bool => "Boolean",
            .int => "Integer",
            .float => "Float",
            .string => "String",
            .markup => "Markup",
            .array => "Array",
            .object => "Object",
        };
    }
    pub fn type_name(self: Value) []const u8 {
        return self.typeName();
    }
    pub fn asArray(self: Value) []Value {
        return switch (self) {
            .array => |a| a,
            else => &.{},
        };
    }
    pub fn as_array(self: Value) []Value {
        return self.asArray();
    }
    pub fn asObject(self: Value) std.StringHashMap(Value) {
        return switch (self) {
            .object => |o| o,
            else => std.StringHashMap(Value).init(std.heap.page_allocator),
        };
    }
    pub fn as_object(self: Value) std.StringHashMap(Value) {
        return self.asObject();
    }
    pub fn getType(self: Value) []const u8 {
        return self.typeName();
    }

    // ---- conversions ----
    pub fn asBool(self: Value) bool {
        return switch (self) {
            .none, .undefined => false,
            .bool => |b| b,
            .int => |i| i != 0,
            .float => |f| f != 0.0,
            .string => |s| s.length() > 0,
            .markup => |s| s.length() > 0,
            .array => |a| a.len > 0,
            .object => |o| o.count() > 0,
        };
    }
    pub fn as_bool(self: Value) bool {
        return self.asBool();
    }
    pub fn toBool(self: Value) bool {
        return self.asBool();
    }

    pub fn asInt(self: Value) i64 {
        const v = if (self == .markup) Value.initString(self.markup) else self;
        return switch (v) {
            .none, .undefined => 0,
            .bool => |b| if (b) @as(i64, 1) else @as(i64, 0),
            .int => |i| i,
            .float => |f| floatToInt(f),
            .string => |s| blk: {
                const slice = s.slice();
                const parsed = std.fmt.parseInt(i64, slice, 10) catch break :blk @as(i64, 0);
                break :blk parsed;
            },
            .array, .object => 0,
            .markup => 0, // inalcanzable: se demota arriba
        };
    }
    pub fn as_int(self: Value) i64 {
        return self.asInt();
    }
    pub fn toInt(self: Value) i64 {
        return self.asInt();
    }

    pub fn asFloat(self: Value) f64 {
        const v = if (self == .markup) Value.initString(self.markup) else self;
        return switch (v) {
            .none, .undefined => 0.0,
            .bool => |b| if (b) @as(f64, 1.0) else @as(f64, 0.0),
            .int => |i| @as(f64, @floatFromInt(i)),
            .float => |f| f,
            .string => |s| blk: {
                const slice = s.slice();
                const parsed = std.fmt.parseFloat(f64, slice) catch break :blk @as(f64, 0.0);
                break :blk parsed;
            },
            .array, .object => 0.0,
            .markup => 0.0, // inalcanzable: se demota arriba
        };
    }
    pub fn as_float(self: Value) f64 {
        return self.asFloat();
    }
    pub fn toFloat(self: Value) f64 {
        return self.asFloat();
    }

    pub fn asString(self: Value) JinjaString {
        return switch (self) {
            .string => |s| s,
            .markup => |s| s,
            .none => JinjaString.fromSlice("None"),
            .undefined => JinjaString.fromSlice("Undefined"),
            .bool => |b| if (b) JinjaString.fromSlice("True") else JinjaString.fromSlice("False"),
            .int => |i| blk: {
                // best-effort: return a slice-less placeholder; callers needing text should use toStringOwned
                _ = i;
                break :blk JinjaString.fromSlice("");
            },
            .float => |f| blk: {
                _ = f;
                break :blk JinjaString.fromSlice("");
            },
            .array, .object => JinjaString.fromSlice(""),
        };
    }
    pub fn as_string(self: Value) JinjaString {
        return self.asString();
    }

    pub fn toStringOwned(self: Value, allocator: std.mem.Allocator) ![]u8 {
        return switch (self) {
            .none => try allocator.dupe(u8, "None"),
            .undefined => try allocator.dupe(u8, "Undefined"),
            .bool => |b| try allocator.dupe(u8, if (b) "True" else "False"),
            .int => |i| try std.fmt.allocPrint(allocator, "{d}", .{i}),
            .float => |f| try std.fmt.allocPrint(allocator, "{d}", .{f}),
            .string => |s| try s.strOwned(allocator),
            .markup => |s| try s.strOwned(allocator),
            .array => |a| blk: {
                var out: std.ArrayList(u8) = .empty;
                try out.append(allocator, '[');
                for (a, 0..) |v, idx| {
                    if (idx > 0) try out.appendSlice(allocator, ", ");
                    const piece = try v.toStringOwned(allocator);
                    defer allocator.free(piece);
                    try out.appendSlice(allocator, piece);
                }
                try out.append(allocator, ']');
                break :blk try out.toOwnedSlice(allocator);
            },
            .object => |o| blk: {
                var out: std.ArrayList(u8) = .empty;
                try out.append(allocator, '{');
                var it = o.iterator();
                var first = true;
                while (it.next()) |entry| {
                    if (!first) try out.appendSlice(allocator, ", ");
                    first = false;
                    try out.append(allocator, '"');
                    try out.appendSlice(allocator, entry.key_ptr.*);
                    try out.appendSlice(allocator, "\": ");
                    const piece = try entry.value_ptr.toStringOwned(allocator);
                    defer allocator.free(piece);
                    try out.appendSlice(allocator, piece);
                }
                try out.append(allocator, '}');
                break :blk try out.toOwnedSlice(allocator);
            },
        };
    }

    // ---- equality ----
    pub fn eql(self: Value, other: Value) bool {
        // Markup y string comparan por bytes (Markup es str en Jinja).
        if (self.isStringLike() and other.isStringLike()) {
            return std.mem.eql(u8, self.asString().slice(), other.asString().slice());
        }
        if (@as(std.meta.Tag(Value), self) != @as(std.meta.Tag(Value), other)) {
            // numeric cross-type equality
            if (self.isNumeric() and other.isNumeric()) {
                return self.asFloat() == other.asFloat();
            }
            return false;
        }
        return switch (self) {
            .none => true,
            .undefined => true,
            .bool => |b| b == other.bool,
            .int => |i| i == other.int,
            .float => |f| f == other.float,
            .string => |s| std.mem.eql(u8, s.slice(), other.string.slice()),
            .markup => |s| std.mem.eql(u8, s.slice(), other.markup.slice()),
            .array => |a| blk: {
                const b = other.array;
                if (a.len != b.len) break :blk false;
                for (a, b) |x, y| {
                    if (!x.eql(y)) break :blk false;
                }
                break :blk true;
            },
            .object => |o| blk: {
                const oo = other.object;
                if (o.count() != oo.count()) break :blk false;
                var it = o.iterator();
                while (it.next()) |entry| {
                    const v = oo.get(entry.key_ptr.*) orelse break :blk false;
                    if (!entry.value_ptr.eql(v)) break :blk false;
                }
                break :blk true;
            },
        };
    }
    pub fn equals(self: Value, other: Value) bool {
        return self.eql(other);
    }
    pub fn equivalent(self: Value, other: Value) bool {
        return self.eql(other);
    }
    pub fn eq(self: Value, other: Value) bool {
        return self.eql(other);
    }

    // ---- length / access ----
    pub fn len(self: Value) usize {
        return switch (self) {
            .string => |s| s.length(),
            .markup => |s| s.length(),
            .array => |a| a.len,
            .object => |o| o.count(),
            else => 0,
        };
    }
    pub fn length(self: Value) usize {
        return self.len();
    }

    pub fn get(self: Value, key: anytype) ?Value {
        const K = @TypeOf(key);
        if (@typeInfo(K) == .int or @typeInfo(K) == .comptime_int) {
            if (key < 0) return self.index(0);
            const idx = std.math.cast(usize, key) orelse return null;
            return self.index(idx);
        }
        // strings / pointers coerce to the hashmap key type
        return switch (self) {
            .object => |o| o.get(key),
            else => null,
        };
    }
    pub fn at(self: Value, key: anytype) ?Value {
        return self.get(key);
    }
    pub fn index(self: Value, i: usize) ?Value {
        return switch (self) {
            .array => |a| if (i < a.len) a[i] else null,
            .markup => |s| Value.initString(s).index(i),
            .string => |s| blk: {
                const sl = s.slice();
                // Vista sobre los datos de la propia cadena: un buffer local
                // dejaría un puntero colgante al volver de esta función.
                if (i < sl.len) break :blk Value.initStringSlice(sl[i .. i + 1]);
                break :blk null;
            },
            else => null,
        };
    }
    pub fn atInt(self: Value, i: i64) ?Value {
        if (i < 0) return self.index(0);
        const idx = std.math.cast(usize, i) orelse return null;
        return self.index(idx);
    }

    /// Política ÚNICA de lectura de atributos (allowlist explícita):
    ///
    /// - Ningún nombre dunder (`__class__`, `__mro__`, `__subclasses__`,
    ///   `__globals__`, `__builtins__`, `__len__`...) se resuelve, exista o no
    ///   como clave: para leer una clave explícita está `obj['clave']`.
    /// - `object`: solo claves propias del mapa.
    /// - `array`/`string`: solo `length`.
    /// - Cualquier otro tipo: nada.
    ///
    /// El parser no resuelve atributos (no hay reflexión en fase de
    /// compilación); esta función es la única puerta en evaluación y la usan
    /// tanto `obj.attr` como los filtros (`map`, `selectattr`).
    pub fn getAttr(self: Value, name: []const u8) ?Value {
        if (isDunderName(name)) return null;
        return switch (self) {
            .object => |o| o.get(name),
            .array => |a| if (std.mem.eql(u8, name, "length")) Value.initInt(@intCast(a.len)) else null,
            .string => |s| if (std.mem.eql(u8, name, "length")) Value.initInt(@intCast(s.length())) else null,
            .markup => |s| if (std.mem.eql(u8, name, "length")) Value.initInt(@intCast(s.length())) else null,
            else => null,
        };
    }

    // ---- deinit ----
    pub fn deinit(self: *Value, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .none, .undefined, .bool, .int, .float => {},
            .string => |*s| s.deinit(allocator),
            .markup => |*s| s.deinit(allocator),
            .array => |arr| {
                for (arr) |*v| v.deinit(allocator);
                if (arr.len > 0) allocator.free(arr);
            },
            .object => |*obj| {
                var it = obj.iterator();
                while (it.next()) |entry| {
                    // keys are treated as borrowed by default
                    entry.value_ptr.deinit(allocator);
                }
                obj.deinit();
            },
        }
    }
};

// Aliases for the type name used by some callers
pub const JinjaValue = Value;

/// Nombres tipo `__class__`: nunca se resuelven como atributo.
pub fn isDunderName(name: []const u8) bool {
    return name.len >= 4 and std.mem.startsWith(u8, name, "__") and std.mem.endsWith(u8, name, "__");
}

/// Convierte un float a i64 solo cuando el valor cabe: `@intFromFloat` es
/// illegal behavior con NaN, infinito o fuera de rango.
pub fn floatToInt(f: f64) i64 {
    const min: f64 = @floatFromInt(std.math.minInt(i64));
    // maxInt se redondea a 2^63, que es justo el límite exclusivo.
    const max: f64 = @floatFromInt(std.math.maxInt(i64));
    if (f >= min and f < max) return @intFromFloat(f);
    return 0;
}

// ---- tests ----
test "value: basic construction" {
    const allocator = std.testing.allocator;
    const v1 = Value.initInt(42);
    try std.testing.expect(v1.isInt());
    try std.testing.expectEqual(@as(i64, 42), v1.asInt());

    const v2 = Value.initFloat(3.5);
    try std.testing.expect(v2.isFloat());
    try std.testing.expectEqual(@as(f64, 3.5), v2.asFloat());

    const v3 = Value.initBool(true);
    try std.testing.expect(v3.isBool());
    try std.testing.expect(v3.asBool());

    const v4 = Value.initNone();
    try std.testing.expect(v4.isNone());
    try std.testing.expect(!v4.asBool());

    const v5 = Value.initUndefined();
    try std.testing.expect(v5.isUndefined());

    const v6 = Value.initStringSlice("hello");
    try std.testing.expect(v6.isString());
    try std.testing.expectEqualStrings("hello", v6.asString().slice());

    _ = allocator;
}

test "value: equality" {
    const a = Value.initInt(7);
    const b = Value.initInt(7);
    const c = Value.initInt(8);
    try std.testing.expect(a.eql(b));
    try std.testing.expect(!a.eql(c));
    try std.testing.expect(Value.initFloat(2.0).eql(Value.initInt(2)));
}

test "value: array and object" {
    const allocator = std.testing.allocator;
    var items = try allocator.alloc(Value, 2);
    items[0] = Value.initInt(1);
    items[1] = Value.initInt(2);
    const arr = Value.initArray(items);
    try std.testing.expectEqual(@as(usize, 2), arr.len());
    try std.testing.expectEqual(@as(i64, 1), arr.index(0).?.asInt());

    var map = std.StringHashMap(Value).init(allocator);
    try map.put("x", Value.initInt(10));
    const obj = Value.initObject(map);
    try std.testing.expectEqual(@as(i64, 10), obj.get("x").?.asInt());

    // cleanup
    var v = arr;
    v.deinit(allocator);
    var o = obj;
    o.deinit(allocator);
}

test "value: toStringOwned" {
    const allocator = std.testing.allocator;
    const v = Value.initInt(42);
    const s = try v.toStringOwned(allocator);
    defer allocator.free(s);
    try std.testing.expectEqualStrings("42", s);
}

test "value: jinja string input marking" {
    const js = JinjaString.fromInput("user data");
    try std.testing.expect(js.allPartsAreInput());
    const js2 = JinjaString.fromSlice("template");
    try std.testing.expect(!js2.allPartsAreInput());
}

fn indexThenClobberStack(v: Value) []const u8 {
    const ch = v.index(1).?.string.value;
    // Si `index` devolviera un buffer local, este relleno lo pisaría.
    var junk: [512]u8 = undefined;
    @memset(&junk, 0xAA);
    std.mem.doNotOptimizeAway(junk);
    return ch;
}

test "value: index de string es una vista válida (no un buffer de pila)" {
    const v = Value.initStringSlice("hello");
    try std.testing.expectEqualStrings("e", indexThenClobberStack(v));
    try std.testing.expectEqual(@as(?Value, null), v.index(99));
}

test "value: markup es un tipo propio, no un flag" {
    const m = Value.initMarkupSlice("<b>");
    try std.testing.expect(m.isMarkup());
    try std.testing.expect(!m.isString());
    try std.testing.expect(m.isStringLike());
    try std.testing.expectEqualStrings("<b>", m.asString().slice());
    // En Jinja Markup es un str: comparan por bytes...
    try std.testing.expect(m.eql(Value.initStringSlice("<b>")));
    try std.testing.expect(!m.eql(Value.initStringSlice("<i>")));
    // ...pero la marca no se propaga a operaciones de string.
    try std.testing.expect(!m.demoteMarkup().isMarkup());
}
