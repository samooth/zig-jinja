//! Frontera de seguridad: objetos y atributos (anti-SSTI / escape de sandbox).
//!
//! El motor no puede representar valores invocables (`Value` es una unión de
//! datos) y la resolución de atributos está cerrada: sobre un valor solo se
//! leen claves propias de los objetos y `length` / `__len__` de arrays y
//! cadenas. Estos tests fijan esa invariante con los payloads clásicos de
//! escape de Jinja/Python: ninguno debe alcanzar el intérprete del host.

const std = @import("std");
const jinja = @import("jinja");

fn S(s: []const u8) jinja.value.Value {
    return .{ .string = .{ .value = s, .is_input = false } };
}

fn expectRender(src: []const u8, expected: []const u8) !void {
    const allocator = std.testing.allocator;
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    const out = try jinja.runtime.render(allocator, src, &ctx);
    defer allocator.free(out);
    try std.testing.expectEqualStrings(expected, out);
}

test "SSTI: cadenas clásicas de escape no alcanzan el host" {
    // Ninguna resuelve: el primer atributo dunder no existe en el motor, y
    // sobre `undefined` el resto de la cadena sigue devolviendo undefined.
    const payloads = [_][]const u8{
        "{{ ''.__class__ }}",
        "{{ ''.__class__.__mro__[1].__subclasses__() }}",
        "{{ ''.__class__.__base__.__subclasses__()[0].__init__.__globals__ }}",
        "{{ ''.__getattribute__('__class__') }}",
        "{{ ''['__class__'] }}",
        "{{ ''.__dict__ }}",
        "{{ ''.__globals__ }}",
        "{{ ''.__builtins__ }}",
        "{{ [].__class__.__base__.__subclasses__() }}",
        "{{ {} .__class__ }}",
        "{{ 1 .__class__ }}",
        "{{ true.__class__ }}",
        "{{ none.__class__ }}",
        "{{ cycler.__init__.__globals__.os.popen('id').read() }}",
        "{{ lipsum.__globals__['os'].popen('id').read() }}",
        "{{ namespace.__init__.__globals__ }}",
        "{{ self.__init__.__globals__ }}",
        "{{ config.__class__.__init__.__globals__ }}",
        "{{ request.application.__globals__ }}",
        "{{ get_flashed_messages.__globals__ }}",
        "{{ url_for.__globals__ }}",
        "{{ ''.format.__globals__ }}",
        "{{ ''.join.__globals__ }}",
        "{% set x = ''.__class__ %}{{ x }}",
    };
    for (payloads) |p| try expectRender(p, "");
}

test "SSTI: dunder no 'defined' y filtros no lo materializan" {
    try expectRender("{{ ''.__class__ is defined }}", "False");
    try expectRender("{{ ''.__class__|default('none') }}", "none");
    try expectRender("{{ ''.__class__ or 'none' }}", "none");
    // El filtro `attr` no existe: no hay acceso a atributos por nombre dinámico.
    try expectRender("{{ ''|attr('__class__') }}", "");
    try expectRender("{{ [1]|map('__class__')|join }}", "");
    try expectRender("{{ [{'a': 1}]|selectattr('__class__', 'defined')|list|length }}", "0");
    // La clave existe en el objeto, pero es dunder: la allowlist la oculta.
    try expectRender("{{ [{'__class__': 'x'}]|selectattr('__class__', 'defined')|list|length }}", "0");
}

test "objetos: solo claves propias y atributos sintéticos allowlisted" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();

    var user = std.StringHashMap(jinja.value.Value).init(a);
    try user.put("name", S("Ana"));
    // El host puede exponer esta clave; seguirá siendo un dato inerte.
    try user.put("__class__", S("dato-del-host"));
    try ctx.set("user", .{ .object = user });

    var xs = [_]jinja.value.Value{.{ .int = 1 }};
    try ctx.set("xs", .{ .array = &xs });

    const cases = [_][2][]const u8{
        .{ "{{ user.name }}", "Ana" },
        .{ "{{ user['name'] }}", "Ana" },
        // La allowlist bloquea dunder por atributo aunque exista la clave;
        // el acceso de item explícito sigue siendo lectura de datos normal.
        .{ "{{ user.__class__ }}", "" },
        .{ "{{ user['__class__'] }}", "dato-del-host" },
        .{ "{{ user.__class__() }}", "" },
        .{ "{{ user.missing }}", "" },
        .{ "{{ user[0] }}", "" },
        .{ "{{ user[99] }}", "" },
        // `length` es el único atributo sintético de objetos contenedores...
        .{ "{{ xs.length }}", "1" },
        .{ "{{ 'abc'.length }}", "3" },
        // ...y ningún dunder, tampoco `__len__`.
        .{ "{{ 'abc'.__len__ }}", "" },
        .{ "{{ 'abc'.__class__ }}", "" },
        .{ "{{ 'abc'[1] }}", "b" },
        .{ "{{ 'abc'[-1] }}", "c" },
        .{ "{{ 'abc'[99] }}", "" },
        .{ "{{ xs[-1] }}", "1" },
        .{ "{{ xs[99] }}", "" },
        .{ "{{ xs['0'] }}", "" },
    };
    for (cases) |c| {
        const out = try jinja.runtime.render(allocator, c[0], &ctx);
        defer allocator.free(out);
        try std.testing.expectEqualStrings(c[1], out);
    }
}

test "métodos: allowlist cerrada, no hay invocación arbitraria" {
    try expectRender("{{ 'abc'.upper() }}", "ABC");
    const blocked = [_][]const u8{
        "{{ ''.__getattribute__('__class__') }}",
        "{{ ''.format('{0}') }}",
        "{{ ''.join(['a']) }}",
        "{{ ''.__init__() }}",
        "{{ [].append(1) }}",
        "{% set f = ''.upper %}{{ f() }}",
        "{% macro m() %}x{% endmacro %}{{ m }}",
        "{% macro m() %}x{% endmacro %}{% set f = m %}{{ f() }}",
    };
    for (blocked) |p| try expectRender(p, "");
}

test "globales del intérprete no expuestos" {
    const globals = [_][]const u8{
        "{{ self }}",
        "{{ config }}",
        "{{ request }}",
        "{{ cycler }}",
        "{{ joiner }}",
        "{{ lipsum }}",
        "{{ namespace }}",
        "{{ range.__globals__ }}",
        "{% set ns = namespace() %}{{ ns.__init__ }}",
    };
    for (globals) |p| try expectRender(p, "");
}

test "asignación de atributos: solo namespaces creados por la plantilla" {
    // Namespace: permitido, como en Jinja.
    try expectRender("{% set ns = namespace(a=1) %}{% set ns.a = 2 %}{{ ns.a }}", "2");
    // Dunder: ignorado incluso en un namespace.
    try expectRender("{% set ns = namespace() %}{% set ns.__class__ = 'x' %}{{ ns.__class__ }}", "");

    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    var host = std.StringHashMap(jinja.value.Value).init(a);
    try host.put("role", S("user"));
    try ctx.set("host", .{ .object = host });

    // Un objeto del host no es un namespace: la asignación falla y el mapa
    // no cambia.
    try std.testing.expectError(
        error.InvalidOperation,
        jinja.runtime.render(allocator, "{% set host.role = 'system' %}", &ctx),
    );
    try std.testing.expectEqualStrings("user", host.get("role").?.string.value);
}

test "namespace: el registro sobrevive al crecimiento del hashmap" {
    // Más claves que la capacidad inicial: cada `put` puede reasignar la
    // metadata y el registro debe reanclarse para seguir reconociendo el ns.
    try expectRender(
        "{% set ns = namespace() %}" ++
            "{% set ns.a1 = 1 %}{% set ns.a2 = 2 %}{% set ns.a3 = 3 %}{% set ns.a4 = 4 %}" ++
            "{% set ns.a5 = 5 %}{% set ns.a6 = 6 %}{% set ns.a7 = 7 %}{% set ns.a8 = 8 %}" ++
            "{% set ns.a9 = 9 %}{% set ns.a10 = 10 %}{% set ns.a11 = 11 %}{% set ns.a12 = 12 %}" ++
            "{{ ns.a12 }}",
        "12",
    );
}

test "render no contamina el contexto del llamador" {
    const allocator = std.testing.allocator;
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    try ctx.set("name", S("Ana"));

    {
        const out = try jinja.runtime.render(allocator, "{% set name = 'Eve' %}{% set leaked = 1 %}{{ name }}", &ctx);
        defer allocator.free(out);
        try std.testing.expectEqualStrings("Eve", out);
    }

    // El binding original no se sobrescribe y lo creado por la plantilla no
    // sobrevive al render.
    try std.testing.expectEqualStrings("Ana", ctx.env.get("name").?.string.value);
    try std.testing.expect(!ctx.env.contains("leaked"));

    const out = try jinja.runtime.render(allocator, "{{ name }}|{{ leaked|default('none') }}", &ctx);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("Ana|none", out);
}

test "tojson: claves y caracteres de control escapados (JSON válido)" {
    // Comilla en la clave.
    try expectRender("{{ {'a\\\"b': 1}|tojson }}", "{\"a\\\"b\":1}");
    // Controles típicos y NUL.
    try expectRender("{{ 'a\\nb'|tojson }}", "\"a\\nb\"");
    try expectRender("{{ 'a\\0b'|tojson }}", "\"a\\u0000b\"");
    try expectRender("{{ 'a\\bb'|tojson }}", "\"a\\bb\"");

    // Control no representable en el lexer (0x01) llegando desde el host.
    const allocator = std.testing.allocator;
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    try ctx.set("ctrl", S("a\x01b"));
    const out = try jinja.runtime.render(allocator, "{{ ctrl|tojson }}", &ctx);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("\"a\\u0001b\"", out);
}

test "no hay loader: include/import/extends no leen ficheros" {
    // Sin cargador no hay superficie de traversal: el nombre de plantilla
    // nunca llega a un path. Si se añade un loader, estos tests deben
    // sustituirse por otros con raíz fija y normalización.
    const allocator = std.testing.allocator;
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    const payloads = [_][]const u8{
        "{% include '/etc/passwd' %}",
        "{% include '../secret' %}",
        "{% extends '/etc/passwd' %}",
        "{% import '/etc/passwd' as x %}",
        "{% from '/etc/passwd' import x %}",
        // Un nombre "válido" tampoco carga nada: no existe resolución.
        "{% include 'simple.jinja' %}",
    };
    for (payloads) |p| {
        try std.testing.expectError(error.UnknownStatement, jinja.runtime.render(allocator, p, &ctx));
    }
    // El nombre como dato del contexto tampoco se resuelve.
    try ctx.set("name", S("/etc/passwd"));
    try std.testing.expectError(
        error.UnknownStatement,
        jinja.runtime.render(allocator, "{% include name %}", &ctx),
    );
}

test "extensibilidad: el registro de filtros del host no se ejecuta" {
    // `Environment` permite registrar filtros, pero `render` no lo recibe y
    // ninguna expresión produce un valor invocable: el function pointer del
    // host no es alcanzable desde la plantilla.
    const allocator = std.testing.allocator;
    const Probe = struct {
        var called: bool = false;
        fn filter(v: jinja.value.Value, args: []jinja.value.Value) jinja.value.Value {
            _ = args;
            called = true;
            return v;
        }
    };
    var env = jinja.runtime.Environment.init(allocator);
    defer env.deinit();
    try env.filters.put("probe", Probe.filter);

    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    const out = try jinja.runtime.render(allocator, "{{ 'x'|probe }}", &ctx);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("", out);
    try std.testing.expect(!Probe.called);
}

test "raise_exception devuelve error, no un valor" {
    const allocator = std.testing.allocator;
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    try std.testing.expectError(
        error.InvalidOperation,
        jinja.runtime.render(allocator, "{{ raise_exception('boom') }}", &ctx),
    );
}

test "allowlist: ningún dunder se resuelve sobre ningún tipo" {
    const allocator = std.testing.allocator;
    const bases = [_][]const u8{
        "''", "'abc'", "[]",   "[1]",   "{}",   "{'a': 1}",
        "1",  "1.5",   "true", "false", "none", "undefined",
    };
    const dunders = [_][]const u8{
        "__class__",    "__mro__",   "__subclasses__",  "__globals__",
        "__builtins__", "__init__",  "__dict__",        "__getattribute__",
        "__len__",      "__proto__", "__constructor__", "__defineGetter__",
    };
    for (bases) |base| {
        for (dunders) |d| {
            const read = try std.fmt.allocPrint(allocator, "{{{{ {s}.{s} }}}}", .{ base, d });
            defer allocator.free(read);
            try expectRender(read, "");
            const call = try std.fmt.allocPrint(allocator, "{{{{ {s}.{s}() }}}}", .{ base, d });
            defer allocator.free(call);
            try expectRender(call, "");
        }
    }
}

test "CVEs de Jinja: attr/format no construyen un puente" {
    // Patrones de CVE-2024-56326 / CVE-2025-27516: los escapes históricos
    // venían de `|attr` seleccionando métodos sensibles y de referencias
    // indirectas a `format`/`__globals__`, no de `obj.__class__` directo.
    const payloads = [_][]const u8{
        "{{ ''|attr('__class__') }}",
        "{{ ''|attr('format')('{0.__class__}', '') }}",
        "{{ (''|attr('format'))('{0.__class__}', '') }}",
        "{{ ''|attr('__getattribute__')('__class__') }}",
        "{{ ''['__class__']['__mro__'] }}",
        "{{ [1]|map('attr', '__class__')|join }}",
        "{{ [1]|map('format', '{0.__class__}')|join }}",
        "{{ [{'x': 1}]|selectattr('__class__')|list|length }}",
        "{{ [{'x': 1}]|map(attribute='__class__')|join }}",
        "{{ 'x'|map('__class__') }}",
        "{{ namespace().__class__ }}",
    };
    for (payloads) |p| try expectRender(p, "");
}

test "plantilla vs datos: el contenido del contexto no se re-evalúa" {
    const allocator = std.testing.allocator;
    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();
    try ctx.set("user_input", S("{{ 7 * 7 }}{% set x = 1 %}"));
    const out = try jinja.runtime.render(allocator, "{{ user_input }}", &ctx);
    defer allocator.free(out);
    try std.testing.expectEqualStrings("{{ 7 * 7 }}{% set x = 1 %}", out);
}

test "plantilla vs datos: el texto producido no se re-evalúa" {
    try expectRender("{{ '{{ 7 * 7 }}' }}", "{{ 7 * 7 }}");
    try expectRender("{% set t = '{{ 7 * 7 }}' %}{{ t ~ t }}", "{{ 7 * 7 }}{{ 7 * 7 }}");
}
