//! Motor Jinja2 en Zig — módulo raíz del paquete `jinja`.
//!
//! Extraído de zig-ai (`src/jinja/`). Sin dependencias fuera de std.
//! Superficie pública: `lexer`, `parser`, `value`, `runtime` y `builtins`.

pub const lexer = @import("lexer.zig");
pub const parser = @import("parser.zig");
pub const value = @import("value.zig");
pub const runtime = @import("runtime.zig");
pub const builtins = @import("builtins.zig");
pub const escape = @import("escape.zig");
