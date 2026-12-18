# Nearloop

![Nearloop: local models for your coding agents, on your Mac](docs/images/hero.png)

*Formerly Kapitsa Library.*

[![Support on Ko-fi](https://img.shields.io/badge/Ko--fi-Support%20development-FF5E5B?logo=ko-fi&logoColor=white)](https://ko-fi.com/aditya2128)

A Mac app for running language models locally and using them with coding agents: Claude Code, OpenCode, Codex CLI, Pi and the others Kapitsa can start (Hermes, Goose, aider and Copilot CLI with the current engine), or any agent you add yourself. It is built on **[Kapitsa](https://github.com/nace-ai/kapitsa)**, the open-source inference engine for Apple silicon by the team at [Nace AI](https://nace.ai), which ships inside the app. There is nothing else to install.

> **Built on Kapitsa.** The engine, its KFlash speculative decoding, the model catalog and the benchmark protocol are the Kapitsa project's work: [github.com/nace-ai/kapitsa](https://github.com/nace-ai/kapitsa). This app is an independent desktop front end for it.

- **Discover** models in Kapitsa's catalog (Qwen3.5, 3.6 and 3.8, NVIDIA Nemotron, Dory, Flint, Clover) or search Hugging Face for compatible MLX models. An Uncensored section on both the Kapitsa and Splash tabs lists the top trending uncensored and abliterated builds that the engine runs, with the variant that fits your Mac. Each one shows whether it fits your Mac. Downloads show progress and resume after a pause.
- **Chat** with the loaded model, like ChatGPT or Claude: conversations saved on your Mac (each named by the loaded model from its first exchange, and one-line chats can be hidden after a week), Markdown and code blocks, images, an optional thinking step, and web search. With Search on, the model checks the web before stating facts instead of trusting what it learned in training: it searches (DuckDuckGo with no key, or Brave Search or your own SearXNG), reads pages, finds pictures when they help, cites its sources inline and lists them under the answer. Pictures its search found show in the answer; any other picture address a model writes is a link, so nothing loads from it until you click. **Dictate** instead of typing with the mic button, in Chat and Quick Chat, with Apple's on-device recognizer or a Parakeet speech model you download once, which runs on the Neural Engine. Either way, what you say stays on your Mac. **Dictate into your coding agent**: press ⌥M (Settings ▸ Dictation can change it), speak, and press it again, or choose to hold ⌥M while you speak and let go to finish. Your words are typed into the agent as you say them, and corrected in place when the speech model revises a word, without pressing Return; Esc takes them back. They go to the agent you last typed in, of those started from Nearloop, even when its window is behind others: Nearloop starts agents under a small helper (`nearloop-pty`) that passes the terminal through unchanged and lets dictation type into it, so no permission is needed. Choose The App in Front instead to type into any app, which needs Nearloop allowed in Privacy & Security ▸ Accessibility; with neither, the text is copied. Filler words such as "um" are taken out of English, and with **Tidy Up** the loaded model also fixes misheard words.

  Chats are encrypted on disk with a key kept in your Mac's keychain, so copies of the files can't be read anywhere else. To keep a chat private, right-click it and choose **Lock Chat**: locked chats, and the files attached to them, are encrypted with a key made from a password you set the first time, and paired devices never see them. They stay unlocked until you lock them, the Mac sleeps, its screen locks or Nearloop quits. The password isn't stored anywhere and can't be recovered: forget it and the locked chats can only be erased. A chat started on another device shows that device's symbol, in Chat and in Remote Chat.
- **Quick Chat from anywhere.** Press ⌥Space (or your own shortcut) in any app for a Spotlight-style window that asks the local model, with web search. It answers with the model that is loaded, or loads the one you choose for it in Settings; Quick Chats are saved with your other chats.
- **Start an agent** in a project folder with one click. If no model is running, the app loads your agent model first, then opens the agent in Terminal or Ghostty. Before it launches, it checks that the agent's prompt fits the model's context (it learns each agent's real prompt size on your Mac) and warns you when it won't.
- **Never run out of memory.** Kapitsa is capped below the memory that is free when a model loads, so loading never pushes macOS into swap; a model that doesn't fit is refused with a clear message.
- **Measure** writing and reading speed, time to first token, tool-call support and peak memory with Kapitsa's own benchmark, or, for a model of another engine (Splash), the same tests run by Nearloop over that engine's API. The benchmark stops itself if memory pressure turns critical.
- **Use your existing models.** Add any folders, on any drive; MLX folders and GGUF files are detected from their config and file header. GGUFs can be converted for Kapitsa. Move a model to another folder or drive, or to the Trash, from Library. When the drive your models are on isn't connected or can't be read, Home says so, rather than offering a download. Splash models move too (**Move To** on the model's page): to Splash's default folder, the one in Settings ▸ Storage, or any other, and back; Nearloop copies the files, has Splash use the copies, and only then deletes the old ones.
- **Run Splash's models too.** [Splash](https://github.com/incoai/splash) is a second engine, built around a set of model families it is tuned for (Nearloop asks it which). Without it, Discover ▸ Splash offers **Install Splash**: Nearloop downloads Splash's own app download from its GitHub release, checks it against the release's checksums, checks that it is Splash, signed by Splash's developer and notarized by Apple, and keeps only its engine in Nearloop's own folder (no app is installed; Settings ▸ Engine can remove it, and your models stay). It needs the macOS that Splash's release names, and Nearloop says so on an older Mac. If the Splash app or `brew install incoai/tap/splash` is already on your Mac, Nearloop uses that one. Splash's models appear in Library under Splash and load with Splash's engine, on the same port and with the same Chat and Usage. Coding agents start through the launcher of the engine serving, Splash's or Kapitsa's, and an agent that engine doesn't start says so. Nearloop asks Splash which models it serves, which agents it starts, which options it takes and whether it runs on this Mac, and doesn't change it. Conversion and iPhone Offload stay with Kapitsa; Splash's models are benchmarked with the same tests over Splash's API. **Energy Mode** (High Performance, Balanced, Power Saver) trades Splash's speed for less power and quieter fans, and changes a loaded model at once; **Keep Prompt Cache Across Restarts** (Settings ▸ Engine, on by default) has Splash keep its prompt cache on the SSD when the model stops or Nearloop quits, so a conversation picked up later, such as a coding agent's the next day, reads only what is new; Nearloop gives Splash the few seconds it needs to save it, and says when a load with other weights or LoRA starts cold (Kapitsa's prompt cache is kept across restarts already). **Lighter 16-bit Weights** (Settings ▸ Engine) loads a model's 16-bit parts in 8 bits; with Experimental on, a Splash model can load with a **LoRA adapter**. **4-Bit Context Memory** keeps the conversation of the models Splash offers it for in 4 bits instead of 8, so a longer one fits. **Free Memory When Idle** sets how long Splash waits without a request before it frees the model's memory for other apps (the model stays loaded, and Home says when the next request will read it back), and **Strict Thinking for Agents** (on by default) keeps a reasoning model from ending an agent's turn while it is still thinking. Each shows only when the installed Splash takes it. Settings ▸ Engine also checks for a newer Splash, lists what it brings and updates it the way it was installed: for Nearloop's own install, the new release's engine, checked the same way, signed by the same developer and switched to only once it starts; for the app, the release's disk image, installed only if it matches the release's checksums, is Splash, is newer and is signed by the same developer as the copy it replaces (which goes to the Trash); for Homebrew, `brew upgrade`. Nearloop checks for a newer Splash when it opens and once a day. With **Keep Splash Up to Date** (Settings ▸ Engine, on by default) it installs it by itself once Splash is idle (no Splash model loaded, no Splash download or process running, the Splash app closed) and says so on Home; with it off, Home offers the update with an Update button.
- **Stays out of the way.** A menu bar icon keeps the server one click away after you close the window. Optionally open at login and load your last model automatically.
- **Updates itself.** Nearloop checks GitHub Releases each time it opens (and once a day while open, or when you choose Check for Updates) and offers a new version: install it, choose Later, Skip This Version, or Don’t Remind Me to turn off the automatic checks. It installs in place after verifying the new version is signed by the same developer.

## Screenshots

| | |
|---|---|
| ![Home: server status, coding agents, memory and API endpoint](docs/images/home.png) | ![Discover: the Kapitsa catalog with a recommendation for your Mac](docs/images/discover.png) |
| **Home.** The running model's live writing speed, prompt cache, context and memory, as Kapitsa reports them, one-click coding agents, and your Mac's CPU, GPU, memory and power (the whole Mac's, and the GPU's), its CPU and GPU temperatures and fan speeds, each with a graph of the last two minutes. Fans are on **Auto** (macOS runs them) until you pick **Manual**, which sets their speed through a small helper macOS asks you to allow once in Login Items; the fans go back to macOS when Nearloop quits or the Mac sleeps. | **Discover.** Kapitsa's catalog and Hugging Face, with a fit check for your Mac. |
| ![Library: local models with measured performance](docs/images/models.png) | ![Coding Agents: Claude Code, OpenCode, Codex CLI and Pi](docs/images/agents.png) |
| **Library.** Your folders and downloads, with a memory estimate for each context size and measured speed. | **Coding Agents.** Launch Claude Code, OpenCode, Codex CLI, Pi or any other agent in a project. |

![Benchmarks: generation, prefill, time to first token, tool calling and peak memory](docs/images/benchmarks.png)

**Benchmarks.** Kapitsa's own protocol, with memory guards, run from the app, for every model in the Library.

## Performance

Kapitsa is among the fastest engines on Apple silicon. The Kapitsa project measures it against other engines on several Macs with one protocol: a 4K-token prompt, then a 512-token coding answer. Its published numbers for the two models most people use for coding:

![Decode speed of Kapitsa against Splash, mlx-serve, oMLX, llama.cpp, Ollama and LM Studio on M5 Max, M5 Pro, M4 Pro and M3 Pro Macs](docs/images/engines.jpg)

| Qwen3.6 35B-A3B, decode tok/s | Kapitsa | oMLX | LM Studio | Ollama | llama.cpp | Fastest other |
|---|---|---|---|---|---|---|
| M5 Max · 128 GB | **346** | 189 | 136 | 162 | 171 | Splash 281 |
| M5 Pro · 48 GB | **201** | 144 | 96 | 102 | 107 | Splash 181 |
| M4 Pro · 48 GB | **161** | 127 | 86 | 89 | 69 | Splash 135 |
| M3 Pro · 36 GB | **106** | — | — | 58 | 53 | Ollama 58 |

- **Qwen3.6 35B-A3B:** Kapitsa decodes 1.3–1.8× as fast as oMLX, 1.8–2.1× as fast as Ollama and 1.9–2.5× as fast as LM Studio on the Macs measured.
- **Qwen3.8 27B:** 1.4–1.6× oMLX and 4.2–4.5× LM Studio.
- **Not first everywhere:** on an M5 Pro, mlx-serve is a hair ahead on the 27B (78 against 77 tok/s). Across all of its comparisons, Kapitsa reports the fastest decode in 33 of 38 model-and-Mac pairs.
- **On the author's M3 Pro, measured with this app:** Qwen3.8 27B with its DFlash2 drafter wrote at 36.1 tok/s, close to Kapitsa's published 40. A third-party Qwen3.6 35B-A3B pack without a drafter wrote at 41 tok/s, against 106 published for the catalog build, which includes one. That is why the app recommends catalog downloads.

Sources: [Kapitsa README, Models section](https://github.com/nace-ai/kapitsa/blob/b7a971186e876c4249f174de3bc1f6778c5dae8b/README.md#models) at commit `b7a9711`, with each engine's version and settings; methodology in [docs/benchmarks.md](https://github.com/nace-ai/kapitsa/blob/b7a971186e876c4249f174de3bc1f6778c5dae8b/docs/benchmarks.md); every recorded run in the [benchmark table](https://github.com/nace-ai/kapitsa/blob/b7a971186e876c4249f174de3bc1f6778c5dae8b/bench/README.md). `kapitsa bench --submit` adds your Mac to the [community results](https://github.com/nace-ai/kapitsa/blob/main/bench/community/RESULTS.md).

## Requirements

- A Mac with Apple silicon, macOS 14 or later
- Enough memory for the model you choose: the app shows a fit estimate for every model; 16 GB runs small models and 32 GB or more runs the 27B–35B coding models
- For agents: one installed, such as Claude Code, OpenCode, Codex CLI or Pi (the Coding Agents page lists every agent the engine can start, with its install command)

## Using it

1. Open the app. **Home** recommends a model for your Mac; click **Download**, or **Add a Models Folder** if you already have models.
2. Click **Load Model**. The live panel shows writing and reading speed, cache reuse, context used and GPU memory.
3. On **Home** or **Coding Agents**, click **Launch** next to an agent and choose a project folder.

**Your own agents.** Under **Coding Agents ▸ Add Your Own**, give an agent a name and the command that starts it (for example `omp`). It opens in the project folder with `OPENAI_BASE_URL`, `OPENAI_API_KEY`, `ANTHROPIC_BASE_URL` and `ANTHROPIC_API_KEY` set to the running model, which most agents read. Agents that read their own settings file need it pointed at the server once. Extra `KEY=value` lines and the command can use `{base_url}`, `{host}`, `{port}`, `{model}`, `{api_key}` and `{context}`, which are filled in at launch.

Other apps can use the running model too. The base URL is `http://127.0.0.1:8000/v1`, which is OpenAI-compatible (chat completions and responses) and Anthropic-compatible (messages); any API key works unless you set one in Settings. The model ID `local` always means the model loaded, and `/v1/models` lists every model in the Library: a request naming another one loads it in its place. For a model whose thinking can be set, the **Thinking** menu on Home sets it for every app's requests at once (Off, or a level the model offers), taking effect on the next request. **View ▸ Zoom In / Zoom Out / Actual Size** (⌘+, ⌘−, ⌘0) makes the text larger or smaller, from 85% to 150%, drawn at its real size so it stays sharp. Experimental (Settings ▸ Show Experimental Features): for a Splash model whose family Splash can loop, the **Loop** menu on Home loads it with a loop adapter (a folder holding `loop_adapter_mlx.json` and its weights, found on Hugging Face with Find Adapters): the model runs its middle layers two or three times a token, which can answer hard problems better but writes more slowly. With **Settings ▸ Server ▸ Allow Network Access**, other computers on your network use the Network URL shown on Home (this Mac's `.local` name). **Coding Agents ▸ Install Command** adds a `kapitsa` command to `~/.local/bin`, so `kapitsa claude`, `kapitsa opencode`, `kapitsa codex` or `kapitsa pi` start an agent on the running model from any terminal.

**Long agent runs survive engine trouble.** If the engine crashes, or stops responding for a while with nothing happening (90 seconds, or 5 minutes while it is answering a request), Nearloop loads the same model again on the same port with the same API key, after the usual memory check. Requests that arrive meanwhile wait for it, and a request the engine dropped before answering goes to the new engine, so an agent carries on by itself. Home says when this happened. After three restarts in ten minutes Nearloop leaves the model stopped; **Settings ▸ Server ▸ Restart the Model If It Stops Unexpectedly** turns this off.

**See how full each agent's context is.** While agents work, Home shows a meter for each one's conversation against the context the loaded model has room for ("41K of 64K used"), counting the prompt it last sent and the reply, and leaving out its small side requests. It turns orange when the conversation is nearly full, says when the agent compacted it (its requests stay much shorter from then on: "52K → 15K"), and says so in red when the model refused a prompt that didn't fit.

**Find the best model for coding agents on your Mac.** **Benchmarks ▸ Agent Test** loads a model with room for a 32K-token prompt and gives it nine tasks a coding agent meets (reading a file, a range of lines, running a command, searching, writing, editing, following up on a tool's result, listing a folder, and answering without a tool when none is needed), then reads a 32K-token prompt and times its writing. The agent-ready score out of 100 weighs tool calls 40, reading the 32K prompt 20, writing speed 20 and the context that fits in memory 20; reading counts only if the whole prompt fitted, and a model that holds less than 16K tokens (less than most agents' own prompt) scores under 40. A call that is right only once Nearloop mends it counts while Repair Tool Calls is on. **Discover** then names the tested model that scored best, and agents start with it when no model is chosen.

**Tool calls are mended on the way.** Small local models sometimes get a tool call slightly wrong: a missing bracket, a trailing comma, Python's `True` or `None`, a number in quotes, an object sent as text, the call wrapped inside its own arguments, the tool's name spelled differently, or the call written into the reply instead of made, in the model's own format or one it falls back to (Qwen 4 sometimes writes follow-up calls as `<invoke name=…>`, a tag named after the tool, or `name>{json}`). Agents then fail the call, retry, or stop. Nearloop mends these between the engine and the agent, against the tools the request offered, for OpenAI Chat Completions, Anthropic Messages and OpenAI Responses, streamed or not; everything else passes as it comes. A call that can't be mended goes as the model wrote it. **Usage** shows each model's tool calls, how many were mended or failed, and what was wrong most often. **Settings ▸ Server ▸ Repair Tool Calls** turns this off.

**Each agent run, on its own.** Usage ▸ Sessions lists each app's or agent's sessions (one app on one model, until it is quiet for half an hour): its requests, the tokens it sent and got back, how much of its prompts the engine's cache already had, its tool calls and how many failed, the slowest request and whether reading or writing made it slow, and whether the agent compacted its conversation or sent a prompt too long for the context. Kept on this Mac only, the newest 200 for up to 90 days.

### Remote Chat

Chat with your models from your iPhone or any of your devices: from anywhere with [Tailscale](https://tailscale.com) on the Mac and the device, or on the Mac's own Wi‑Fi without installing anything. Turn it on under **Remote Chat**, click **Pair a Device** and scan the code with the phone's camera (or open the address shown and type the six-digit code). It's a web page: **Share ▸ Add to Home Screen** gives it an app icon. Conversations are the same ones as on the Chat page, with pictures, documents (PDF, including scanned ones, Word, RTF and text files) and web search; the model runs on the Mac and loads when you send if none is loaded, and the phone can pick another one. Everything stays on the Mac.

**Connect Over** picks the networks it answers: **Tailscale** (encrypted, from anywhere; on the same Wi‑Fi Tailscale connects straight over it, still encrypted), **Tailscale or Wi‑Fi**, or **Wi‑Fi Only** (no Tailscale needed, but not encrypted: anyone on that network could read your chats and the pairing code, so use it on a network you trust). The local network means private addresses only (10.x, 172.16–31.x, 192.168.x, link-local), never the internet. With both on, the pairing card asks whether the device has Tailscale connected and the code carries the matching address; Wi‑Fi addresses are shown by name (name.local) and by IP. Remote Chat answers only this Mac and devices on the networks chosen, and only devices you paired; remove one to sign it out. It keeps the Mac awake while it's on, all the time or for a while (set on the Mac or from the phone), and on a MacBook only while plugged in or above a battery level you pick, if you like; a MacBook still sleeps with its lid closed. The phone shows the Mac's battery, free memory and disk, warns when something needs attention (keep-awake not holding, a low battery, memory pressure, heat, a nearly full disk), and can unload the model. Each of these is an option under Remote Chat › Options. For an https address, run `tailscale serve --bg 8780` once (the page shows the command with your port). Traffic over Tailscale is encrypted end to end by WireGuard, even on the plain http address: the phone shows a padlock by the model name, and the Mac lists how each paired device last connected. A device that reaches the Mac over the local network gets an open padlock and says the connection is not encrypted; with Tailscale or Wi‑Fi chosen, the phone shows a banner and the Mac warns about that device too.

The Chat page takes the same documents: drop them on it or use the paper clip.

### iPhone Offload (Experimental)

Hidden by default: turn on **Settings › General › Show Experimental Features** to add it to the sidebar.

An iPhone can read part of a long prompt. While a prompt is prefilled, the Mac runs the model's first layers and the phone runs the last ones, over the USB cable; the two overlap chunk by chunk. Replies are still written by the Mac, which keeps the whole model.

- **Needs:** [oMLX](https://github.com/jundot/omlx) installed (Nearloop runs it with the phone hook added in memory; oMLX itself is not changed), Xcode for its `devicectl` tool, and the [Tail Worker](https://github.com/AdityaK2128/nearloop-tail-worker) app on the phone. It isn't on the App Store: you build it with Xcode and a free Apple ID, and its README has the steps. A USB‑C cable; Wi‑Fi works but is slow.
- **Models:** any MLX model in your Library whose layers the worker can run: Qwen3.5/3.6/3.8 (dense and MoE), Qwen3, Qwen2, Llama and Mistral families. The page checks each model.
- **Start with iPhone** measures the phone's memory once, works out how many of the model's layers fit, copies them to the phone (one file, replaced when you switch models) and serves on the usual port. It then counts as the loaded model everywhere: Chat, the Coding Agents page and the menu bar's Launch Agent, `kapitsa claude`/`codex`/`opencode`/`pi` from any terminal, and Stop on Home and in the sidebar. Prompts over 2K tokens (adjustable) are split.
- **Benchmark** reads the same 4K–16K-token prompt with the Mac alone and with the phone, and tells you whether the phone is worth using for that model.

### Settings

| Tab | Options |
|---|---|
| General | Open at login; load the last model on launch; Terminal or Ghostty for agents |
| Server | Port; simultaneous requests; visibility on the local network (off by default); optional API key; loading the model an app asks for; restarting a model that stops unexpectedly; keeping the Mac awake while serving |
| Memory | Memory protection (on by default) and how much memory to keep free for other apps |
| Storage | Where Kapitsa keeps downloads, converted models and caches (default `~/.cache/kapitsa`; an external drive works), and where Splash models keep their files, with a safe move of the installed ones; **Caches**: how much the prompt cache (agents' conversations kept on the SSD), engine logs and temporary files take, the prompt cache's limit (Automatic up to 32 GB, 2, 5, 8, 16 or 32 GB, or Off) and **Clear Caches**. Nearloop also keeps them in check by itself at launch and every model load: least recently used models' prompt caches go first while over the limit, a deleted model's cache goes (one on an unplugged drive waits), logs over 20 MB keep their last 2 MB, its temporary files go after a day. Chats and models are never touched |

## Privacy

Everything runs on your Mac. Remote Chat, when you turn it on, serves your chats to the devices you pair, over your own Tailscale network or your local network, as you choose. The app contacts the network only to download models you choose (from Hugging Face, through Kapitsa) and to search Hugging Face when you use that tab. In Chat, when web search is on and the model decides to search, Nearloop sends the search words to the search provider you chose and fetches the pages the model reads; your conversations stay on the Mac. Once a day it asks GitHub for the latest release, unless you turn that off in Settings › General; the request carries only the app's version. It has no accounts and no telemetry. The server listens only on this Mac unless you turn on network visibility.

## Building

```sh
./build-library-app.sh            # builds Nearloop.app with Kapitsa bundled (from Homebrew, or KAPITSA_BIN=/path/to/kapitsa)
scripts/test.sh                   # runs the tests (about half a minute)
scripts/package.sh                # runs the tests, then makes dist/Nearloop-<version>.dmg
```

The tests (`AppTests/`) cover what apps and agents rely on: the gateway forwarding requests and streams, the API key, model switching, holding and resending requests while an engine restarts, when an engine counts as crashed or stuck, mending tool calls in each API's answers however they are cut, each agent's context and when it compacts, grading the agent test and its score, routing, thinking levels, tool calls, the updater and chat encryption. They build the app's own code with a test program in place of its entry point, and keep to a folder and settings of their own. `NEARLOOP_TEST_MODEL=/path/to/a/small/model scripts/test.sh --engine` also loads a real model, sends it tool calls through the gateway, crashes and freezes its engine, and checks that Nearloop restarts it while requests wait.

The sources are in `App/` (SwiftUI, no dependencies) and the icon in `icon/` (`make-icon.swift` draws it). README images are composed from window captures by `docs/images/compose.swift`; the engine chart is drawn from Kapitsa's published numbers by `docs/images/engines.swift`. To share the app without Gatekeeper warnings, sign and notarize it with a Developer ID Application certificate:

```sh
SIGN_IDENTITY="Developer ID Application: Your Name (TEAMID)" NOTARY_PROFILE=kapitsa-notary scripts/package.sh
```

The header of `scripts/package.sh` explains the one-time notary setup. The bundled Kapitsa never updates itself (that would break the app's signature), so rebuild to update it. To run a Kapitsa you installed (with Homebrew, or Kapitsa's install.sh, which uses ~/.local/bin when /opt/homebrew/bin isn't writable) or built yourself instead of the bundled copy, pick it under Settings › Engine, where each engine is listed by its version: Nearloop then uses it for the server, downloads, imports, benchmarks and the coding agents, and still keeps it from updating itself while running. The same pane checks for a newer Kapitsa release (`kapitsa update --check`) and updates an installed engine on request (`brew upgrade` for a Homebrew install, `kapitsa update` with Kapitsa's own download otherwise), listing what the release brings. A third choice, **Kapitsa main · Build from Source**, clones nace-ai/kapitsa into Nearloop's Application Support folder and builds the latest commit of `main` (git and CMake from your login shell's PATH); Check for Updates then counts the commits the checkout is behind and lists the newest of them, and Build pulls and rebuilds. A running model keeps the engine it started with until it is reloaded.

## Support

Nearloop is free. If it's useful to you, you can support its development on [Ko-fi](https://ko-fi.com/aditya2128).

## License

Nearloop is licensed under the [Apache License 2.0](LICENSE). The bundled Kapitsa engine, the coding agents and the models keep their own licenses (see Credits).

## Credits

- **Inference engine:** [Kapitsa](https://github.com/nace-ai/kapitsa) by Nace AI, Apache License 2.0. Its license and third-party notices ship in the app at `Contents/Resources/kapitsa-licenses`. Nearloop is an independent front end and is not affiliated with or endorsed by the Kapitsa project.
- **Splash** ([incoai/splash](https://github.com/incoai/splash), Apache License 2.0) is an optional second engine: Nearloop runs the Splash on your Mac, or installs Splash's own signed engine on request, unchanged and with its licence and notices (Settings ▸ Engine ▸ Show Licence). Nearloop is not affiliated with the Splash project.
- **Benchmark data** in this README is published by the Kapitsa project (sources above).
- **iPhone Offload** comes from the getFaster project: its [Tail Worker](https://github.com/AdityaK2128/nearloop-tail-worker) app (Apache License 2.0), shard format and prefill hook for [oMLX](https://github.com/jundot/omlx) (Apache License 2.0).
- **Chat web search** follows the design of [oMLX](https://github.com/jundot/omlx)'s built-in web search (Apache License 2.0), written again in Swift.
- **Coding agents** are products of their makers: Claude Code (Anthropic), OpenCode (SST), Codex CLI (OpenAI), Pi (Mario Zechner), Hermes (Nous Research), Goose (Block), aider (Paul Gauthier) and Copilot CLI (GitHub).
- **Models** keep their own licenses; check each model's card before use.
