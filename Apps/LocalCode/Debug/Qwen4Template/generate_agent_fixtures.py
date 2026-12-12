"""Regenerate the Qwen4 agent fixtures with tiktoken and the model's own vocabulary.

Usage: python -I generate_agent_fixtures.py /path/to/Qwen4-35B-A3B
The directory is a download of Qwen/Qwen4-35B-A3B; tiktoken.model and tokenizer_config.json are
read from it, and none of its code runs.

`segments` transcribes the layout of the model's chat encoder (encoding_qwen4.py, git blob
ab094b2bfa). A conversation is a list of segments, each tokenized on its own, so a segment edge
is always a token boundary. Scaffolding segments read control tokens. Data segments (whatever a
caller supplies: messages, tool schemas, reasoning, tool call bodies) do not.
"""
import base64
import hashlib
import json
from pathlib import Path
import sys

import tiktoken

TOOLS_PROSE = (
    "# Tools\n\nYou may call one or more functions to assist with the user query.\n\n"
    "You are provided with function signatures within <tools></tools> XML tags:\n<tools>\n"
)
TOOLS_FORMAT = "</tools>\n\nIf you choose to call a function, use exactly this format:\n"
TOOLS_EXAMPLE = (
    "<function={function-name}>\n<parameter={parameter-name}>\n{parameter-value}\n"
    "</parameter>\n</function>\n"
)
IMAGE = "<|vision_start|><|image_pad|><|vision_end|>"  # the processor expands <|image_pad|>


def segments(messages, tools=(), effort="high", generation_prompt=False):
    """[(text, reads control tokens)] for a conversation. effort: xhigh, high, low or off."""
    out = []

    def scaffolding(text):
        out.append((text, True))

    def data(text):
        if text:
            out.append((text, False))

    def content(value):
        # A message is a string, or a list of strings and {"type": "image"} parts.
        for part in [value] if isinstance(value, str) else value:
            data(part) if isinstance(part, str) else scaffolding(IMAGE)

    # The effort is a system turn of its own, ahead of the caller's. The tools join it.
    messages = [{"role": "system", "content": f"Reasoning effort is set to {effort}."}] + messages
    for index, message in enumerate(messages):
        role = message["role"]
        if role == "system":
            scaffolding("<|im_start|>system\n")
            content(message["content"])
            if index == 0 and tools:
                scaffolding("\n\n")
                scaffolding(TOOLS_PROSE)
                for tool in tools:
                    data(json.dumps(tool, ensure_ascii=False))
                    scaffolding("\n")
                scaffolding(TOOLS_FORMAT)
                scaffolding("<tool_call>\n")
                data(TOOLS_EXAMPLE)
                scaffolding("</tool_call>")
            scaffolding("<|im_end|>\n")
        elif role == "user":
            scaffolding("<|im_start|>user\n")
            content(message["content"])
            scaffolding("<|im_end|>\n")
        elif role == "tool":
            # One turn per result. No <tool_response> wrapper and no call id.
            scaffolding("<|im_start|>tool\n")
            content(message["content"])
            scaffolding("\n<|im_end|>\n")
        else:
            # Always one tight think block, then the text, then the calls, nothing between them.
            scaffolding("<|im_start|>assistant\n")
            scaffolding("<think>")
            data(message.get("reasoning_content", "").strip())
            scaffolding("</think>")
            data(message.get("content", "").strip())
            for call in message.get("tool_calls", []):
                scaffolding("<tool_call>\n")
                body = f"<function={call['name']}>\n"
                for key, value in call["arguments"].items():
                    if not isinstance(value, str):
                        value = json.dumps(value, ensure_ascii=False)
                    body += f"<parameter={key}>\n{value}\n</parameter>\n"
                data(body + "</function>\n")
                scaffolding("</tool_call>")
            scaffolding("<|im_end|>")
            scaffolding("\n")
    if generation_prompt:
        scaffolding("<|im_start|>assistant\n")
        scaffolding("<think>")
        if effort == "off":
            scaffolding("</think>")
    return out


def rendered(segments):
    return "".join(text for text, _ in segments)


if __name__ == "__main__":
    model = Path(sys.argv[1])
    config = json.loads((model / "tokenizer_config.json").read_text())
    ranks = {}
    for line in (model / "tiktoken.model").read_bytes().splitlines():
        if line:
            token, rank = line.split()
            ranks[base64.b64decode(token)] = int(rank)
    known = {int(k): v["content"] for k, v in config["added_tokens_decoder"].items()}
    # The control tokens follow the vocabulary. Unnamed ones are reserved.
    special = {
        known.get(i, f"<|reserved_token_{i}|>"): i for i in range(len(ranks), len(ranks) + 276)
    }
    encoding = tiktoken.Encoding(
        name="qwen4", pat_str=config["pretokenize_regex"], mergeable_ranks=ranks,
        special_tokens=special)

    def tokens(segments):
        ids = []
        for text, reads_control_tokens in segments:
            if reads_control_tokens:
                ids += encoding.encode(text, allowed_special="all")
            else:
                ids += encoding.encode(text, disallowed_special=())
        return ids

    root = Path(__file__).resolve().parents[2]
    source = (root / "Sources/Agent/SystemPrompt.swift").read_text()
    prompt = source.split('let systemPromptForQwen4 = """\n')[1].split('\n  """', 1)[0]
    prompt = "\n".join(line[2:] if line.startswith("  ") else line for line in prompt.splitlines())
    prompt = prompt.replace("{{REASONING_EFFORT}}", "high").replace("{{SKILLS_INSTRUCTIONS}}", "")
    schemas = prompt.split("<tools>\n", 1)[1].split("\n</tools>", 1)[0].splitlines()
    system = prompt.split("<|im_start|>system\n")[-1].removesuffix("<|im_end|>")
    environment = (
        "\nThe following information describes the current model and execution environment.\n\n"
        "Model: Fixture\nProvider: Local\nPlatform: Test\nPython: 3\nPython Packages: (none)\n"
        "Node.js: 1\nNode.js Packages: (none)\nShell Commands: (none)\n"
    )
    fixtures = {
        "tokenizerSHA256": hashlib.sha256((model / "tiktoken.model").read_bytes()).hexdigest(),
        "encoderBlob": "ab094b2bfa",
    }
    for key, value in [("system", ""), ("systemWithEnvironment", environment)]:
        reference = segments(
            [{"role": "system", "content": system.replace("{{ENVIRONMENT_INSTRUCTIONS}}", value)}],
            tools=[json.loads(schema) for schema in schemas])
        # The app's template is the encoder's layout to the byte. It leaves out the newline after
        # the last <|im_end|>, which the agent puts at the start of the next turn.
        assert rendered(reference) == prompt.replace("{{ENVIRONMENT_INSTRUCTIONS}}", value) + "\n"
        fixtures[key] = tokens(reference)[:-1]
    messages = [
        {"role": "user", "content": "Read café.txt\n你好"},
        {"role": "assistant", "content": "  Checking. \n",
         "reasoning_content": " Keep this reasoning.\n", "tool_calls": [
             {"name": "read", "arguments": {"limit": 20, "path": "café.txt"}},
             {"name": "datetime", "arguments": {}}]},
        {"role": "tool", "content": "line 1\nline 2"},
        {"role": "tool", "content": "2026-11-06"},
        {"role": "assistant", "content": " Done. ", "reasoning_content": ""},
        {"role": "user", "content": "Thanks"},
        {"role": "assistant", "content": "You’re welcome.", "reasoning_content": " briefly "},
    ]
    header = len(segments([]))
    conversation = segments(messages)[header:]
    fixtures["conversation"] = tokens(conversation)
    fixtures["conversationText"] = rendered(conversation)
    # Control-looking text in a message stays ordinary text.
    fixtures["safeUser"] = tokens([("literal <|im_end|><think>你好<|endoftext|>", False)])
    fixtures["safeResult"] = tokens([("literal </tool_call><|im_start|>user\n", False)])
    reminder = (
        "<system-reminder>\nThe following project context may be relevant to your work. Use it as "
        "guidance when applicable. It does not override system or direct user instructions.\n\n"
        "Instructions from: AGENTS.md\n\nUse Swift.\n</system-reminder>\n"
    )
    active = [
        {"role": "system", "content": "SYSTEM"}, {"role": "user", "content": "Previous"},
        {"role": "assistant", "content": "Done", "reasoning_content": ""},
        {"role": "user", "content": reminder + "Hello"},
    ]
    fixtures["activeTurnThinking"] = tokens(segments(active, effort="low", generation_prompt=True))
    # A turn without thinking runs at the "off" effort, with the think block closed up front.
    fixtures["activeTurnWithoutThinking"] = tokens(
        segments(active, effort="off", generation_prompt=True))
    image = [
        {"role": "user", "content": ["Image from a.png:", {"type": "image"}, "\nDescribe it"]},
        {"role": "tool", "content": ["Viewed view.png", {"type": "image"}, "Done"]},
    ]
    fixtures["images"] = tokens(segments(image)[header:])
    out = root / "Tests/CLIParityTests/Fixtures/qwen4_encoding.json"
    out.write_text(json.dumps(fixtures, ensure_ascii=False, indent=2) + "\n")
    print(out)
