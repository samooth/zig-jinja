# zig-jinja

Motor de plantillas Jinja2 en Zig, extraído como paquete independiente de
[`zig-ai`](../zig-ai-clean) (`src/jinja/`). El código del motor se conserva
idéntico al del proyecto original; aquí solo cambia el empaquetado.

- **Zig:** 0.16.0 o superior.
- **Dependencias:** ninguna fuera de la biblioteca estándar.
- **Módulo público:** `jinja` (`@import("jinja")`).

## Estructura

| Archivo | Contenido |
| --- | --- |
| `src/lexer.zig` | Tokenización: texto, `{{ ... }}`, `{% ... %}`, `{# ... #}`, literales y operadores. Maneja marcadores de recorte (`{%-`, `-%}`). |
| `src/parser.zig` | AST y parser de expresiones y sentencias. |
| `src/value.zig` | Sistema de tipos dinámico (`none`, `undefined`, `bool`, `int`, `float`, `string`, `array`, `object`) con *input marking* para seguridad ante inyección de tokens. |
| `src/runtime.zig` | Contexto, entorno y ejecución del AST: `if/elif/else`, `for/else`, `set`, macros, llamadas, miembros y operadores. |
| `src/builtins.zig` | Filtros, tests y funciones globales (priorizados para chat templates). |
| `src/root.zig` | Re-exportación de los cinco submódulos. |

El lexer no copia cada token: `Token.value` es una vista sobre el único buffer
de `LexerResult.source` (salvo las cadenas con escapes, que viven en su arena).
`Token` añade `line`, `column`, `loc` y `keyword` para diagnósticos
`archivo:línea:columna`; las keywords se reconocen con un `StaticStringMap` en
comptime. No liberes `Token.value`: `LexerResult.deinit()` se encarga de todo.

El uso previsto son **chat templates** de modelos (Qwen, Llama, Mistral…), que
es el escenario para el que el motor fue desarrollado y verificado contra
`jinja2` de Python.

## Uso desde otro proyecto

Añade la dependencia en `build.zig.zon`. Para un checkout local:

```zig
.dependencies = .{
    .jinja = .{ .path = "../zig-jinja" },
},
```

Para una versión publicada, sustituye `.path` por el tarball del tag y su hash:

```zig
.dependencies = .{
    .jinja = .{
        .url = "https://github.com/samooth/zig-jinja/archive/refs/tags/v0.1.0.tar.gz",
        .hash = "jinja-0.1.0-BbVy-B9RAwDQVcpqzrhfuAJP-r_EYjqbYEwpocD3aRIA",
    },
},
```

Para obtener el hash en tu propio proyecto (y añadirlo a tu `build.zig.zon`):

```sh
zig fetch --save https://github.com/samooth/zig-jinja/archive/refs/tags/v0.1.0.tar.gz
```

La dependencia `.path` de arriba es útil para desarrollar contra un checkout
local; la versión publicada es la del tarball.

Expón el módulo en `build.zig`:

```zig
const jinja = b.dependency("jinja", .{}).module("jinja");
exe.root_module.addImport("jinja", jinja);
```

Y renderiza en tu código:

```zig
const std = @import("std");
const jinja = @import("jinja");

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;

    var ctx = jinja.runtime.Context.init(allocator);
    defer ctx.deinit();

    try ctx.set("name", .{ .string = .{ .value = "Ana", .is_input = false } });
    try ctx.set("items", .{ .array = &.{
        .{ .int = 1 },
        .{ .int = 2 },
        .{ .int = 3 },
    } });

    const out = try jinja.runtime.render(
        allocator,
        "Hola {{ name }}: {% for i in items %}{{ i }}{% endfor %}",
        &ctx,
    );
    defer allocator.free(out); // el llamador es dueño del resultado

    std.debug.print("{s}\n", .{out});
}
```

Si vas a renderizar la misma plantilla muchas veces, analízala una sola vez:

```zig
var parsed = try jinja.parser.parse(allocator, source);
defer parsed.deinit();

const out = try jinja.runtime.renderAst(allocator, parsed.root, &ctx);
defer allocator.free(out);
```

`renderAst` libera los temporales de la evaluación con una arena por render;
solo la cadena devuelta pertenece al `allocator` del llamador.

## API

```zig
const jinja = @import("jinja");

jinja.lexer;    // tokenize, Token (line/column/loc/keyword), keywords, LexerResult...
jinja.parser;   // parse, parseTokens, Node, Kind, ParseResult...
jinja.value;    // Value, JinjaString, Part, operadores...
jinja.runtime;  // Context, Environment, render, renderAst, execute...
jinja.builtins; // applyFilter, runTest...
```

## Ejemplos

```sh
zig build example      # compila examples/hello.zig y examples/chat.zig
zig build run-hello    # Hola mundo!
zig build run-chat     # render de un chat template minimalista
```

Ambos ejemplos se compilan en CI, así que los fragmentos de este README no
pueden romperse sin que la suite lo detecte.

## Tests

```sh
zig build test                                      # Debug: 53/53
zig build -Doptimize=ReleaseFast test                # optimizado
zig fmt --check src tests test_units.zig build.zig   # formato
```

La suite es **completamente autocontenida: 53 tests, 0 omitidos**. Un único
binario (`test_units.zig`) recoge los tests inline de los cinco ficheros del
motor; otros tres consumen el módulo público como lo haría un proyecto externo:

- `tests/smoke.zig` — API pública.
- `tests/fixtures_test.zig` — tres plantillas propias contra referencias de `jinja2`.
- `tests/parity.zig` — los 7 casos del oráculo Qwenputer (incluye tool calls y `<think>`).

Las plantillas y referencias están embebidas con `@embedFile` en
`tests/fixtures/`; no hay rutas absolutas ni tests que se omitan. Origen y
atribución en `tests/fixtures/ATTRIBUTION.md`. Para regenerar/verificar las
referencias con `jinja2` 3.1.6:

```sh
python3 tools/gen_fixture_refs.py            # reescribe *.expected.txt
python3 tools/gen_fixture_refs.py --check    # falla si están desactualizadas
```

La misma suite se ejecuta en CI (Zig 0.16.0, Debug + ReleaseFast, ejemplos y
verificación de fixtures).

## Licencia

**MIT OR Apache-2.0**, a elección del usuario: texto MIT en `LICENSE-MIT.txt`
y texto Apache-2.0 en `LICENSE-APACHE.txt`. La plantilla Qwen incluida es
Apache-2.0 exclusivamente; procedencia y excepción en `NOTICE.md`.

## Origen

Extraído de `zig-ai` el 2026-11-29. El motor se diseñó como port de la
implementación de referencia de `llama.cpp` (`common/jinja/`) adaptado a Zig,
con foco en la paridad de los chat templates frente a Python `jinja2`.
