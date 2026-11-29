#!/usr/bin/env python3
"""Regenera (o verifica) las referencias de paridad de tests/fixtures.

Uso:
    python3 tools/gen_fixture_refs.py            # reescribe *.expected.txt
    python3 tools/gen_fixture_refs.py --check    # falla si están desactualizadas

Requiere jinja2 3.1.6. Los contextos deben coincidir con los de
tests/fixtures_test.zig y tests/parity.zig.
"""

import argparse
import pathlib
import sys

import jinja2

ROOT = pathlib.Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "tests" / "fixtures"

GENERIC_CONTEXT = {
    "messages": [
        {"role": "system", "content": "You are helpful."},
        {"role": "user", "content": "Hi"},
        {"role": "assistant", "content": "Hello!"},
    ],
    "add_generation_prompt": True,
    "bos_token": "<s>",
    "eos_token": "</s>",
}

QWEN_CASES = {
    "user_only": [{"role": "user", "content": "Hello"}],
    "system_user": [
        {"role": "system", "content": "You are a helpful assistant."},
        {"role": "user", "content": "Hello"},
    ],
    "user_assistant_user": [
        {"role": "user", "content": "Hi"},
        {"role": "assistant", "content": "Hello! How can I help?"},
        {"role": "user", "content": "Tell me a joke"},
    ],
    "assistant_with_think": [
        {"role": "user", "content": "Hi"},
        {
            "role": "assistant",
            "content": "<think>reasoning here</think>\nThe answer is 42",
        },
        {"role": "user", "content": "Thanks"},
    ],
    "assistant_with_tool_calls": [
        {"role": "user", "content": "Weather in Madrid?"},
        {
            "role": "assistant",
            "content": "",
            "tool_calls": [
                {
                    "id": "call_1",
                    "type": "function",
                    "function": {
                        "name": "get_weather",
                        "arguments": {"city": "Madrid", "days": 3},
                    },
                }
            ],
        },
        {"role": "tool", "content": "sunny"},
        {"role": "assistant", "content": "It is sunny in Madrid."},
    ],
    "multi_turn_tool": [
        {"role": "user", "content": "Weather in Madrid?"},
        {
            "role": "assistant",
            "content": "",
            "tool_calls": [
                {
                    "function": {
                        "name": "get_weather",
                        "arguments": {"city": "Madrid"},
                    }
                }
            ],
        },
        {"role": "tool", "content": "sunny"},
        {"role": "user", "content": "And in Paris?"},
    ],
    "user_only_no_gen_prompt": [{"role": "user", "content": "Hello"}],
}


def entries():
    for name in ("simple", "roles", "turns"):
        source = (FIXTURES / f"{name}.jinja").read_text()
        yield name, jinja2.Template(source).render(**GENERIC_CONTEXT)

    source = (FIXTURES / "qwenputer_chat_template.jinja").read_text()
    template = jinja2.Template(source)
    for name, messages in QWEN_CASES.items():
        kwargs = {"add_generation_prompt": True, "add_vision_id": False}
        if name == "user_only_no_gen_prompt":
            kwargs["add_generation_prompt"] = False
        yield f"qwenputer_{name}", template.render(messages=messages, **kwargs)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="no escribe, solo verifica")
    args = parser.parse_args()

    stale = []
    for name, output in entries():
        path = FIXTURES / f"{name}.expected.txt"
        data = output.encode()
        if args.check:
            if not path.exists() or path.read_bytes() != data:
                stale.append(name)
        else:
            path.write_bytes(data)

    if args.check:
        if stale:
            print(f"jinja2 {jinja2.__version__}: referencias desactualizadas: {', '.join(stale)}")
            return 1
        print(f"jinja2 {jinja2.__version__}: todas las referencias están al día")
    else:
        print(f"jinja2 {jinja2.__version__}: referencias regeneradas")
    return 0


if __name__ == "__main__":
    sys.exit(main())
