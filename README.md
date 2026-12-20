# zig-jinja

Motor de plantillas Jinja2 en Zig, extraído como paquete independiente de
[`zig-ai`](../zig-ai-clean) (`src/jinja/`) y mantenido aquí de forma autónoma,
con endurecimiento de seguridad propio (ver [Seguridad](#seguridad)).

- **Zig:** 0.16.0 o superior.
- **Dependencias:** ninguna fuera de la biblioteca estándar.
- **Módulo público:** `jinja` (`@import("jinja")`).

## Estructura

| Archivo | Contenido |
| --- | --- |
| `src/lexer.zig` | Tokenización: texto, `{{ ... }}`, `{% ... %}`, `{# ... #}`, literales y operadores. Maneja marcadores de recorte (`{%-`, `-%}`). |
| `src/parser.zig` | AST y parser de expresiones y sentencias. |
| `src/value.zig` | Sistema de tipos dinámico (`none`, `undefined`, `bool`, `int`, `float`, `string`, `markup`, `array`, `object`) con *input marking* para seguridad ante inyección de tokens. |
| `src/runtime.zig` | Contexto, entorno y ejecución del AST: `if/elif/else`, `for/else`, `set`, macros, llamadas, miembros y operadores. |
| `src/builtins.zig` | Filtros, tests y funciones globales (priorizados para chat templates), incluido `xmlattr`. |
| `src/escape.zig` | Escapado por contexto HTML (texto, atributo, URL, JS, CSS, comentario) y máquina de estados del marcado; modo opt-in. |
| `src/root.zig` | Re-exportación de los seis submódulos. |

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
        .url = "https://github.com/samooth/zig-jinja/archive/refs/tags/v0.2.1.tar.gz",
        .hash = "jinja-0.2.1-BbVy-B-6BAD8vgVFHWXwNwvplVI4WoRqEGxPxydc2ANd",
    },
},
```

Para obtener el hash en tu propio proyecto (y añadirlo a tu `build.zig.zon`):

```sh
zig fetch --save https://github.com/samooth/zig-jinja/archive/refs/tags/v0.2.1.tar.gz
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

El autoescape HTML es **opt-in** (por defecto la salida no se escapa, que es lo
correcto para chat templates):

```zig
ctx.autoescape = .html; // escapa por contexto: texto, atributo, URL, script, style
ctx.limits.max_steps = 100_000; // presupuestos por render (salida, arena, pasos)
```

## API

```zig
const jinja = @import("jinja");

jinja.lexer;    // tokenize, Token (line/column/loc/keyword), keywords, LexerResult...
jinja.parser;   // parse, parseTokens, Node, Kind, ParseResult...
jinja.value;    // Value, JinjaString, Part, operadores...
jinja.runtime;  // Context, Limits, Environment, render, renderAst, execute...
jinja.builtins; // applyFilter, runTest...
jinja.escape;   // Autoescape, HtmlContext, escapeHtml, sanitizeUrl...
```

## Ejemplos

```sh
zig build example      # compila examples/hello.zig y examples/chat.zig
zig build run-hello    # Hola mundo!
zig build run-chat     # render de un chat template minimalista
```

Ambos ejemplos se compilan en CI, así que el código de `examples/` no puede
romperse sin que la suite lo detecte; los demás fragmentos del README son
ilustrativos.

## Seguridad

El motor no expone capacidades del intérprete anfitrión:

- `Value` no puede representar funciones ni referencias al host: solo datos.
- La resolución de atributos está cerrada: claves propias de los objetos y
  `length` de arrays y cadenas. No hay filtro `attr` ni acceso dinámico a
  atributos.
- `{% set ns.attr = v %}` solo se permite sobre objetos creados por
  `namespace()` (como en Jinja); los nombres dunder se ignoran.
- Cada `render` se ejecuta en un scope hijo: las variables y macros de la
  plantilla no contaminan el `Context` del llamador.
- Una sola puerta de acceso: `Value.getAttr` decide qué se puede leer (claves
  propias de objetos, `length`). Ningún dunder se resuelve, ni `__len__`, y los
  métodos invocables son una lista fija; el parser no resuelve atributos.
- Autoescape HTML opt-in (`ctx.autoescape = .html`) consciente del contexto:
  texto, atributo (con y sin comillas), `href`/`src` (bloquea `javascript:`,
  `data:`...), `<script>`, `<style>`, comentarios y nombres de atributo
  generados. `markup` es un tipo propio del sistema de valores (no un flag) y
  solo lo producen `safe`/`e`, `xmlattr`, la captura de `set`, la salida de
  macros y el constructor explícito del host.
- `xmlattr` valida los nombres de atributo (allowlist) y nunca emite event
  handlers; los valores se escapan como atributos.
- No hay cargador de plantillas: `include`, `import` y `extends` se rechazan
  en el parser y el motor no accede al sistema de ficheros. Si se añade un
  loader, debe resolver contra una raíz fija con normalización, rechazar rutas
  absolutas, `..` y enlaces que escapen de la raíz, y no derivar código ni
  ficheros intermedios de nombres de plantilla.
- No hay caché de bytecode ni ficheros temporales: el AST vive en memoria en
  una arena por parseo. Si se persiste una caché, la clave debe incluir versión
  del motor, modo de autoescape, configuración de sandbox y hash de
  contenido/entorno; y el fichero debe crearse en un directorio privado con
  permisos restrictivos y escritura atómica.
- `Environment` (filtros/tests) no está cableado a `render`: ninguna función
  registrada por el host se ejecuta desde una plantilla. Si se cablea, los
  filtros son código de confianza del host con todos sus privilegios: no deben
  exponer E/S de sistema ni evaluación dinámica.
- El motor es un intérprete sobre un AST de datos con vocabulario cerrado de
  nodos (`parser.Kind`), sin generación de código, JIT ni compilación a código
  nativo: la plantilla nunca se convierte en código del host. Si alguna vez se
  compila a código nativo, la ejecución debe aislarse (proceso/worker sin
  acceso a módulos internos) y el compilador tratarse como privilegiado.

Los objetos que el host introduce en el contexto son de su confianza: el motor
los trata como datos y no los muta. `tests/security.zig` fija estas
invariantes con los payloads clásicos de escape de Jinja/Python.

La plantilla es **código de confianza**: `render`/`parse` reciben el source de la
plantilla, y la entrada del usuario va en el `Context` como valores. El motor
imprime esos valores literales: nunca los interpreta como plantilla ni
re-evalúa el texto que produce el render.

Ante plantillas hostiles el motor tampoco hace panic: la aritmética entera
comprueba overflow, los casts de float/enteros están guardados, el anidamiento
y la recursión de macros tienen cota, y cada render tiene presupuestos de
salida, memoria de arena y pasos (`Context.limits`, ampliables por el host),
además de topes en `range()`/`indent()` (`tests/robustness.zig`). Un fuzz
determinista con semilla fija cubre plantillas, bytes aleatorios y el estado
HTML (`tests/fuzz.zig`).

## Tests

```sh
zig build test                                      # Debug: 108/108
zig build -Doptimize=ReleaseFast test                # optimizado
zig fmt --check build.zig build.zig.zon src tests test_units.zig examples   # formato
```

La suite es **completamente autocontenida: 108 tests, 0 omitidos**. Un único
binario (`test_units.zig`) recoge los tests inline de los seis ficheros del
motor; otros seis consumen el módulo público como lo haría un proyecto externo:

- `tests/smoke.zig` — API pública.
- `tests/fixtures_test.zig` — tres plantillas propias contra referencias de `jinja2`.
- `tests/parity.zig` — los 7 casos del oráculo Qwenputer (incluye tool calls y `<think>`).
- `tests/security.zig` — frontera de objetos/atributos y anti-SSTI.
- `tests/robustness.zig` — entradas hostiles: overflow, casts, profundidad y recursos.
- `tests/escaping.zig` — autoescape HTML opt-in, `markup` y `xmlattr`.
- `tests/fuzz.zig` — fuzz determinista: fragmentos y gramática de plantillas, bytes aleatorios y la máquina de estados HTML.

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
