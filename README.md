# Local Code

Local Code is a private AI agent for Mac, iPad and iPhone, written mostly in Swift. It puts three things in one app: an LLM inference engine for Apple Silicon, a coding harness tuned to each model, and an agent runtime with Python, Node.js, a shell and other familiar tools built in. With these, the agent can work through whole tasks on files you choose, such as analyzing data, charting it, writing documents and slide decks, or building software.

With an on-device quasi-frontier model, such as DeepSeek 4.1 Flash 1214, inference runs on your device and works offline. You can also pick a cloud model from Anthropic, OpenAI, OpenRouter or an OpenAI-compatible server. When you do, your prompts, file contents and tool output go to that provider. Either way, the agent's tools run inside the app's sandbox and can reach only the folders you allow.

Download Local Code from [getlocalcode.app](https://getlocalcode.app).

This repository contains the source code of the app and its command-line tools, along with the libraries and vendored dependencies they are built from.

## An Agent That Does Real Work

An agent that does real work needs more than an inference engine, a harness and a model. It also needs what people expect from well-made software:

- **Durable tasks and threads:** tasks and chat threads are saved, so you can close the app and pick them up later.
- **Resumable generation:** an interrupted reply, reasoning included, continues where it stopped instead of starting over.
- **Steering:** you can send a message at any time, even while the agent is working, to change its course.
- **Long-term context cache:** the model's context is saved to disk, including images and the recurrent state that some models keep, so a long conversation isn't read again from the start.

The engine and the model still matter, and the rest of this section covers them: the models, the sandbox the agent works in, and how fast and how accurately the models run.

### Models

Local Code downloads its own quantized checkpoints of each model:

| Model | Quantizations | Input | Download size | Draft model |
| --- | --- | --- | --- | --- |
| [DeepSeek 4.1 Flash 1214](#deepseek-41-flash-1214) | 2-bit S, 4-bit S | Text and images | 373 GB, 490 GB | DSpark, 7.1 GB |
| DeepSeek 4 Flash 0731 | 2-bit S | Text | 89.4 GB | — |
| GLM 5.3 Flash | 4-bit S | Text and images | 157 GB | DFlash2, 1.1 GB |
| Inkling 2 Small | 2-bit S | Text and images | 191 GB | DSpark, 1.5 GB |
| Inkling 2 Mini | 2-bit S, 4-bit S | Text and images | 10.2 GB, 16.6 GB | DSpark, 0.4 GB |
| [Qwen 4 35B A3B](#qwen-4-35b-a3b) | 2-bit S, 4-bit S | Text and images | 35.6 GB, 41.5 GB | — |

The DeepSeek 4.1 Flash 1214 sizes include a 203 GB engram file, which both of its quantizations share. The Qwen 4 sizes include a shared 21.1 GB n-gram table. A draft model downloads along with its model, and the download size leaves it out. It makes decoding faster (see [Performance on Macs](#performance-on-macs)), but the model also runs without it.

The DeepSeek models, GLM 5.3 Flash and Inkling 2 Small are mixtures of experts, and they are larger than the memory of most Macs. For example, the DeepSeek 4.1 Flash 1214 (2-bit S) checkpoint is about 170 GB. Local Code keeps as many of the most used experts in memory as there is room for, and streams the rest from disk. It also leaves room for the other apps you run. The experts kept in memory never take more than the Mac's memory minus 32 GB, or more than about three quarters of the memory that is free when the model loads. So these models run on Macs with less memory than the checkpoint, run faster the more memory there is, and leave the rest of the Mac usable.

Inkling 2 Mini is a mixture of experts too, small enough to stay in memory on devices with 32 GB or more. With less memory, such as on an iPhone or an iPad, it keeps between 2.3 and 6 GB of its experts in memory, depending on the device, and streams the rest.

During setup, Local Code suggests a model based on the device's memory:

- under 32 GB: Inkling 2 Mini (2-bit S)
- 32 GB and up: Inkling 2 Mini (4-bit S)
- 64 GB and up: DeepSeek 4 Flash 0731
- 96 GB and up: DeepSeek 4.1 Flash 1214 (2-bit S)

Setup also lists the two DeepSeek models, Inkling 2 Mini, Qwen 4 35B A3B and Inkling 2 Small on every device. For both Inkling 2 Mini and Qwen 4, setup offers 2-bit S below 32 GB and 4-bit S from 32 GB. You can switch to any model later.

### The In-App Sandbox

Local Code doesn't run the agent's commands as separate programs on your computer. The shell, the language runtimes and the command-line tools are compiled into the app and run in its own process, inside Apple's App Sandbox. On a Mac, the Hardened Runtime also protects the app's code. The agent has no full-disk access, and it can't launch other programs on your computer, so it can't run native programs that aren't built into the app.

Each project is a folder inside a workspace that you choose. The agent starts in the project folder and can read and write anywhere in the workspace, plus the app's temporary folder. Packages and caches that the agent installs for a project stay in that project's folder. Commands that use the network, such as web search, `curl` and `ssh`, connect out when the agent runs them.

The sandbox includes:

- **Shell:** OSH from [Oils](https://oils.pub), with common Unix commands such as `grep`, `sed`, `awk`, `find`, `diff`, `rg`, `jq`, `zip`, `curl`, `git` and `ssh`.
- **Python 3.14:** NumPy, pandas, Matplotlib, Pillow, lxml, openpyxl, python-docx, python-pptx and pypdf, and `pip` for more.
- **Node.js 24:** `npm` and `npx`.
- **Lean 4 and Z3:** to check proofs and solve constraint problems. Lean can also install Mathlib.
- **Documents and media:** LibreOffice, through the `office` command, to convert and render Word, Excel, PowerPoint and PDF files. Also FFmpeg, plus `html2video` and `hyperframes` to make videos from HTML.
- **Web:** web search, and a WebKit browser that the agent can drive to test pages or to use sites that need JavaScript or a sign-in.
- **Images and video:** the Draw Things CLI, to generate images and videos.
- **Personal data:** `calendar` to read and edit events, and `photos` to find, import, edit and organize photos and videos. On a Mac, `notes`, `mail` and `imessage` also read Notes, Mail and Messages, but they can't change or send anything. Each command works only after you grant access.

Built-in skills show the agent how to use these tools for common work:

| Skill | Use |
| --- | --- |
| [`office`](Apps/LocalCode/Resources/Skills/office) | Create, read, edit and check Word, PowerPoint and Excel files and CSV or TSV tables, and export them to PDF or images |
| [`answers-charts`](Apps/LocalCode/Resources/Skills/answers-charts) | Draw data charts with Python and Matplotlib, shown inline in the answer |
| [`hyperframes`](Apps/LocalCode/Resources/Skills/hyperframes) | Make motion graphics and timed HTML compositions, such as animated text, captions and slideshows, and render them to video |
| [`use-draw-things-cli`](Apps/LocalCode/Resources/Skills/use-draw-things-cli) | Generate and edit images, and create videos, with the Draw Things CLI |
| [`use-web-browse-cli`](Apps/LocalCode/Resources/Skills/use-web-browse-cli) | Drive the WebKit browser to test pages, or to use sites that need JavaScript or a sign-in |
| [`deploy-static-site-with-wrangler`](Apps/LocalCode/Resources/Skills/deploy-static-site-with-wrangler) | Publish a folder of static web files to a temporary public URL with Cloudflare Wrangler |
| [`use-mcp-with-mcporter`](Apps/LocalCode/Resources/Skills/use-mcp-with-mcporter) | Connect to Model Context Protocol servers and call their tools through MCPorter |
| [`check_lean-and-lean-tools`](Apps/LocalCode/Resources/Skills/check_lean-and-lean-tools) | Prove non-obvious claims about code, such as ones about recursive functions or data structures, with Lean |
| [`skill-creator`](Apps/LocalCode/Resources/Skills/skill-creator) | Create, import, update and validate skills |
| [`introduce-local-code`](Apps/LocalCode/Resources/Skills/introduce-local-code) | Explain what Local Code is and what the agent can do |

You can add your own skills to a project's `.agents/skills` folder.

### Performance on Macs

The DeepSeek 4.1 Flash speed measurements below use 1017. The [benchmark scores and quantization results](#deepseek-41-flash-1214) use 1214.

Speeds are in tokens per second, given as prefill / decode. Each column starts with that much context already in use. On top of it, Local Code prefills one more full chunk, and separately decodes 128 tokens. A chunk is the most Local Code prefills at once on that Mac: 4,096 tokens on the M5 Max, and 8,192 on the M5 Ultra.

**M5 Max, 128 GB**

| Model | 8K already in context | 16K already in context | 32K already in context | 128K already in context |
| --- | --- | --- | --- | --- |
| DeepSeek 4 Flash 0731 (2-bit S) | 1,361 / 42.3 | 1,316 / 41.7 | 1,237 / 40.9 | 924 / 36.7 |
| DeepSeek 4.1 Flash 1017 (2-bit S) | 417 / 24.1 | 416 / 21.5 | 418 / 22.4 | 424 / 22.4 |
| Inkling 2 Small (2-bit S) | 278 / 15.4 | 282 / 15.4 | 273 / 13.4 | 277 / 14.9 |
| Inkling 2 Mini (2-bit S) | 3,240 / 77.0 | 3,057 / 73.8 | 2,783 / 68.2 | 1,679 / 47.7 |

On the M5 Max, the DeepSeek 4.1 Flash 1017 readings set Weights Streaming to 56 GiB (`--weights-streaming 56` in the CLI), and Inkling 2 Small streams at 72 GiB, the tier Local Code picks with 128 GB. DeepSeek 4 Flash 0731 and Inkling 2 Mini keep all of their weights in memory.

**M5 Ultra, 256 GB**

| Model | 8K already in context | 16K already in context | 32K already in context | 128K already in context |
| --- | --- | --- | --- | --- |
| DeepSeek 4 Flash 0731 (2-bit S) | 3,384 / 56.2 | 3,265 / 55.9 | 3,039 / 54.7 | 2,087 / 50.4 |
| DeepSeek 4.1 Flash 1017 (2-bit S) | 4,600 / 58.9 | 4,507 / 58.6 | 4,431 / 57.9 | 3,840 / 56.1 |
| GLM 5.3 Flash (4-bit S) | 2,687 / 56.1 | 2,654 / 56.0 | 2,619 / 55.7 | 2,332 / 54.5 |
| Inkling 2 Small (2-bit S) | 2,892 / 54.7 | 2,746 / 53.8 | 2,509 / 52.0 | 1,616 / 44.5 |
| Inkling 2 Mini (2-bit S) | 5,892 / 83.2 | 5,543 / 80.9 | 5,103 / 76.8 | 3,205 / 61.5 |
| Inkling 2 Mini (4-bit S) | 5,630 / 84.3 | 5,333 / 81.9 | 4,904 / 77.9 | 3,106 / 62.3 |

On the M5 Ultra, the DeepSeek, GLM and Inkling readings are a second pass in the same session, without the 20-second cool-down before each prefill. For DeepSeek 4.1 Flash 1017, its engram entries are also already in memory.

These readings decode without a draft model. DeepSeek 4.1 Flash 1017, GLM 5.3 Flash and the Inkling 2 models also come with one: DSpark for DeepSeek and Inkling, and DFlash2 for GLM. The draft model guesses the next few tokens, and the model checks all of them in one pass. How many guesses it keeps depends on the text, so each reading below is the average over eight tasks: explaining the code read so far, rewriting one of its functions, writing a Python module with tests, refactoring a Swift function, writing JSON, solving a word problem, writing an essay and translating an email. Each task decodes its reply, thinking included, for up to 4,096 tokens, and the context is prefilled in the same session, so the draft model has seen all of it.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/decode-draft-model-dark.svg">
  <img alt="Decode speed on an M5 Ultra with 32K tokens already in context, without and with the draft model, for DeepSeek 4.1 Flash 1017, GLM 5.3 Flash and the Inkling 2 models. The data is in the table below the chart." src=".github/images/decode-draft-model-light.svg">
</picture>

**M5 Ultra, 256 GB, decode without → with the draft model**

| Model | 8K already in context | 16K already in context | 32K already in context | 128K already in context |
| --- | --- | --- | --- | --- |
| DeepSeek 4.1 Flash 1017 (2-bit S) | 55.4 → 73.2 | 54.9 → 74.5 | 54.7 → 76.4 | 53.3 → 73.1 |
| GLM 5.3 Flash (4-bit S) | 55.6 → 73.8 | 55.6 → 75.3 | 54.7 → 73.8 | 53.8 → 72.4 |
| Inkling 2 Small (2-bit S) | 54.5 → 66.4 | 53.6 → 67.1 | 51.8 → 66.5 | 44.3 → 58.1 |
| Inkling 2 Mini (2-bit S) | 82.7 → 106.6 | 80.3 → 109.6 | 76.4 → 105.4 | 61.2 → 93.2 |
| Inkling 2 Mini (4-bit S) | 84.4 → 101.3 | 82.0 → 103.2 | 77.9 → 102.4 | 62.2 → 91.8 |

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/decode-draft-model-m5-max-dark.svg">
  <img alt="Decode speed on an M5 Max with 32K tokens already in context, without and with the draft model, for DeepSeek 4.1 Flash 1017, Inkling 2 Small and Inkling 2 Mini (2-bit S). The data is in the table below the chart." src=".github/images/decode-draft-model-m5-max-light.svg">
</picture>

**M5 Max, 128 GB, decode without → with the draft model**

| Model | 8K already in context | 16K already in context | 32K already in context | 128K already in context |
| --- | --- | --- | --- | --- |
| DeepSeek 4.1 Flash 1017 (2-bit S) | 22.1 → 24.6 | 22.3 → 24.3 | 22.6 → 24.8 | 21.6 → 23.2 |
| Inkling 2 Small (2-bit S) | 18.7 → 17.4 | 18.5 → 18.3 | 17.9 → 16.7 | 15.7 → 14.6 |
| Inkling 2 Mini (2-bit S) | 70.4 → 80.5 | 69.1 → 80.6 | 57.8 → 65.1 | 44.6 → 53.0 |

Both speeds in each cell come from the same kind of run, so the first can differ a little from the decode readings above. On the M5 Max, the GPU rests 20 seconds before each prefill chunk and each task, as it does before each reading above. DeepSeek 4.1 Flash 1017 and Inkling 2 Small stream their weights there, and gain less from the draft model: Inkling 2 Small decodes a little slower with it.

How much the draft model helps depends on what it decodes, so these tables show what the replies with the draft model hold: each token by the kind of text it is part of, as a share of each model's tokens over all four context lengths (440,432 tokens in all on the M5 Ultra, and 244,300 on the M5 Max). The two Macs' replies differ, so their shares do too. About four in five tokens are thinking, mostly prose and lists, which are harder to guess than code.

**M5 Ultra, 256 GB, what the replies with the draft model hold, share of tokens**

| Kind of token | DeepSeek 4.1 Flash 1017 (2-bit S) | GLM 5.3 Flash (4-bit S) | Inkling 2 Small (2-bit S) | Inkling 2 Mini (2-bit S) | Inkling 2 Mini (4-bit S) | All five |
| --- | --- | --- | --- | --- | --- | --- |
| Thinking, prose | 42.4% | 19.9% | 44.2% | 40.0% | 45.0% | 38.8% |
| Thinking, list items | 18.3% | 28.1% | 15.2% | 15.1% | 11.9% | 17.4% |
| Thinking, French | 1.4% | 5.5% | 1.6% | 1.7% | 0.8% | 2.1% |
| Thinking, inline code | 10.4% | 12.4% | 5.3% | 5.7% | 5.7% | 7.7% |
| Thinking, Python | 9.7% | 9.0% | 7.9% | 8.2% | 9.6% | 8.9% |
| Thinking, Swift | 1.4% | 1.1% | 1.4% | 1.1% | 1.1% | 1.2% |
| Thinking, other code | 0.2% | 0.1% | 0.5% | 0.2% | 1.2% | 0.5% |
| Thinking, math | 2.8% | 3.7% | 4.0% | 3.9% | 4.9% | 3.9% |
| **Thinking, all** | **86.6%** | **79.8%** | **80.0%** | **76.1%** | **80.0%** | **80.4%** |
| Answer, prose | 3.6% | 7.8% | 7.1% | 10.5% | 7.5% | 7.4% |
| Answer, list items | 0.6% | 1.5% | 3.1% | 1.4% | 1.8% | 1.7% |
| Answer, French | 0.7% | 0.7% | 0.6% | 0.6% | 0.5% | 0.6% |
| Answer, inline code | 0.6% | 0.7% | 2.6% | 1.7% | 2.3% | 1.6% |
| Answer, Python | 3.9% | 2.7% | 3.5% | 6.9% | 4.8% | 4.4% |
| Answer, Swift | 0.6% | 0.6% | 0.7% | 0.6% | 0.6% | 0.6% |
| Answer, JSON | 1.1% | 4.5% | 0.0% | 0.0% | 0.0% | 1.0% |
| Answer, math | 2.3% | 1.6% | 2.2% | 2.3% | 2.3% | 2.2% |
| Answer, tables | 0.0% | 0.0% | 0.1% | 0.0% | 0.0% | 0.0% |
| **Answer, all** | **13.4%** | **20.2%** | **20.0%** | **23.9%** | **20.0%** | **19.6%** |

**M5 Max, 128 GB, what the replies with the draft model hold, share of tokens**

| Kind of token | DeepSeek 4.1 Flash 1017 (2-bit S) | Inkling 2 Small (2-bit S) | Inkling 2 Mini (2-bit S) | All three |
| --- | --- | --- | --- | --- |
| Thinking, prose | 31.6% | 43.6% | 45.8% | 41.0% |
| Thinking, list items | 11.4% | 23.3% | 9.0% | 14.8% |
| Thinking, French | 1.6% | 1.3% | 1.0% | 1.3% |
| Thinking, inline code | 4.2% | 7.0% | 4.8% | 5.4% |
| Thinking, Python | 10.4% | 6.0% | 8.1% | 8.0% |
| Thinking, Swift | 0.9% | 2.0% | 1.1% | 1.4% |
| Thinking, shell | 0.9% | 0.0% | 0.0% | 0.3% |
| Thinking, other code | 0.0% | 0.1% | 0.1% | 0.1% |
| Thinking, math | 2.1% | 3.7% | 4.9% | 3.7% |
| **Thinking, all** | **63.0%** | **87.0%** | **74.7%** | **75.9%** |
| Answer, prose | 12.2% | 3.7% | 13.7% | 9.7% |
| Answer, list items | 2.6% | 0.9% | 1.9% | 1.7% |
| Answer, French | 0.9% | 0.6% | 0.6% | 0.7% |
| Answer, inline code | 4.2% | 0.8% | 1.7% | 2.1% |
| Answer, Python | 6.8% | 4.0% | 4.0% | 4.8% |
| Answer, Swift | 0.8% | 0.7% | 0.7% | 0.7% |
| Answer, other code | 0.1% | 0.0% | 0.0% | 0.0% |
| Answer, JSON | 5.5% | 0.0% | 0.0% | 1.5% |
| Answer, math | 2.3% | 2.2% | 2.6% | 2.4% |
| Answer, tables | 1.6% | 0.0% | 0.0% | 0.4% |
| **Answer, all** | **37.0%** | **13.0%** | **25.3%** | **24.1%** |

Prose is sentences and paragraphs, and list items are bulleted or numbered lines. Inline code is names and short snippets in backticks inside sentences. Python, Swift, shell, other code and JSON are code blocks and lines of code, and math is equations and arithmetic. French is the translation, and the drafts of it while thinking. Each reply is split into tokens with its model's tokenizer, and each token counts once, as the kind of text most of its characters are part of. In the JSON task, Inkling 2 Small and Inkling 2 Mini (2-bit S) on both Macs, and Inkling 2 Mini (4-bit S), spent all 4,096 tokens thinking, so their replies hold no JSON.

<details>
<summary>Per task</summary>

Decode speeds in tokens per second, without → with the draft model, at 32K already in context.

**M5 Ultra, 256 GB**

| Model | Explain code | Rewrite a function | Write a module | Refactor Swift | JSON | Word problem | Essay | Translation |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| DeepSeek 4.1 Flash 1017 (2-bit S) | 55 → 75 | 56 → 87 | 55 → 89 | 55 → 82 | 54 → 86 | 55 → 90 | 54 → 59 | 56 → 76 |
| GLM 5.3 Flash (4-bit S) | 54 → 71 | 54 → 76 | 55 → 77 | 56 → 79 | 54 → 99 | 56 → 89 | 54 → 57 | 56 → 93 |
| Inkling 2 Small (2-bit S) | 52 → 69 | 52 → 71 | 52 → 82 | 52 → 72 | 52 → 63 | 52 → 82 | 52 → 52 | 52 → 63 |
| Inkling 2 Mini (2-bit S) | 76 → 111 | 76 → 114 | 76 → 126 | 77 → 97 | 76 → 106 | 77 → 102 | 76 → 90 | 77 → 85 |
| Inkling 2 Mini (4-bit S) | 78 → 108 | 78 → 111 | 78 → 136 | 78 → 95 | 78 → 104 | 78 → 98 | 78 → 79 | 78 → 87 |

**M5 Max, 128 GB**

| Model | Explain code | Rewrite a function | Write a module | Refactor Swift | JSON | Word problem | Essay | Translation |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| DeepSeek 4.1 Flash 1017 (2-bit S) | 23 → 23 | 20 → 20 | 22 → 27 | 21 → 22 | 24 → 27 | 28 → 31 | 23 → 23 | 21 → 25 |
| Inkling 2 Small (2-bit S) | 17 → 16 | 17 → 16 | 17 → 16 | 16 → 16 | 18 → 17 | 21 → 19 | 19 → 17 | 18 → 17 |
| Inkling 2 Mini (2-bit S) | 63 → 77 | 61 → 94 | 46 → 85 | 51 → 46 | 63 → 52 | 59 → 59 | 61 → 59 | 61 → 61 |

What each task's replies with the draft model hold, as a share of its tokens, over all of a Mac's models and four context lengths.

**M5 Ultra, 256 GB, five models**

| Kind of token | Explain code | Rewrite a function | Write a module | Refactor Swift | JSON | Word problem | Essay | Translation |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Thinking, prose | 24.9% | 45.9% | 30.1% | 28.0% | 75.6% | 31.5% | 34.3% | 31.3% |
| Thinking, list items | 36.2% | 4.3% | 7.6% | 9.6% | 13.7% | 1.5% | 33.4% | 2.0% |
| Thinking, French | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 51.5% |
| Thinking, inline code | 21.8% | 16.1% | 4.3% | 14.8% | 0.0% | 0.0% | 0.0% | 0.0% |
| Thinking, Python | 2.0% | 20.3% | 34.6% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% |
| Thinking, Swift | 0.0% | 0.0% | 0.0% | 17.3% | 0.0% | 0.0% | 0.0% | 0.0% |
| Thinking, other code | 0.2% | 1.7% | 1.2% | 0.0% | 0.0% | 0.2% | 0.0% | 0.0% |
| Thinking, math | 2.2% | 2.9% | 0.8% | 0.4% | 1.2% | 31.3% | 1.4% | 0.1% |
| **Thinking, all** | **87.4%** | **91.2%** | **78.6%** | **70.2%** | **90.5%** | **64.5%** | **69.2%** | **84.9%** |
| Answer, prose | 2.1% | 0.5% | 0.8% | 5.4% | 2.8% | 7.3% | 30.8% | 0.0% |
| Answer, list items | 4.6% | 0.4% | 0.3% | 8.8% | 0.0% | 1.3% | 0.0% | 0.0% |
| Answer, French | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 14.9% |
| Answer, inline code | 5.7% | 0.5% | 0.3% | 6.7% | 0.0% | 0.1% | 0.0% | 0.2% |
| Answer, Python | 0.0% | 7.4% | 20.1% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% |
| Answer, Swift | 0.0% | 0.0% | 0.0% | 8.9% | 0.0% | 0.0% | 0.0% | 0.0% |
| Answer, JSON | 0.0% | 0.0% | 0.0% | 0.0% | 6.7% | 0.0% | 0.0% | 0.0% |
| Answer, math | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 26.8% | 0.0% | 0.0% |
| Answer, tables | 0.2% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% |
| **Answer, all** | **12.6%** | **8.8%** | **21.4%** | **29.8%** | **9.5%** | **35.5%** | **30.8%** | **15.1%** |

**M5 Max, 128 GB, three models**

| Kind of token | Explain code | Rewrite a function | Write a module | Refactor Swift | JSON | Word problem | Essay | Translation |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Thinking, prose | 26.3% | 56.8% | 29.1% | 24.6% | 75.6% | 32.2% | 34.9% | 36.6% |
| Thinking, list items | 28.1% | 3.7% | 6.5% | 8.2% | 15.1% | 0.0% | 28.5% | 0.0% |
| Thinking, French | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 41.6% |
| Thinking, inline code | 16.3% | 11.1% | 3.0% | 15.0% | 0.0% | 0.0% | 0.0% | 0.0% |
| Thinking, Python | 0.2% | 14.3% | 34.9% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% |
| Thinking, Swift | 0.0% | 0.0% | 0.0% | 17.7% | 0.0% | 0.0% | 0.0% | 0.0% |
| Thinking, shell | 0.0% | 0.0% | 1.4% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% |
| Thinking, other code | 0.0% | 0.4% | 0.0% | 0.3% | 0.0% | 0.0% | 0.0% | 0.0% |
| Thinking, math | 1.5% | 6.0% | 0.5% | 1.1% | 0.7% | 29.7% | 1.6% | 0.0% |
| **Thinking, all** | **72.4%** | **92.3%** | **75.4%** | **66.9%** | **91.4%** | **61.9%** | **65.0%** | **78.3%** |
| Answer, prose | 7.6% | 0.1% | 2.7% | 8.9% | 0.0% | 6.3% | 35.0% | 0.0% |
| Answer, list items | 7.1% | 0.0% | 0.1% | 7.3% | 0.0% | 0.5% | 0.0% | 0.0% |
| Answer, French | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 21.7% |
| Answer, inline code | 9.3% | 0.0% | 0.2% | 7.4% | 0.0% | 0.0% | 0.0% | 0.0% |
| Answer, Python | 0.5% | 7.6% | 21.3% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% |
| Answer, Swift | 0.0% | 0.0% | 0.0% | 9.5% | 0.0% | 0.0% | 0.0% | 0.0% |
| Answer, other code | 0.1% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% |
| Answer, JSON | 0.0% | 0.0% | 0.0% | 0.0% | 8.6% | 0.0% | 0.0% | 0.0% |
| Answer, math | 0.0% | 0.0% | 0.2% | 0.0% | 0.0% | 31.3% | 0.0% | 0.0% |
| Answer, tables | 2.9% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% | 0.0% |
| **Answer, all** | **27.6%** | **7.7%** | **24.6%** | **33.1%** | **8.6%** | **38.1%** | **35.0%** | **21.7%** |

</details>

This chart compares DeepSeek 4.1 Flash 1017 prefill speed on the same M5 Ultra in Local Code, in MLX-Serve v26.10.3 with the iQ-MLX 3.0bpw checkpoint, and in oMLX 0.7.2 with the oQ2.5e checkpoint. Each reading times only the prefill of an 8,192-token chunk on top of the given amount of context. The Local Code readings come from the same runs as the table above, and the MLX-Serve and oMLX readings, both with CED on, are medians of three runs. The label above each Local Code point is how much faster it is than the faster of MLX-Serve and oMLX at that context length.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/prefill-vs-mlx-dark.svg">
  <img alt="DeepSeek 4.1 Flash 1017 prefill speed on an M5 Ultra, for Local Code, MLX-Serve v26.10.3 and oMLX 0.7.2. The data is in the table below the chart." src=".github/images/prefill-vs-mlx-light.svg">
</picture>

<details>
<summary>Data</summary>

Speeds are in tokens per second.

| Context in use | Local Code (2-bit S) | MLX-Serve v26.10.3 (iQ-MLX 3.0bpw) | oMLX 0.7.2 (oQ2.5e) |
| --- | --- | --- | --- |
| 0 | 4,547 | 1,945 | 1,529 |
| 8K | 4,600 | 1,900 | 1,653 |
| 16K | 4,507 | 1,706 | 1,615 |
| 32K | 4,431 | 1,217 | 1,558 |
| 128K | 3,840 | 1,087 | 1,335 |

</details>

To measure your own Mac, open Model Speed in the app, or run the same measurements, at context lengths up to the model's limit, with the CLI:

```bash
bazel run -c opt //Apps/LocalCode:LocalCodeCLI -- speedometer \
  --model qwen_4_35b_a3b_i4x.ckpt --result-json /path/to/speed.json
```

### DeepSeek 4.1 Flash 1214

#### Benchmarks

Both checkpoints solved all 30 AIME 2026 problems and all 12 MathArena Apex problems. On GPQA Diamond, 4-bit S answered one more question correctly than 2-bit S.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/benchmarks-deepseek-41-flash-1214-dark.svg">
  <img alt="Accuracy and mean reasoning tokens per attempt for DeepSeek 4.1 Flash 1214 on AIME 2026, MathArena Apex and GPQA Diamond. Both tables follow." src=".github/images/benchmarks-deepseek-41-flash-1214-light.svg">
</picture>

| Benchmark | 2-bit S | 4-bit S |
| --- | ---: | ---: |
| AIME 2026 | 30/30 (100%) | 30/30 (100%) |
| MathArena Apex | 12/12 (100%) | 12/12 (100%) |
| GPQA Diamond | 185/198 (93.4%) | 186/198 (93.9%) |

We ran each question once per checkpoint with DSpark and maximum reasoning effort. Both runs used the same seed for each question (42 plus its zero-based index), with limits of 262,144 reasoning tokens and 4,096 answer tokens. The 2-bit S checkpoint ran in memory. The 4-bit S checkpoint streamed expert weights from disk.

**Average reasoning tokens per attempt**

Across all 240 questions, 4-bit S used **11.5% fewer reasoning tokens** than 2-bit S (2,515,748 vs. 2,841,464).

| Benchmark | 2-bit S | 4-bit S |
| --- | ---: | ---: |
| AIME 2026 | 7,411 | 6,467 |
| MathArena Apex | 47,650 | 38,964 |
| GPQA Diamond | 10,340 | 9,364 |

#### Quantization Quality

Compared with 2-bit S, **4-bit S** reduced KL divergence by 96% on Wiki10k and 91% on conversation traces. Top-1 agreement rose from 86.90% to 97.04% on Wiki10k and from 94.54% to 98.43% on conversation traces.

KL divergence (KLD) measures how much the checkpoint’s next-token probabilities differ from the original model’s. Lower is closer. Top-1 agreement measures how often the two models pick the same most likely next token.

The charts show text weights in decimal GB, excluding the Engram table, vision weights and draft models. Lines connect checkpoints from the same maker.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/kld-deepseek-41-flash-1214-vs-size-dark.svg">
  <img alt="Wiki10k KL divergence on a log scale against text weight size for DeepSeek 4.1 Flash 1214. The table below gives the measurements." src=".github/images/kld-deepseek-41-flash-1214-vs-size-light.svg">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/kld-conversation-traces-deepseek-41-flash-1214-vs-size-dark.svg">
  <img alt="KL divergence on assistant tokens from conversation traces against text weight size for DeepSeek 4.1 Flash 1214. The table below gives the measurements." src=".github/images/kld-conversation-traces-deepseek-41-flash-1214-vs-size-light.svg">
</picture>

<details>
<summary>All eight checkpoints, Frankenstein17k and top-1 charts</summary>

We compared each checkpoint with the original 1214 model’s FP32 predictions, with DSpark off. We averaged KLD in nats over the scored positions, giving each position equal weight.

- **Wiki10k** includes 5,010 positions used for calibration and 4,990 held out.
- **Conversation traces** cover 18,866 assistant tokens from 35 conversations. We scored reasoning, replies, tool calls and assistant template markers. We excluded system and user messages and tool responses.

| Checkpoint | Text weights | Wiki10k KLD | Wiki10k top-1 | Conversation KLD | Conversation top-1 |
| --- | ---: | ---: | ---: | ---: | ---: |
| [Unsloth UD-IQ2_XXS](https://huggingface.co/unsloth/DeepSeek-V4.1-Flash-1214-GGUF/tree/main/UD-IQ2_XXS) | 165.3 GB | 0.172965 | 84.94% | 0.029362 | 94.07% |
| **Local Code 2-bit S** | 169.4 GB | 0.125529 | 86.90% | 0.025206 | 94.54% |
| [oMLX oQ2h](https://huggingface.co/Jundot/DeepSeek-V4.1-Flash-1214-oQ2h-mtp) | 181.2 GB | 0.149128 | 86.26% | 0.023555 | 94.54% |
| [Unsloth UD-Q2_K_XL](https://huggingface.co/unsloth/DeepSeek-V4.1-Flash-1214-GGUF/tree/main/UD-Q2_K_XL) | 199.6 GB | 0.101384 | 88.35% | 0.019279 | 95.19% |
| [oMLX oQ2.5h](https://huggingface.co/Jundot/DeepSeek-V4.1-Flash-1214-oQ2.5h-mtp) | 210.1 GB | 0.103821 | 88.43% | 0.015610 | 95.49% |
| [Unsloth UD-Q3_K_XL](https://huggingface.co/unsloth/DeepSeek-V4.1-Flash-1214-GGUF/tree/main/UD-Q3_K_XL) | 282.3 GB | 0.014133 | 95.32% | 0.005396 | 97.53% |
| **Local Code 4-bit S** | 285.8 GB | 0.005414 | 97.04% | 0.002206 | 98.43% |
| [oMLX oQ4e](https://huggingface.co/mlx-community/DeepSeek-V4.1-Flash-1214-oQ4e-mtp) | 300.1 GB | 0.026013 | 93.92% | 0.006167 | 97.34% |

We ran the Local Code checkpoints in the app’s inference engine, Unsloth GGUFs in llama.cpp and oQ checkpoints in oMLX. UD-Q3_K_XL used a 64 GiB Metal cache for experts in layers 18–37. oQ4e cached 262 of 384 routed experts per layer.

We also scored both Local Code checkpoints on 17,000 positions from *Frankenstein*.

| Checkpoint | Frankenstein17k KLD | Frankenstein17k top-1 |
| --- | ---: | ---: |
| Local Code 2-bit S | 0.008519 | 99.58% |
| Local Code 4-bit S | 0.000223 | 99.98% |

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/top1-deepseek-41-flash-1214-vs-size-dark.svg">
  <img alt="Wiki10k top-1 agreement against text weight size for DeepSeek 4.1 Flash 1214. The table above gives the measurements." src=".github/images/top1-deepseek-41-flash-1214-vs-size-light.svg">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/top1-conversation-traces-deepseek-41-flash-1214-vs-size-dark.svg">
  <img alt="Top-1 agreement on assistant tokens from conversation traces against text weight size for DeepSeek 4.1 Flash 1214. The table above gives the measurements." src=".github/images/top1-conversation-traces-deepseek-41-flash-1214-vs-size-light.svg">
</picture>

</details>

<details>
<summary>DeepSeek 4.1 Flash 1017 (deprecated)</summary>

### DeepSeek 4.1 Flash 1017

#### Benchmarks

This chart compares DeepSeek 4.1 Flash 1017 (2-bit S) in Local Code with the scores DeepSeek reported for DeepSeek 4.1 Flash 0910:

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/benchmarks-dark.svg">
  <img alt="Benchmark scores of DeepSeek 4.1 Flash 1017 (2-bit S) in Local Code, and of DeepSeek 4.1 Flash 0910 as DeepSeek reported them. The data is in the table below the chart." src=".github/images/benchmarks-light.svg">
</picture>

| Benchmark | [DeepSeek 4.1 Flash 0910](https://huggingface.co/deepseek-ai/DeepSeek-V4.1-Flash) (as reported) | DeepSeek 4.1 Flash 0910 (2-bit S) | DeepSeek 4.1 Flash 1017 (2-bit S) |
| --- | --- | --- | --- |
| AIME 2026 | — | 30/30 (100%) | 30/30 (100%) |
| MathArena Apex | 65.6% | 7/12 (58.3%) | 10.3/12 (86.1%) |
| GPQA Diamond | 90.9% | 179/198 (90.4%) | 185/198 (93.4%) |

Reported scores are from the model card, at maximum reasoning effort. The 2-bit S MathArena Apex scores average several runs of its 12 problems: two for 0910 and three for 1017.

Average reasoning tokens per attempt:

| Benchmark | DeepSeek 4.1 Flash 0910 (as reported) | DeepSeek 4.1 Flash 0910 (2-bit S) | DeepSeek 4.1 Flash 1017 (2-bit S) |
| --- | --- | --- | --- |
| AIME 2026 | — | 15,710 | 16,909 |
| MathArena Apex | — | 161,725 | 120,657 |
| GPQA Diamond | — | 31,042 | 22,103 |

#### Quantization Quality

KL divergence (KLD) measures how far a quantized model's predictions drift from the original model's. Lower is closer. These charts compare the KLD of DeepSeek 4.1 Flash 1017 quantizations against the size of their weights, on two datasets: Wiki10k, and conversation traces (only assistant tokens).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/kld-vs-size-dark.svg">
  <img alt="KL divergence on Wiki10k against size for DeepSeek 4.1 Flash 1017 quantizations. The data is in the table below the charts." src=".github/images/kld-vs-size-light.svg">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/kld-conversation-traces-vs-size-dark.svg">
  <img alt="KL divergence on conversation traces, only assistant tokens, against size for DeepSeek 4.1 Flash 1017 quantizations. The data is in the table below the charts." src=".github/images/kld-conversation-traces-vs-size-light.svg">
</picture>

Sizes leave out the engram table and the MTP layers. The checkpoints store the engram table at different precisions, and only the MLX checkpoints include MTP layers.

<details>
<summary>Data</summary>

| Checkpoint | Size of weights | KLD, Wiki10k | KLD, conversation traces (only assistant tokens) |
| --- | --- | --- | --- |
| Local Code 2-bit S | 173.0 GB | 0.28516 | 0.050512 |
| Local Code 3-bit S | 209.6 GB | 0.18850 | 0.027868 |
| Unsloth UD-IQ2_XXS | 165.3 GB | 0.23621 | 0.034424 |
| Unsloth UD-Q2_K_XL | 199.6 GB | 0.14755 | 0.021310 |
| MLX-Serve iQ-MLX 3.0bpw | 213.9 GB | 0.20453 | 0.045695 |
| oMLX oQ2.5e | 211.5 GB | 0.26888 | 0.045604 |
| oMLX oQ3e | 248.6 GB | 0.13462 | 0.021685 |

</details>

</details>

### Qwen 4 35B A3B

The 2-bit S results below use the interleaved checkpoint. We calibrated it on 2,120 responses, quantizing each layer and reconstructing its output before moving to the next.

#### Benchmarks

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/benchmarks-qwen4-35b-a3b-dark.svg">
  <img alt="Qwen 4 35B A3B benchmark scores for 2-bit S and 4-bit S. Error bars show 95% confidence intervals for AIME 2026. The scores and intervals are below the chart." src=".github/images/benchmarks-qwen4-35b-a3b-light.svg">
</picture>

| Benchmark | Qwen 4 35B A3B (2-bit S) | Qwen 4 35B A3B (4-bit S) |
| --- | --- | --- |
| AIME 2026 | 230/240 (95.8%) | 231/240 (96.3%) |
| GPQA Diamond | 171/198 (86.4%) | 176/198 (88.9%) |
| LongBench v2, 150-question subset | 108/150 (72.0%) | 110/150 (73.3%) |

Both checkpoints ran at `xhigh` thinking effort with a budget of 262,144 reasoning tokens. We used the same 150 LongBench v2 questions as Inkling 2 Mini.

AIME 2026 scores average eight runs of the same 30 problems. The 95% confidence intervals for accuracy on those problems are 92.47–97.98% for 2-bit S and 93.00–98.27% for 4-bit S.

**Average reasoning tokens per attempt**

| Benchmark | Qwen 4 35B A3B (2-bit S) | Qwen 4 35B A3B (4-bit S) |
| --- | --- | --- |
| AIME 2026 | 17,604 | 17,258 |
| GPQA Diamond | 8,970 | 10,221 |
| LongBench v2, 150-question subset | 2,663 | 2,389 |

The LongBench v2 prompts average 94,468 tokens, and the longest is 242,300.

#### Quantization Quality

Local Code **2-bit S** and Unsloth UD-IQ2_S have nearly identical text weight sizes (13.53 GB and 13.52 GB). On Wiki10k, 2-bit S has 20.1% lower KL divergence and 2.18 percentage points higher top-1 agreement. On conversation traces, KL divergence is 17.5% lower and top-1 agreement is 0.81 percentage points higher.

Top-1 agreement measures how often a checkpoint and the original model pick the same most likely next token. KLD compares their probabilities across all 248,077 tokens. We computed the original BF16 model's predictions in FP32 and scored each checkpoint on the same 45,580 positions. Wiki10k and Frankenstein17k contribute 10,000 and 17,000 positions. The other 18,580 are assistant tokens from 35 conversations, including reasoning, answers and tool calls.

The charts show text weights in decimal GB, excluding vision weights, draft weights and the n-gram table. **The two Local Code runs used different n-gram tables.** We evaluated 2-bit S with the current 21.12 GB FP8 table and 4-bit S with the earlier 40.96 GB FP16 table. Both downloads now use the FP8 table.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/kld-qwen4-35b-a3b-wiki10k-vs-size-dark.svg">
  <img alt="KL divergence on Wiki10k against text weight size for Qwen 4 35B A3B. The table in this section gives all ten measurements." src=".github/images/kld-qwen4-35b-a3b-wiki10k-vs-size-light.svg">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/kld-qwen4-35b-a3b-conversation-traces-vs-size-dark.svg">
  <img alt="KL divergence on assistant tokens in 35 conversations against text weight size for Qwen 4 35B A3B. The table in this section gives all ten measurements." src=".github/images/kld-qwen4-35b-a3b-conversation-traces-vs-size-light.svg">
</picture>

Local Code **4-bit S** uses 5.94 GB more text weights than **2-bit S**. It reduces KL divergence by 40% on Wiki10k and 22% on conversation traces. Top-1 agreement rises from 86.25% to 89.08% on Wiki10k and from 92.12% to 93.12% on conversation traces. Unsloth UD-Q3_K_XL is 0.61 GB smaller than **4-bit S** and has lower KL divergence on all three datasets.

<details>
<summary>All ten checkpoints, Frankenstein17k and top-1 charts</summary>

Each result gives KLD in nats per token (lower is better) followed by top-1 agreement (higher is better). The n-gram sizes are those used for scoring. Local Code ran its own checkpoints, llama.cpp ran the Unsloth GGUFs and oMLX ran the MLX checkpoints.

| Checkpoint | Text weights | N-grams | Wiki10k | Frankenstein17k | Conversation traces |
| --- | --- | --- | --- | --- | --- |
| Unsloth UD-IQ2_XS | 12.46 GB | 11.52 GB | 0.18176 / 82.27% | 0.27645 / 90.40% | 0.08621 / 90.17% |
| oMLX oQ2h v2 | 13.18 GB | 12.80 GB | 0.17528 / 83.78% | 0.30847 / 90.09% | 0.07159 / 91.16% |
| Unsloth UD-IQ2_S | 13.52 GB | 11.52 GB | 0.14912 / 84.07% | 0.22891 / 91.48% | 0.06796 / 91.31% |
| **Local Code 2-bit S** | 13.53 GB | 21.12 GB | 0.11910 / 86.25% | 0.20023 / 92.58% | 0.05603 / 92.12% |
| oMLX oQ3h v2 | 16.77 GB | 12.80 GB | 0.08210 / 88.38% | 0.15299 / 93.63% | 0.04634 / 93.36% |
| Unsloth UD-Q3_K_XL | 18.86 GB | 11.52 GB | 0.05971 / 89.69% | 0.09721 / 94.94% | 0.03344 / 94.02% |
| **Local Code 4-bit S** | 19.47 GB | 40.96 GB | 0.07165 / 89.08% | 0.10837 / 94.65% | 0.04376 / 93.12% |
| oMLX oQ4h v2 | 21.00 GB | 12.80 GB | 0.04640 / 90.95% | 0.09632 / 95.05% | 0.03020 / 94.56% |
| oMLX oQ4e | 21.01 GB | 12.80 GB | 0.06233 / 89.62% | 0.12530 / 94.31% | 0.03740 / 94.10% |
| Unsloth UD-Q4_K_XL | 24.11 GB | 11.52 GB | 0.03747 / 92.17% | 0.07199 / 95.79% | 0.02724 / 94.67% |

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/kld-qwen4-35b-a3b-frankenstein-vs-size-dark.svg">
  <img alt="KL divergence on Frankenstein17k against text weight size for Qwen 4 35B A3B. The table in this section gives all ten measurements." src=".github/images/kld-qwen4-35b-a3b-frankenstein-vs-size-light.svg">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/top1-qwen4-35b-a3b-wiki10k-vs-size-dark.svg">
  <img alt="Top-1 agreement on Wiki10k against text weight size for Qwen 4 35B A3B. The table in this section gives all ten measurements." src=".github/images/top1-qwen4-35b-a3b-wiki10k-vs-size-light.svg">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/top1-qwen4-35b-a3b-frankenstein-vs-size-dark.svg">
  <img alt="Top-1 agreement on Frankenstein17k against text weight size for Qwen 4 35B A3B. The table in this section gives all ten measurements." src=".github/images/top1-qwen4-35b-a3b-frankenstein-vs-size-light.svg">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/top1-qwen4-35b-a3b-conversation-traces-vs-size-dark.svg">
  <img alt="Top-1 agreement on assistant tokens in 35 conversations against text weight size for Qwen 4 35B A3B. The table in this section gives all ten measurements." src=".github/images/top1-qwen4-35b-a3b-conversation-traces-vs-size-light.svg">
</picture>

</details>

<details>
<summary>Qwen 3.8 27B (deprecated)</summary>

### Qwen 3.8 27B

Local Code previously offered this text and image model in 2-bit S (9.6 GB), 4-bit S (21.3 GB) and 8-bit S (29.2 GB).

We measured 4-bit S with the same [Mac speed test](#performance-on-macs). Each cell shows prefill / decode in tokens per second.

| Mac | 8K already in context | 16K already in context | 32K already in context | 128K already in context |
| --- | --- | --- | --- | --- |
| M5 Max, 128 GB | 1,450 / 40.4 | 1,296 / 35.0 | 1,005 / 27.9 | 456 / 13.5 |
| M5 Ultra, 256 GB | 2,689 / 54.5 | 2,247 / 44.0 | 1,988 / 33.2 | 962 / 12.2 |

#### Prefill Speed

Before a model writes its first token, it has to read the whole prompt. For an agent, that means the conversation so far, the files it has opened and the output of its tools. This step is called prefill. Each tool call adds to the context, so in agent work, prefill is often what you wait for.

The chart compares prefill speed in Local Code and in [Splash](https://github.com/incoai/splash), an open-source inference engine for Apple silicon, on an M5 Ultra with 256 GB of memory. Splash runs the model's UD-Q4_K_XL GGUF checkpoint. Each reading prefills an 8,192-token chunk after the given amount of context is already in use. The label above each Local Code point is how much faster it is than the faster of the two Splash settings.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/prefill-vs-splash-dark.svg">
  <img alt="Qwen 3.8 27B prefill speed on an M5 Ultra, for Local Code and for Splash with a BF16 or an Int8 KV cache. The data is in the table below the chart." src=".github/images/prefill-vs-splash-light.svg">
</picture>

<details>
<summary>Data</summary>

Speeds are in tokens per second.

| Context in use | Local Code (4-bit S) | Splash (BF16 KV cache) | Splash (Int8 KV cache) |
| --- | --- | --- | --- |
| 0 | 3,048 | 1,897 | 1,896 |
| 8K | 2,689 | 1,747 | 1,749 |
| 16K | 2,247 | 1,596 | 1,621 |
| 32K | 1,988 | 1,364 | 1,406 |
| 64K | 1,485 | 1,065 | 1,112 |
| 128K | 962 | 710 | 778 |

</details>

Splash decodes faster than Local Code because it drafts tokens with the DFlash2 draft model. This comparison leaves decode out, because it compares how the two engines implement attention.

#### Why Local Code Prefills Faster

As the context grows, the extra prefill time goes to attention. For each new token, attention does two large matrix multiplications against every earlier token:

- **QK:** the new token's query (Q) is multiplied with the key (K) of each earlier token, which scores how relevant that token is.
- **PV:** those scores (P) are used to take a weighted sum of the earlier tokens' values (V).

Both grow with the length of the context, so at 64K or 128K tokens they take a large share of the prefill time.

The GPUs in Apple's M5 chips and later multiply two Int8 matrices faster than they multiply floating-point ones. Local Code converts both Q and K to Int8, so QK runs at that faster rate. It computes PV in floating point.

Splash's default Int8 KV cache also stores K and V in Int8, but it multiplies them with BF16 numbers in both QK and PV. Because one side of each multiplication is BF16, Splash can't use the faster Int8 × Int8 path. The Int8 cache saves memory, and makes long-context prefill only a little faster, by 10% at 128K. Local Code is still 24% faster there.

#### Accuracy

The faster attention doesn't cost accuracy on long inputs. On a 150-question subset of LongBench v2, Local Code's 4-bit S checkpoint scores within one question of Splash, with either KV cache:

| Engine | LongBench v2 (150-question subset) |
| --- | --- |
| Local Code, 4-bit S | 106/150 (70.7%) |
| Splash, BF16 KV cache | 107/150 (71.3%) |
| Splash, Int8 KV cache | 107/150 (71.3%) |

On the same subset, Inkling 2 Mini scored 111/150 (2-bit S) and 115/150 (4-bit S). Its model card reports 66.9% for Inkling 2 Mini and 52.3% for Qwen 3.8 27B on all 503 questions.

</details>

### Inkling 2 Mini

Inkling 2 Mini is the model Local Code suggests for devices with less than 64 GB of memory: 2-bit S under 32 GB, including iPhones and iPads, and 4-bit S from 32 GB.

#### Benchmarks

| Benchmark | [Inkling 2 Mini](https://huggingface.co/thinkingmachines/Inkling-2-Mini) (as reported) | Inkling 2 Mini (2-bit S) | Inkling 2 Mini (4-bit S) |
| --- | --- | --- | --- |
| GPQA Diamond | 86.6% | 175/198 (88.4%) | 175/198 (88.4%) |
| LongBench v2, 150-question subset | — | 111/150 (74.0%) | 115/150 (76.7%) |

Both checkpoints ran at thinking effort 0.99, with a budget of 262,144 thinking tokens and the DSpark draft model. Answers that pick no letter count as wrong, on LongBench v2 five for 2-bit S and two for 4-bit S.

The LongBench v2 subset is easier than the full set of 503 questions, on which the model card reports 66.9% for Inkling 2 Mini. Compare the subset scores only with other runs on the same 150 questions.

Average reasoning tokens per attempt:

| Benchmark | Inkling 2 Mini (2-bit S) | Inkling 2 Mini (4-bit S) |
| --- | --- | --- |
| GPQA Diamond | 23,493 | 21,757 |
| LongBench v2, 150-question subset | 9,280 | 10,473 |

The LongBench v2 prompts average 105,155 tokens, and the longest is 375,733.

#### Quantization Quality

These charts compare the KLD of Inkling 2 Mini quantizations against the size of their text weights, on the same two datasets as for [DeepSeek 4.1 Flash 1214](#quantization-quality). The 4-bit S measurements here use NVFP4 for the experts' down projections in layers 0 through 19.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/kld-inkling2-mini-wiki10k-vs-size-dark.svg">
  <img alt="KL divergence on Wiki10k against size for Inkling 2 Mini quantizations from Local Code, Unsloth, Atomic Chat and oMLX. The data is in the table below the charts." src=".github/images/kld-inkling2-mini-wiki10k-vs-size-light.svg">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/kld-inkling2-mini-conversation-traces-vs-size-dark.svg">
  <img alt="KL divergence on conversation traces, only assistant tokens, against size for Inkling 2 Mini quantizations from Local Code, Unsloth, Atomic Chat and oMLX. The data is in the table below the charts." src=".github/images/kld-inkling2-mini-conversation-traces-vs-size-light.svg">
</picture>

Sizes leave out the vision encoder, which the GGUF checkpoints keep in a separate file, and oQ4e's draft model. KLD is measured against the original checkpoint, its NVFP4, MXFP8 and BF16 weights computed in FP32. Local Code ran its own checkpoints, llama.cpp (b12728, Metal) ran the GGUF checkpoints, and oMLX 0.8.4 ran oQ4e with its default settings, all fed one token at a time. Wiki10k here is the first 10,000 tokens of its text in Inkling 2 Mini's tokenizer. The conversation traces are 35 conversations from agent and tool-calling datasets, in Inkling 2 Mini's chat template, with 20,494 assistant tokens.

**2-bit S uses 4.64 GB less than 4-bit S.** Its KLD on Wiki10k is nearly twice as high. On conversation traces, both agree with the original model's top prediction about 97% of the time. Unsloth UD-Q3_K_XL is 0.91 GB smaller than 4-bit S and has lower KLD on both datasets.

**How the checkpoints store the experts.** Inkling 2 Mini ships the experts in layers 0 through 19 in NVFP4. Local Code's 4-bit S keeps the original 4-bit values for the down projections and converts their scales. It uses IQ3_XXS for the gate and up projections. Each expert uses its full width of 1,152 without padding. Local Code's 2-bit S uses FTQ (fused trellis quantization) at 1.9 to 3.6 bits per expert weight.

UD-Q4_K_M and oQ4e keep all three projections in the original NVFP4 encoding. UD-Q3_K_XL keeps the down projections in all 20 layers and the gate and up projections in 12 of them. Atomic Chat's AD-IQ1_S is 3.0 GB smaller than 2-bit S, with 8.9 times its KLD on Wiki10k and 13.6 times on conversation traces.

Local Code fitted per-layer gains on Wiki10k tokens 2,048 through 9,999. The table also reports KLD on the first 2,048 tokens, which that fit left out.

<details>
<summary>Data and top-1 agreement charts</summary>

| Checkpoint | Size of text weights | KLD, Wiki10k | Top-1 agreement, Wiki10k | KLD, Wiki10k's first 2,048 tokens | KLD, conversation traces (only assistant tokens) | Top-1 agreement, conversation traces |
| --- | --- | --- | --- | --- | --- | --- |
| Local Code 2-bit S | 9.89 GB | 0.029404 | 92.84% | 0.034487 | 0.0099212 | 96.98% |
| Local Code 4-bit S | 14.53 GB | 0.014912 | 94.89% | 0.017832 | 0.0089653 | 96.81% |
| Unsloth UD-Q3_K_XL | 13.62 GB | 0.014054 | 94.85% | 0.015083 | 0.0058489 | 97.57% |
| Unsloth UD-Q4_K_M | 16.60 GB | 0.0028684 | 97.69% | 0.0029558 | 0.0020138 | 98.61% |
| Atomic Chat AD-IQ1_S | 6.87 GB | 0.26164 | 79.88% | 0.26705 | 0.13484 | 88.14% |
| Atomic Chat AD-IQ3_S | 13.33 GB | 0.020360 | 93.76% | 0.023662 | 0.012376 | 96.46% |
| Atomic Chat AD-Q4_K | 16.51 GB | 0.0078895 | 95.81% | 0.0082920 | 0.0051561 | 97.70% |
| oMLX oQ4e | 15.58 GB | 0.0049102 | 96.99% | 0.0051444 | 0.0025384 | 98.41% |

KLD and top-1 agreement on conversation traces, by kind of assistant token:

| Checkpoint | Thinking (10,860 tokens) | Answers (6,623 tokens) | Tool calls (2,445 tokens) | Template tokens (566 tokens) |
| --- | --- | --- | --- | --- |
| Local Code 2-bit S | 0.0097721 / 96.52% | 0.011660 / 96.74% | 0.0053208 / 99.22% | 0.012306 / 98.94% |
| Local Code 4-bit S | 0.0092746 / 96.31% | 0.0098795 / 96.62% | 0.0046516 / 99.10% | 0.010967 / 98.76% |
| Unsloth UD-Q3_K_XL | 0.0058833 / 97.11% | 0.0062806 / 97.54% | 0.0043128 / 99.47% | 0.0067723 / 98.76% |
| Unsloth UD-Q4_K_M | 0.0020598 / 98.47% | 0.0021876 / 98.49% | 0.0014036 / 99.43% | 0.0017353 / 99.29% |
| Atomic Chat AD-IQ1_S | 0.13747 / 86.18% | 0.15659 / 87.26% | 0.062276 / 97.22% | 0.14353 / 96.82% |
| Atomic Chat AD-IQ3_S | 0.013575 / 95.73% | 0.012544 / 96.56% | 0.0048565 / 99.02% | 0.019903 / 98.41% |
| Atomic Chat AD-Q4_K | 0.0056981 / 97.30% | 0.0051946 / 97.57% | 0.0022856 / 99.51% | 0.0067036 / 99.12% |
| oMLX oQ4e | 0.0025945 / 98.12% | 0.0028087 / 98.37% | 0.0015199 / 99.59% | 0.0026982 / 99.47% |

Thinking is the model's reasoning, and answers are the text it writes outside of thinking and tool calls. Tool calls are each call's tool name and JSON arguments. Template tokens are the chat template's special tokens, such as the ones that open and close each message.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/top1-inkling2-mini-wiki10k-vs-size-dark.svg">
  <img alt="Top-1 agreement on Wiki10k against text weight size for Inkling 2 Mini. The table above gives the exact results." src=".github/images/top1-inkling2-mini-wiki10k-vs-size-light.svg">
</picture>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset=".github/images/top1-inkling2-mini-conversation-traces-vs-size-dark.svg">
  <img alt="Top-1 agreement on assistant tokens in 35 conversations against text weight size for Inkling 2 Mini. The table above gives the exact results." src=".github/images/top1-inkling2-mini-conversation-traces-vs-size-light.svg">
</picture>

</details>

## Repository Layout

| Path | Contents |
| --- | --- |
| `Apps/LocalCode` | The app, and `LocalCodeCLI`, which runs the app's agents on macOS ([CLI/README.md](Apps/LocalCode/CLI/README.md)) |
| `Apps/DrawThingsCLI`, `Apps/HTML2VideoCLI`, `Apps/HyperFramesCLI` | Commands that are available in the agent's shell and as standalone macOS executables |
| `Libraries` | Swift libraries for model inference (`SwiftLLM`, `SwiftDiffusion`), the model catalog (`LLMZoo`), the agent's shell (`BashToolContext`), and the rest of the app |
| `Vendors` | Third-party code, plus prebuilt Python, Node.js and LibreOffice frameworks |
| `Scripts`, `Tools` | Setup, formatting, packaging and release scripts |

The neural network runtime, [s4nnc](https://github.com/liuliu/s4nnc), and the other external dependencies are pinned in `WORKSPACE.darwin`.

## Building

Local Code builds on macOS with Xcode and Bazel. The Bazel version is pinned in `.bazelversion`, which [Bazelisk](https://github.com/bazelbuild/bazelisk) reads automatically.

The prebuilt Python, Node.js and LibreOffice frameworks under `Vendors/` are stored with Git LFS. Install Git LFS before you clone, or fetch the files afterward:

```bash
git lfs install
git lfs pull
```

Then set up the checkout once:

```bash
./Scripts/install.sh
```

The script installs the swift-format and buildifier pre-commit hooks, writes a `.bazelrc` that imports `.bazelrc.darwin`, links `WORKSPACE` to `WORKSPACE.darwin`, and installs `coreutils` and `cmake` with Homebrew. If you only need to build, the two Bazel steps are enough:

```bash
ln -s WORKSPACE.darwin WORKSPACE
echo 'try-import %workspace%/.bazelrc.darwin' > .bazelrc
```

Use a link instead of a copy for `WORKSPACE`, so that it stays current when dependency pins in `WORKSPACE.darwin` change.

Machine-specific flags go in `.bazelrc.local`, which `.bazelrc.darwin` imports and Git ignores. Xcode 27 no longer includes `ld-classic`, which FFmpeg and Lean need, so with Xcode 27 point the build at the copy in an Xcode 26 installation:

```
build --action_env="FFMPEG_LD_CLASSIC=/Applications/Xcode 26.6.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/ld-classic"
build --define="LEAN_LD_CLASSIC=/Applications/Xcode 26.6.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/ld-classic"
```

Build the app for iPhone and iPad:

```bash
bazel build //Apps/LocalCode:LocalCode --ios_multi_cpus=arm64
```

Add `--config=release` for an optimized build. A device build needs a provisioning profile, and this repository doesn't include one. Put your own development profile at `Apps/LocalCode/ProvisioningFiles/LocalCode_Development.mobileprovision`, and change `bundle_id` in `Apps/LocalCode/BUILD` to that profile's app ID. If your team can't use the Sign in with Apple and associated domains entitlements, also remove them from `Apps/LocalCode/SupportingFiles/LocalCode.entitlements`.

The Mac app is a Mac Catalyst build that needs a patched version of Bazel, which isn't published yet. On a Mac, you can run the same agents with `LocalCodeCLI`, which needs no signing:

```bash
bazel run //Apps/LocalCode:LocalCodeCLI -- models
bazel run //Apps/LocalCode:LocalCodeCLI -- local-agent \
  --model qwen_4_35b_a3b_i4x.ckpt --project /path/to/project \
  --message 'Review the parser and fix the failing tests.'
```

See [Apps/LocalCode/CLI/README.md](Apps/LocalCode/CLI/README.md) for remote providers, sign-in, saving and resuming runs, and benchmarks.

## Repository Sync

Local Code is developed in the private Draw Things mono-repository. Each commit there that touches a path listed in [SYNCLIST](SYNCLIST) is applied to this repository. Each line of `SYNCLIST` is either a path that has the same name in both repositories, or `private path -> path here` when the names differ. A line that starts with `!` leaves a path out. For example, `!Apps/LocalCode/ProvisioningFiles` keeps the team's provisioning profiles out of this repository.

Files that are not listed in `SYNCLIST`, such as this README, `LICENSE.md`, `Apps/BUILD`, `force_sync.sh` and `.github/`, are maintained in this repository only.

Commits made here can also be applied back to the private repository by [cross-repo-synchronization.yaml](.github/workflows/cross-repo-synchronization.yaml). That direction is turned off for now, so the workflow runs only when it is started by hand.

## License

Local Code is licensed under the GNU General Public License v3.0. See [LICENSE.md](LICENSE.md). Third-party code under `Vendors/` keeps its own license. HyperFrames code in `Apps/HyperFramesCLI` and the built-in `hyperframes` skill is licensed under the Apache License 2.0. See [Apps/HyperFramesCLI/LICENSE.hyperframes](Apps/HyperFramesCLI/LICENSE.hyperframes) and [Apps/LocalCode/Resources/Skills/LICENSE.hyperframes](Apps/LocalCode/Resources/Skills/LICENSE.hyperframes).
