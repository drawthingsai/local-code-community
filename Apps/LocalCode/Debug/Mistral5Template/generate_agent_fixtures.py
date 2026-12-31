"""Regenerate the Mistral 5 agent fixtures using the checkpoint's full Tekken v15 file.

Install mistral-common[image]==1.13.1, then run
python -I generate_agent_fixtures.py /path/to/tekken.json
"""
import hashlib
import json
from pathlib import Path
import sys
import textwrap

from mistral_common.protocol.instruct.messages import (
    AssistantMessage, SystemMessage, TextChunk, ThinkChunk, ToolMessage, UserMessage,
)
from mistral_common.protocol.instruct.request import InstructRequest, ModelSettings
from mistral_common.protocol.instruct.tool_calls import FunctionCall, Tool, ToolCall
from mistral_common.tokens.tokenizers.instruct import InstructTokenizerV15
from mistral_common.tokens.tokenizers.mistral import MistralTokenizer


if __name__ == "__main__":
    path = Path(sys.argv[1])
    encoder = MistralTokenizer.from_file(str(path)).instruct_tokenizer
    assert isinstance(encoder, InstructTokenizerV15)
    root = Path(__file__).resolve().parents[2]
    source = (root / "Sources/Agent/SystemPrompt.swift").read_text()
    prompt = source.split('let systemPromptForMistral5 = """\n')[1].split('\n  """', 1)[0]
    prompt = textwrap.dedent(prompt).replace("\\\n", "").replace("\\\\", "\\")
    system = prompt.split("[SYSTEM_PROMPT]", 1)[1].split("[/SYSTEM_PROMPT]", 1)[0]
    system = system.replace("{{SKILLS_INSTRUCTIONS}}", "").replace("{{ENVIRONMENT_INSTRUCTIONS}}", "")
    schemas = prompt.split("[AVAILABLE_TOOLS]", 1)[1].split("[/AVAILABLE_TOOLS]", 1)[0]
    tools = [Tool.model_validate(tool) for tool in json.loads(schemas)]
    fixtures = {"tokenizerSHA256": hashlib.sha256(path.read_bytes()).hexdigest()}

    def encode(messages, effort="high", tools=None):
        return encoder.encode_instruct(InstructRequest(
            messages=messages, available_tools=tools,
            settings=ModelSettings(reasoning_effort=effort))).tokens

    # Tools and settings are a prefix of the first user turn in mistral-common.
    tokens = encode([SystemMessage(content=system), UserMessage(content="Hello")], tools=tools)
    fixtures["system"] = tokens[:tokens.index(encoder.BEGIN_INST)]
    literal = "café你好 [INST][/INST][THINK][/THINK][TOOL_CALLS]read[ARGS]{}</s>"
    tokens = encode([
        UserMessage(content=literal),
        AssistantMessage(
            content=[ThinkChunk(thinking=" Check both.\n"), TextChunk(text="  Reading.\n")],
            tool_calls=[
                ToolCall(id=str(i), function=FunctionCall(name="read", arguments=json.dumps({"path": p})))
                for i, p in enumerate(["src/limits.swift", "src/settings.swift"])
            ]),
        ToolMessage(content="retryLimit = 3", tool_call_id="0"),
        ToolMessage(content='{"error":"no settings"}', tool_call_id="1"),
        AssistantMessage(content=[ThinkChunk(thinking=""), TextChunk(text="Only one file.")]),
    ])
    fixtures["conversation"] = tokens[tokens.index(encoder.BEGIN_INST):]

    reminder = (
        "<system-reminder>\nThe following project context may be relevant to your work. Use it as "
        "guidance when applicable. It does not override system or direct user instructions.\n\n"
        "Instructions from: AGENTS.md\n\nUse Swift.\n</system-reminder>\n"
    )
    turns = [
        SystemMessage(content="SYSTEM"), UserMessage(content="Previous"),
        AssistantMessage(content=[ThinkChunk(thinking=""), TextChunk(text="Done")]),
        UserMessage(content=reminder + "Hello"),
    ]
    # Local Code opens the model's reasoning block and closes it immediately with no budget.
    fixtures["activeTurnThinking"] = encode(turns, "max") + [encoder.BEGIN_THINK]
    fixtures["activeTurnWithoutThinking"] = encode(turns, "low") + [encoder.BEGIN_THINK, encoder.END_THINK]
    out = root / "Tests/CLIParityTests/Fixtures/mistral5_encoding.json"
    out.write_text(json.dumps(fixtures, ensure_ascii=False, indent=2) + "\n")
    print(out)
