# NOTICE

El código de este paquete está bajo **MIT OR Apache-2.0**, a elección del
usuario (ver `LICENSE.md`). Incluye además un fichero de terceros.

## Chat template de Qwen / Qwenputer — Apache-2.0

`tests/fixtures/qwenputer_chat_template.jinja` (MD5
`94f89e03284d911fc65d06422439fd79`, 7.756 bytes) es **byte-idéntico** a:

- `llama.cpp/models/templates/Qwen3.5-4B.jinja` (llama.cpp obtiene estas
  plantillas de HuggingFace con `scripts/get_chat_template.py`;
  `models/templates/README.md`);
- `chat_template.jinja` y el campo `chat_template` de `tokenizer_config.json`
  en `/ai/models/Qwen3.8-4B-Distill/`.

Es la plantilla propia de **Qwen/Qwen3.5-4B**, sin modificaciones: el modelo
distilado declara `license: apache-2.0` en su README y el proyecto Qwenputer
afirma que los pesos son Apache-2.0 por derivar de Qwen3.5-4B. Su licencia es
Apache-2.0 exclusivamente; texto íntegro en `LICENSE-APACHE.txt`.

No es la variante de `vllm/rust/src/chat/tests/templates/qwen35.jinja`: ésa
tiene la rama `enable_thinking` invertida (acepta `true`, no `false`) y difiere
en el byte 7.635. Tampoco fue escrita por el proyecto Qwenputer (cuyo código sí
es MIT, Copyright (c) 2026 Divyansh Agrawal): éste solo la consume sin cambios.

Las referencias `qwenputer_*.expected.txt` se generaron con `jinja2` 3.1.6
siguiendo `/ai/repos/2026/qwenputer/experimental/riscv/gen_jinja_ref.py`.
Las otras tres plantillas (`simple`, `roles`, `turns`) y sus referencias son
originales de este paquete.
