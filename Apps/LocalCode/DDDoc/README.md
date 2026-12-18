# Local Code Design Decision Documents

`DDDoc` records major Local Code design decisions, their rationale, the
implemented contract, and the invariants future changes preserve.

| Document | Status | Decision |
| --- | --- | --- |
| [CodeAgent Scheduling](CodeAgentScheduling.md) | Implemented | Cooperatively pause, resume, and hibernate local CodeAgents while one model-specific scheduler prioritizes the foreground thread and preserves bounded background work. |
| [Context Compaction](ContextCompaction.md) | Implemented | Keep model continuation within a useful context budget through model-family-specific deterministic reduction and semantic checkpoints; currently documents the Qwen 3.5 family. |
| [Project History Persistence](ProjectHistoryPersistence.md) | Implemented | Store each project's thread history and adjacent pending prompts in a project-local Dflat/SQLite database. |
| [Memory](ProjectMemory.md) | First local draft | Keep USER.md and MEMORY.md in each project's .localc directory, with frozen prompt inclusion and review using temporary ask to restore the existing KV prefix while displaying Reviewing Memory feedback. |
| [Memory Prompt Study](MemoryPromptStudy.md) | Source study; integrated prompts | Compare DS4/DSH, Qwen, Hermes, and OpenCode memory behavior, with the implemented combined-context and temporary-review wording and source rationale. |
| [MCP Integration Hand-off](MCPIntegrationHandoff.md) | Source investigation; proposed integration | Record MCP fundamentals, Pi's landed direct/deferred implementation, Local Code integration points, schema/cache experiments, and a phased integration and validation plan. |
| [MCP Integration Harness](../Tests/MCPIntegrationHarness/README.md) | Proposed harness; live auth discovery checked | Define real GitHub/Linear fixtures, JSON configuration, same-session runtime toggles, auth and model test stages, and setup requirements. |
| [Browser Use Handoff](BrowserUseHandoff.md) | Proposed investigation; Liu Liu is not fully onboard | Record browser and computer-use implementation evidence, open architecture decisions, Local Code integration points, executable experiments, and MVP acceptance criteria. |
| [Bash Inline Image Support Handoff](BashImageSupportHandoff.md) | Handoff; bash transport landed | Record the proposed OSC 1337 PNG transport checklist, the landed bash image path, and browser screenshot/snapshot integration. |
| [Serve](Serve.md) | Prototype | Serve a local model to other apps on the Mac through a Responses API on 127.0.0.1, running each request as a `CodeAgent` turn so it shares the generation queue with the chat. |
| [Local Code Computer](LocalCodeComputer.md) | Computer's side implemented; Local Code's side not built | Run Bash on the user's Mac through a separately downloaded menu-bar companion that runs zsh under Seatbelt and asks for approval only when a command needs more than the default sandbox. |
| [Routed Expert Gain Correction (lgain)](RoutedExpertGainCorrection.md) | Implemented (offline checkpoint pass) | Correct the low-bit shrinkage of routed experts with one gate/up gain and one down gain per MoE layer, fitted per stage against an FP32 reference on calibration rows and baked into a verified `_lgain` copy of the checkpoint's row scales. |
