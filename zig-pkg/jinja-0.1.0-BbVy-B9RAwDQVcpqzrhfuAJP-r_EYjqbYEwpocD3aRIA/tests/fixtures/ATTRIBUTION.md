# Origen de las plantillas

- `simple.jinja`, `roles.jinja` y `turns.jinja`: originales de este paquete.
  Sus `*.expected.txt` salen de `jinja2` 3.1.6 con el contexto de
  `tests/fixtures_test.zig`.
- `qwenputer_chat_template.jinja`: plantilla de Qwen/Qwen3.5-4B, Apache-2.0.
  Byte-idéntica a `llama.cpp/models/templates/Qwen3.5-4B.jinja` y a la copia
  local de `/ai/models/Qwen3.8-4B-Distill/`. No es la variante de vllm, que
  invierte la condición `enable_thinking`. Ver `LICENSE-APACHE.txt`.

Detalles completos en `NOTICE.md`. Los siete casos `qwenputer_*.expected.txt`
se generaron el 2026-11-29 siguiendo
`/ai/repos/2026/qwenputer/experimental/riscv/gen_jinja_ref.py`.
