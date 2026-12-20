//! Raíz única de los tests unitarios inline del motor.
//!
//! Zig recoge los tests de todos los ficheros importados por esta raíz, así
//! que un único binario cubre lexer, parser, value, runtime y builtins sin
//! duplicar los tests de los imports (como pasaba cuando cada fichero era raíz
//! de su propio binario). Al estar la raíz en el directorio del paquete, los
//! `@embedFile("../tests/fixtures/...")` de `src/` caen dentro del package
//! path.
//!
//! No importa el módulo `jinja`: esta raíz usa los ficheros directamente para
//! que ningún fichero pertenezca a dos módulos a la vez.

test {
    _ = @import("src/lexer.zig");
    _ = @import("src/parser.zig");
    _ = @import("src/value.zig");
    _ = @import("src/runtime.zig");
    _ = @import("src/builtins.zig");
    _ = @import("src/escape.zig");
}
