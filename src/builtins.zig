//! Jinja2 builtins for zig-ai (Fase 5).
//!
//! Filters, tests, and global functions. Mirrors `common/jinja/value.cpp`
//! and `common/jinja/caps.cpp` from llama.cpp.
//!
//! Extracted from runtime.zig for modularity.

const std = @import("std");
const value = @import("value.zig");
const esc = @import("escape.zig");

pub const Value = value.Value;

/// Topes de recursos para plantillas hostiles: `range()` y `indent()` con
/// argumentos enormes no deben poder agotar la memoria.
const max_range_items: usize = 100_000;
const max_indent_width: i64 = 1024;

/// Run a Jinja test on a value.
pub fn runTest(name: []const u8, operand: Value) bool {
    if (std.mem.eql(u8, name, "defined")) return operand != .undefined;
    if (std.mem.eql(u8, name, "undefined")) return operand == .undefined;
    if (std.mem.eql(u8, name, "none")) return operand == .none;
    if (std.mem.eql(u8, name, "string")) return operand == .string;
    if (std.mem.eql(u8, name, "number")) return operand == .int or operand == .float;
    if (std.mem.eql(u8, name, "integer")) return operand == .int;
    if (std.mem.eql(u8, name, "float")) return operand == .float;
    if (std.mem.eql(u8, name, "boolean")) return operand == .bool;
    if (std.mem.eql(u8, name, "iterable")) return operand == .array or operand == .string or operand == .object;
    if (std.mem.eql(u8, name, "mapping")) return operand == .object;
    if (std.mem.eql(u8, name, "sequence")) return operand == .array or operand == .string;
    if (std.mem.eql(u8, name, "callable")) return false; // no callables yet
    if (std.mem.eql(u8, name, "sameas")) return false; // needs arg
    if (std.mem.eql(u8, name, "even")) {
        if (operand == .int) return @rem(operand.int, 2) == 0;
        return false;
    }
    if (std.mem.eql(u8, name, "odd")) {
        if (operand == .int) return @rem(operand.int, 2) != 0;
        return false;
    }
    if (std.mem.eql(u8, name, "divisibleby")) return false; // needs arg
    if (std.mem.eql(u8, name, "lower")) {
        if (operand == .string) {
            for (operand.string.value) |c| {
                if (c >= 'A' and c <= 'Z') return false;
            }
            return true;
        }
        return false;
    }
    if (std.mem.eql(u8, name, "upper")) {
        if (operand == .string) {
            for (operand.string.value) |c| {
                if (c >= 'a' and c <= 'z') return false;
            }
            return true;
        }
        return false;
    }
    if (std.mem.eql(u8, name, "eq")) return false;
    if (std.mem.eql(u8, name, "ne")) return false;
    if (std.mem.eql(u8, name, "lt")) return false;
    if (std.mem.eql(u8, name, "le")) return false;
    if (std.mem.eql(u8, name, "gt")) return false;
    if (std.mem.eql(u8, name, "ge")) return false;
    if (std.mem.eql(u8, name, "in")) return false;
    return false;
}

/// Apply a Jinja filter to arguments.
pub fn toJson(allocator: std.mem.Allocator, v: Value) ![]u8 {
    var result = std.ArrayList(u8).empty;
    errdefer result.deinit(allocator);
    try toJsonImpl(allocator, &result, v);
    return result.toOwnedSlice(allocator);
}

fn writeJsonString(allocator: std.mem.Allocator, result: *std.ArrayList(u8), s: []const u8) !void {
    try result.append(allocator, '"');
    for (s) |c| {
        switch (c) {
            '"' => try result.appendSlice(allocator, "\\\""),
            '\\' => try result.appendSlice(allocator, "\\\\"),
            '\n' => try result.appendSlice(allocator, "\\n"),
            '\r' => try result.appendSlice(allocator, "\\r"),
            '\t' => try result.appendSlice(allocator, "\\t"),
            0x08 => try result.appendSlice(allocator, "\\b"),
            0x0c => try result.appendSlice(allocator, "\\f"),
            else => {
                if (c < 0x20) {
                    const hex = "0123456789abcdef";
                    const unicode_esc = [6]u8{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0xf] };
                    try result.appendSlice(allocator, &unicode_esc);
                } else {
                    try result.append(allocator, c);
                }
            },
        }
    }
    try result.append(allocator, '"');
}

fn toJsonImpl(allocator: std.mem.Allocator, result: *std.ArrayList(u8), v: Value) !void {
    switch (v) {
        .none, .undefined => try result.appendSlice(allocator, "null"),
        .bool => |b| try result.appendSlice(allocator, if (b) "true" else "false"),
        .int => |i| {
            const buf = try std.fmt.allocPrint(allocator, "{d}", .{i});
            defer allocator.free(buf);
            try result.appendSlice(allocator, buf);
        },
        .float => |f| {
            // inf/nan no son JSON válido: se serializan como null.
            if (!std.math.isFinite(f)) {
                try result.appendSlice(allocator, "null");
                return;
            }
            const buf = try std.fmt.allocPrint(allocator, "{d}", .{f});
            defer allocator.free(buf);
            try result.appendSlice(allocator, buf);
        },
        .string => |s| try writeJsonString(allocator, result, s.value),
        .markup => |s| try writeJsonString(allocator, result, s.value),
        .array => |arr| {
            try result.append(allocator, '[');
            for (arr, 0..) |item, i| {
                if (i > 0) try result.append(allocator, ',');
                try toJsonImpl(allocator, result, item);
            }
            try result.append(allocator, ']');
        },
        .object => |obj| {
            try result.append(allocator, '{');
            var first = true;
            var it = obj.iterator();
            while (it.next()) |entry| {
                if (!first) try result.append(allocator, ',');
                first = false;
                try writeJsonString(allocator, result, entry.key_ptr.*);
                try result.append(allocator, ':');
                try toJsonImpl(allocator, result, entry.value_ptr.*);
            }
            try result.append(allocator, '}');
        },
    }
}

pub fn applyFilter(allocator: std.mem.Allocator, name: []const u8, args: []const Value) Value {
    if (args.len == 0) return .undefined;
    // Política conservadora: las operaciones de string no propagan la marca de
    // seguridad; `safe`/`e` las maneja runtime antes de llegar aquí.
    const operand = args[0].demoteMarkup();

    // xmlattr: construye atributos SGML validando nombres y escapando valores.
    if (std.mem.eql(u8, name, "xmlattr")) {
        if (operand != .object) return .undefined;
        var out = std.ArrayList(u8).empty;
        errdefer out.deinit(allocator);
        var it = operand.object.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const v = entry.value_ptr.*;
            if (v == .none or v == .undefined) continue;
            // Allowlist estricta: sin espacios, /, >, =, comillas...
            if (!esc.isValidAttrName(key)) return .undefined;
            // Los event handlers nunca se emiten.
            if (esc.isEventHandlerName(key)) continue;
            const raw = valueToString(allocator, v) catch return .undefined;
            defer allocator.free(raw);
            const val = esc.escapeAttrQuoted(allocator, raw) catch return .undefined;
            defer allocator.free(val);
            out.append(allocator, ' ') catch return .undefined;
            out.appendSlice(allocator, key) catch return .undefined;
            out.appendSlice(allocator, "=\"") catch return .undefined;
            out.appendSlice(allocator, val) catch return .undefined;
            out.append(allocator, '"') catch return .undefined;
        }
        const buf = out.toOwnedSlice(allocator) catch return .undefined;
        return .{ .markup = .{ .value = buf, .is_input = false } };
    }

    // length / count
    if (std.mem.eql(u8, name, "length") or std.mem.eql(u8, name, "count")) {
        return switch (operand) {
            .array => |a| .{ .int = @intCast(a.len) },
            .string => |s| .{ .int = @intCast(s.value.len) },
            .object => |o| .{ .int = @intCast(o.count()) },
            else => .undefined,
        };
    }

    // default
    if (std.mem.eql(u8, name, "default") or std.mem.eql(u8, name, "d")) {
        if (operand == .undefined or operand == .none) {
            if (args.len > 1) return args[1];
            return .none;
        }
        return operand;
    }

    // upper
    if (std.mem.eql(u8, name, "upper")) {
        if (operand == .string) {
            const buf = allocator.alloc(u8, operand.string.value.len) catch return .undefined;
            for (operand.string.value, 0..) |c, i| {
                buf[i] = std.ascii.toUpper(c);
            }
            return .{ .string = .{ .value = buf, .is_input = operand.string.is_input } };
        }
        return .undefined;
    }

    // lower
    if (std.mem.eql(u8, name, "lower")) {
        if (operand == .string) {
            const buf = allocator.alloc(u8, operand.string.value.len) catch return .undefined;
            for (operand.string.value, 0..) |c, i| {
                buf[i] = std.ascii.toLower(c);
            }
            return .{ .string = .{ .value = buf, .is_input = operand.string.is_input } };
        }
        return .undefined;
    }

    // trim
    if (std.mem.eql(u8, name, "trim")) {
        if (operand == .string) {
            const s = operand.string.value;
            var start: usize = 0;
            var end: usize = s.len;
            while (start < end and std.ascii.isWhitespace(s[start])) start += 1;
            while (end > start and std.ascii.isWhitespace(s[end - 1])) end -= 1;
            const trimmed = allocator.dupe(u8, s[start..end]) catch return .undefined;
            return .{ .string = .{ .value = trimmed, .is_input = operand.string.is_input } };
        }
        return .undefined;
    }

    // capitalize
    if (std.mem.eql(u8, name, "capitalize")) {
        if (operand == .string) {
            const s = operand.string.value;
            if (s.len == 0) return operand;
            const buf = allocator.alloc(u8, s.len) catch return .undefined;
            buf[0] = std.ascii.toUpper(s[0]);
            for (s[1..], 1..) |c, i| {
                buf[i] = std.ascii.toLower(c);
            }
            return .{ .string = .{ .value = buf, .is_input = operand.string.is_input } };
        }
        return .undefined;
    }

    // first
    if (std.mem.eql(u8, name, "first")) {
        if (operand == .array and operand.array.len > 0) return operand.array[0];
        if (operand == .string and operand.string.value.len > 0) {
            const buf = allocator.dupe(u8, operand.string.value[0..1]) catch return .undefined;
            return .{ .string = .{ .value = buf, .is_input = operand.string.is_input } };
        }
        return .undefined;
    }

    // last
    if (std.mem.eql(u8, name, "last")) {
        if (operand == .array and operand.array.len > 0) return operand.array[operand.array.len - 1];
        if (operand == .string and operand.string.value.len > 0) {
            const s = operand.string.value;
            const buf = allocator.dupe(u8, s[s.len - 1 ..]) catch return .undefined;
            return .{ .string = .{ .value = buf, .is_input = operand.string.is_input } };
        }
        return .undefined;
    }

    // tojson (full: serialize value to JSON string)
    if (std.mem.eql(u8, name, "tojson")) {
        const buf = toJson(allocator, operand) catch return .undefined;
        return .{ .string = .{ .value = buf, .is_input = false } };
    }

    // join
    if (std.mem.eql(u8, name, "join")) {
        if (operand == .array) {
            const sep = if (args.len > 1 and args[1] == .string) args[1].string.value else "";
            var result = std.ArrayList(u8).empty;
            defer result.deinit(allocator);
            for (operand.array, 0..) |item, i| {
                if (i > 0) result.appendSlice(allocator, sep) catch return .undefined;
                const item_str = valueToString(allocator, item) catch return .undefined;
                defer allocator.free(item_str);
                result.appendSlice(allocator, item_str) catch return .undefined;
            }
            const buf = result.toOwnedSlice(allocator) catch return .undefined;
            return .{ .string = .{ .value = buf, .is_input = false } };
        }
        return .undefined;
    }

    // replace
    if (std.mem.eql(u8, name, "replace")) {
        if (operand == .string and args.len >= 3) {
            const old_str = if (args[1] == .string) args[1].string.value else "";
            const new_str = if (args[2] == .string) args[2].string.value else "";
            // Simple replace all
            var result = std.ArrayList(u8).empty;
            defer result.deinit(allocator);
            var pos: usize = 0;
            while (pos < operand.string.value.len) {
                if (pos + old_str.len <= operand.string.value.len and
                    std.mem.eql(u8, operand.string.value[pos .. pos + old_str.len], old_str))
                {
                    result.appendSlice(allocator, new_str) catch return .undefined;
                    pos += old_str.len;
                } else {
                    result.append(allocator, operand.string.value[pos]) catch return .undefined;
                    pos += 1;
                }
            }
            const buf = result.toOwnedSlice(allocator) catch return .undefined;
            return .{ .string = .{ .value = buf, .is_input = operand.string.is_input } };
        }
        return .undefined;
    }

    // split
    if (std.mem.eql(u8, name, "split")) {
        if (operand == .string) {
            const sep = if (args.len > 1 and args[1] == .string) args[1].string.value else " ";
            var result = std.ArrayList(Value).empty;
            // Simple split
            var start: usize = 0;
            var i: usize = 0;
            while (i <= operand.string.value.len) {
                if (i == operand.string.value.len or
                    (sep.len > 0 and i + sep.len <= operand.string.value.len and
                        std.mem.eql(u8, operand.string.value[i .. i + sep.len], sep)))
                {
                    const part = allocator.dupe(u8, operand.string.value[start..i]) catch return .undefined;
                    result.append(allocator, .{ .string = .{ .value = part, .is_input = operand.string.is_input } }) catch return .undefined;
                    start = i + sep.len;
                    if (sep.len > 0) i += sep.len - 1;
                }
                i += 1;
            }
            const slice = result.toOwnedSlice(allocator) catch return .undefined;
            return .{ .array = slice };
        }
        return .undefined;
    }

    // indent
    if (std.mem.eql(u8, name, "indent")) {
        if (operand == .string) {
            // Negativo → 0; tope para que una plantilla hostil no reserve GiB.
            const width_i = if (args.len > 1 and args[1] == .int) args[1].int else 0;
            const width: usize = if (width_i <= 0) 0 else @intCast(@min(width_i, max_indent_width));
            var result = std.ArrayList(u8).empty;
            defer result.deinit(allocator);
            var at_line_start = true;
            for (operand.string.value) |c| {
                if (at_line_start and c != '\n') {
                    var w: usize = 0;
                    while (w < width) : (w += 1) {
                        result.append(allocator, ' ') catch return .undefined;
                    }
                }
                result.append(allocator, c) catch return .undefined;
                at_line_start = (c == '\n');
            }
            const buf = result.toOwnedSlice(allocator) catch return .undefined;
            return .{ .string = .{ .value = buf, .is_input = operand.string.is_input } };
        }
        return .undefined;
    }

    // string conversion
    if (std.mem.eql(u8, name, "string")) {
        const buf = valueToString(allocator, operand) catch return .undefined;
        return .{ .string = .{ .value = buf, .is_input = false } };
    }

    // int conversion
    if (std.mem.eql(u8, name, "int")) {
        if (operand == .string) {
            const v = std.fmt.parseInt(i64, operand.string.value, 10) catch return .{ .int = 0 };
            return .{ .int = v };
        }
        if (operand == .int) return operand;
        if (operand == .float) return .{ .int = value.floatToInt(operand.float) };
        if (operand == .bool) return .{ .int = if (operand.bool) 1 else 0 };
        return .{ .int = 0 };
    }

    // float conversion
    if (std.mem.eql(u8, name, "float")) {
        if (operand == .string) {
            const v = std.fmt.parseFloat(f64, operand.string.value) catch return .{ .float = 0.0 };
            return .{ .float = v };
        }
        if (operand == .int) return .{ .float = @floatFromInt(operand.int) };
        if (operand == .float) return operand;
        return .{ .float = 0.0 };
    }

    // bool conversion
    if (std.mem.eql(u8, name, "bool")) {
        return .{ .bool = isTruthy(operand) };
    }

    // list conversion
    if (std.mem.eql(u8, name, "list")) {
        if (operand == .string) {
            var arr = std.ArrayList(Value).empty;
            for (operand.string.value) |c| {
                const buf = allocator.alloc(u8, 1) catch return .undefined;
                buf[0] = c;
                arr.append(allocator, .{ .string = .{ .value = buf, .is_input = operand.string.is_input } }) catch return .undefined;
            }
            const slice = arr.toOwnedSlice(allocator) catch return .undefined;
            return .{ .array = slice };
        }
        if (operand == .array) return operand;
        return .undefined;
    }

    // dict conversion
    if (std.mem.eql(u8, name, "dict")) {
        if (operand == .object) return operand;
        return .undefined;
    }

    // items (for objects)
    if (std.mem.eql(u8, name, "items")) {
        if (operand == .object) {
            var arr = std.ArrayList(Value).empty;
            var it = operand.object.iterator();
            while (it.next()) |entry| {
                var pair = std.ArrayList(Value).empty;
                const key_buf = allocator.dupe(u8, entry.key_ptr.*) catch return .undefined;
                pair.append(allocator, .{ .string = .{ .value = key_buf, .is_input = false } }) catch return .undefined;
                pair.append(allocator, entry.value_ptr.*) catch return .undefined;
                const pair_slice = pair.toOwnedSlice(allocator) catch return .undefined;
                arr.append(allocator, .{ .array = pair_slice }) catch return .undefined;
            }
            const slice = arr.toOwnedSlice(allocator) catch return .undefined;
            return .{ .array = slice };
        }
        return .undefined;
    }

    // keys
    if (std.mem.eql(u8, name, "keys")) {
        if (operand == .object) {
            var arr = std.ArrayList(Value).empty;
            var it = operand.object.keyIterator();
            while (it.next()) |k| {
                const buf = allocator.dupe(u8, k.*) catch return .undefined;
                arr.append(allocator, .{ .string = .{ .value = buf, .is_input = false } }) catch return .undefined;
            }
            const slice = arr.toOwnedSlice(allocator) catch return .undefined;
            return .{ .array = slice };
        }
        return .undefined;
    }

    // values
    if (std.mem.eql(u8, name, "values")) {
        if (operand == .object) {
            var arr = std.ArrayList(Value).empty;
            var it = operand.object.valueIterator();
            while (it.next()) |v| {
                arr.append(allocator, v.*) catch return .undefined;
            }
            const slice = arr.toOwnedSlice(allocator) catch return .undefined;
            return .{ .array = slice };
        }
        return .undefined;
    }

    // selectattr (filter array by attribute)
    if (std.mem.eql(u8, name, "selectattr")) {
        // args: [operand, attr_name, test_name, ...]
        if (operand == .array and args.len >= 3) {
            const attr = if (args[1] == .string) args[1].string.value else "";
            const test_name = if (args[2] == .string) args[2].string.value else "";
            var result = std.ArrayList(Value).empty;
            for (operand.array) |item| {
                // Misma allowlist que `obj.attr`: dunder nunca, aunque
                // exista la clave.
                if (item.getAttr(attr)) |v| {
                    // Run test
                    var pass = false;
                    if (std.mem.eql(u8, test_name, "equalto") or std.mem.eql(u8, test_name, "eq")) {
                        if (args.len >= 4) pass = valueEqual(v, args[3]);
                    } else if (std.mem.eql(u8, test_name, "defined")) {
                        pass = v != .undefined;
                    } else if (std.mem.eql(u8, test_name, "undefined")) {
                        pass = v == .undefined;
                    } else if (std.mem.eql(u8, test_name, "truthy")) {
                        pass = isTruthy(v);
                    } else {
                        pass = isTruthy(v);
                    }
                    if (pass) result.append(allocator, item) catch return .undefined;
                }
            }
            const slice = result.toOwnedSlice(allocator) catch return .undefined;
            return .{ .array = slice };
        }
        return .undefined;
    }

    // map (apply filter/attr to each item)
    if (std.mem.eql(u8, name, "map")) {
        if (operand == .array) {
            if (args.len >= 2 and args[1] == .string) {
                const attr_or_filter = args[1].string.value;
                // Check if it's a known filter name
                const is_filter = std.mem.eql(u8, attr_or_filter, "upper") or
                    std.mem.eql(u8, attr_or_filter, "lower") or
                    std.mem.eql(u8, attr_or_filter, "trim") or
                    std.mem.eql(u8, attr_or_filter, "capitalize") or
                    std.mem.eql(u8, attr_or_filter, "string") or
                    std.mem.eql(u8, attr_or_filter, "int") or
                    std.mem.eql(u8, attr_or_filter, "float") or
                    std.mem.eql(u8, attr_or_filter, "default") or
                    std.mem.eql(u8, attr_or_filter, "length") or
                    std.mem.eql(u8, attr_or_filter, "first") or
                    std.mem.eql(u8, attr_or_filter, "last") or
                    std.mem.eql(u8, attr_or_filter, "tojson");

                if (is_filter) {
                    // Apply filter to each element
                    var result = std.ArrayList(Value).empty;
                    for (operand.array) |item| {
                        // Build args: [item, ...extra_args]
                        var filter_args = std.ArrayList(Value).empty;
                        defer filter_args.deinit(allocator);
                        filter_args.append(allocator, item) catch return .undefined;
                        var i: usize = 2;
                        while (i < args.len) : (i += 1) {
                            filter_args.append(allocator, args[i]) catch return .undefined;
                        }
                        const filtered = applyFilter(allocator, attr_or_filter, filter_args.items);
                        result.append(allocator, filtered) catch return .undefined;
                    }
                    const slice = result.toOwnedSlice(allocator) catch return .undefined;
                    return .{ .array = slice };
                }

                // Attribute access (misma allowlist que `obj.attr`)
                var result = std.ArrayList(Value).empty;
                for (operand.array) |item| {
                    const v = item.getAttr(attr_or_filter) orelse Value.undefined;
                    result.append(allocator, v) catch return .undefined;
                }
                const slice = result.toOwnedSlice(allocator) catch return .undefined;
                return .{ .array = slice };
            }
            return operand;
        }
        return .undefined;
    }

    // reject (filter out items matching test)
    if (std.mem.eql(u8, name, "reject")) {
        if (operand == .array) {
            // Simplified: return all items (full impl needs test evaluation)
            return operand;
        }
        return .undefined;
    }

    // select (filter items matching test)
    if (std.mem.eql(u8, name, "select")) {
        if (operand == .array) {
            return operand;
        }
        return .undefined;
    }

    // sort
    if (std.mem.eql(u8, name, "sort")) {
        if (operand == .array) {
            // Return as-is (sorting requires comparator)
            return operand;
        }
        return .undefined;
    }

    // unique
    if (std.mem.eql(u8, name, "unique")) {
        if (operand == .array) {
            // Return as-is (dedup requires equality)
            return operand;
        }
        return .undefined;
    }

    // batch
    if (std.mem.eql(u8, name, "batch")) {
        if (operand == .array) {
            const size_i = if (args.len > 1 and args[1] == .int) args[1].int else 1;
            if (size_i <= 0) return .undefined;
            const size = std.math.cast(usize, size_i) orelse return .undefined;
            var result = std.ArrayList(Value).empty;
            var i: usize = 0;
            while (i < operand.array.len) {
                var batch = std.ArrayList(Value).empty;
                var j: usize = 0;
                while (j < size and i + j < operand.array.len) : (j += 1) {
                    batch.append(allocator, operand.array[i + j]) catch return .undefined;
                }
                const batch_slice = batch.toOwnedSlice(allocator) catch return .undefined;
                result.append(allocator, .{ .array = batch_slice }) catch return .undefined;
                i += size;
            }
            const slice = result.toOwnedSlice(allocator) catch return .undefined;
            return .{ .array = slice };
        }
        return .undefined;
    }

    // slice
    if (std.mem.eql(u8, name, "slice")) {
        if (operand == .array) {
            // Similar to batch
            return applyFilter(allocator, "batch", args);
        }
        return .undefined;
    }

    // groupby
    if (std.mem.eql(u8, name, "groupby")) {
        // Return as-is (grouping requires attribute access)
        return operand;
    }

    // indent (already implemented above, but also as filter)
    // (handled above)

    // string (already implemented)

    // tojson already implemented

    // namespace: create object with kwargs
    if (std.mem.eql(u8, name, "namespace")) {
        const obj = std.StringHashMap(Value).init(allocator);
        var i: usize = 1;
        while (i + 1 < args.len) : (i += 2) {
            // args come as key-value pairs from keyword args
        }
        // Handle keyword args from the call node
        return .{ .object = obj };
    }

    // raise_exception: no-op
    if (std.mem.eql(u8, name, "raise_exception")) {
        return .none;
    }

    // range
    if (std.mem.eql(u8, name, "range")) {
        var start: i64 = 0;
        var stop: i64 = 0;
        var step: i64 = 1;
        if (args.len == 1) {
            stop = if (args[0] == .int) args[0].int else 0;
        } else if (args.len >= 2) {
            start = if (args[0] == .int) args[0].int else 0;
            stop = if (args[1] == .int) args[1].int else 0;
            if (args.len >= 3) step = if (args[2] == .int) args[2].int else 1;
        }
        if (step == 0) return .undefined;
        var result = std.ArrayList(Value).empty;
        defer result.deinit(allocator);
        var count: usize = 0;
        var i = start;
        const forward = step > 0;
        while (if (forward) i < stop else i > stop) {
            if (count >= max_range_items) return .undefined;
            result.append(allocator, .{ .int = i }) catch return .undefined;
            count += 1;
            // i += step puede desbordar cerca de los extremos de i64.
            const next = @addWithOverflow(i, step);
            if (next[1] != 0) break;
            i = next[0];
        }
        const slice = result.toOwnedSlice(allocator) catch return .undefined;
        return .{ .array = slice };
    }

    // cycler, joiner, lipsum - not implemented
    if (std.mem.eql(u8, name, "cycler")) return .undefined;
    if (std.mem.eql(u8, name, "joiner")) return .undefined;
    if (std.mem.eql(u8, name, "lipsum")) return .undefined;

    return .undefined;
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

test "builtins: upper/lower" {
    const allocator = std.testing.allocator;
    const v = Value{ .string = .{ .value = "hello", .is_input = false } };
    const u = applyFilter(allocator, "upper", &.{v});
    defer if (u == .string) allocator.free(u.string.value);
    try std.testing.expectEqualStrings("HELLO", u.string.value);
    const l = applyFilter(allocator, "lower", &.{Value{ .string = .{ .value = "HELLO", .is_input = false } }});
    defer if (l == .string) allocator.free(l.string.value);
    try std.testing.expectEqualStrings("hello", l.string.value);
}

test "builtins: trim" {
    const allocator = std.testing.allocator;
    const v = Value{ .string = .{ .value = "  hello  ", .is_input = false } };
    const t = applyFilter(allocator, "trim", &.{v});
    defer if (t == .string) allocator.free(t.string.value);
    try std.testing.expectEqualStrings("hello", t.string.value);
}

test "builtins: length" {
    const allocator = std.testing.allocator;
    var arr = [_]Value{ .{ .int = 1 }, .{ .int = 2 }, .{ .int = 3 } };
    const v = Value{ .array = &arr };
    const l = applyFilter(allocator, "length", &.{v});
    try std.testing.expectEqual(@as(i64, 3), l.int);
}

test "builtins: default" {
    const allocator = std.testing.allocator;
    const u = Value.undefined;
    const d = applyFilter(allocator, "default", &.{ u, .{ .string = .{ .value = "fallback", .is_input = false } } });
    // default returns the fallback value (not a string copy)
    try std.testing.expect(d == .string);
}

test "builtins: tojson string" {
    const allocator = std.testing.allocator;
    const v = Value{ .string = .{ .value = "hello", .is_input = false } };
    const j = applyFilter(allocator, "tojson", &.{v});
    defer if (j == .string) allocator.free(j.string.value);
    try std.testing.expectEqualStrings("\"hello\"", j.string.value);
}

test "builtins: tojson object" {
    const allocator = std.testing.allocator;
    var obj = std.StringHashMap(Value).init(allocator);
    defer obj.deinit();
    try obj.put("name", .{ .string = .{ .value = "Alice", .is_input = false } });
    try obj.put("age", .{ .int = 30 });
    const v = Value{ .object = obj };
    const j = applyFilter(allocator, "tojson", &.{v});
    defer if (j == .string) allocator.free(j.string.value);
    // Should contain both keys
    try std.testing.expect(std.mem.indexOf(u8, j.string.value, "name") != null);
    try std.testing.expect(std.mem.indexOf(u8, j.string.value, "Alice") != null);
}
