# DevPulse

DevPulse is a Mac menu bar app for developers who run local models (Ollama, LM Studio, llama.cpp, MLX) and coding agents. It shows which project, app or Ollama model uses your RAM and swap, and how much memory you can get back.

**Install:** download the DMG from [the latest release](https://github.com/Gdewilde/devpulse/releases/latest), open it, and drag DevPulse to Applications.
<!-- When the Homebrew cask exists, replace the Install line above with: brew install --cask devpulse -->

The current release (v1.7.0) is not notarized. On first launch, right-click DevPulse.app and select Open, or use System Settings > Privacy & Security > Open Anyway.

<!-- TODO: screenshot. No image exists in this repo yet. Add the popover under memory pressure here. -->

Coming in v1.8 (merged, not released yet): the Memory Guardrail, agent jobs, pause/resume and `devpulse budget`.

**Website:** [devpulse.sh](https://devpulse.sh)

## Features

**Memory Intelligence**
- Real-time memory, swap, and compression tracking
- Per-project process grouping (node processes attributed to the project that spawned them)
- App family aggregation (Chrome's 59 processes → one line showing 22.5 GB)
- Expandable breakdowns with subprocess types and memory per type
- Swap velocity tracking with thrashing prediction

**GPU / VRAM Monitoring**
- Real-time GPU memory tracking via Metal + IOKit (system-wide)
- Shows GPU allocated and available headroom for local AI models
- Unified memory awareness for Apple Silicon

**Chrome & Docker Awareness**
- Chrome tab count, renderer/extension memory split, avg MB per tab
- One-click Chrome Task Manager and Memory Saver access
- Docker VM reservation vs actual container usage
- Idle Docker detection (VM running, no containers)

**Zombie Hunter**
- Detects orphaned dev processes (node, tsserver, LSPs, build tools)
- Stale LSP and file watcher detection
- Per-project zombie grouping with one-click kill
- Background auto-optimizer (opt-in, off by default): stops zombie processes every 5 minutes without asking, only after you turn it on
- Desktop notifications for new zombie detections

**"Do I Need a New Mac?"**
- Tracks peak memory over 7 rolling days
- Calculates waste: zombies + Docker overhead + Electron duplicates + idle dev servers
- Gives a straight verdict: "Absolutely not." / "Not yet — clean up first." / "Yeah, probably."
- Names specific culprits and suggests concrete actions

**"Can I Run AI Models?"**
- 20+ models: Llama 3/4, Qwen 2.5, DeepSeek R1, Mistral, Gemma, Phi-4, CodeLlama
- Shows feasibility per model based on your actual RAM and GPU usage
- Factors in recoverable waste: "After cleanup, you could run Llama 3 70B Q4"
- Click any model for Ollama links, `ollama pull` clipboard copy, and detail pages

**Ollama Live Monitor**
- Detects running Ollama models via `/api/ps` with real-time VRAM usage
- Idle model detection with reclaimable memory warnings
- One-click model unload (`keep_alive=0`) and "unload all"
- AI Memory Budget: GPU ceiling (75% Metal cap), dev stack, model weights, available headroom
- Context window estimator — max usable tokens per model size based on current available memory
- VRAM fragmentation detection — warns when Ollama needs restart
- Smart load prediction — "This model needs 42GB, you have 18GB free"

**Lighter Alternatives**
- Detects 25+ memory-hungry apps and suggests lighter replacements
- 50+ alternatives with typical RAM savings, difficulty ratings, and tradeoffs
- Covers browsers, editors, containers, communication, API clients, databases, terminals
- Links to devpulse.sh app guides with detailed comparisons

**Port Conflict Manager**
- Scans all listening TCP ports and maps them to processes
- Project attribution (which project is using :3000?)
- Detects conflicts — multiple processes on the same port
- Flags system conflicts (AirPlay Receiver on :5000)
- One-click kill to free a port

**Dev Disk Usage**
- Scans node_modules with staleness detection (last modified vs project activity)
- Homebrew, Cargo, Gradle, pip, CocoaPods, npm, Yarn, pnpm, Bun caches
- Ollama model files and HuggingFace cache
- Per-category breakdown with total disk consumed
- One-click cleanup of stale artifacts

**Session Profiles**
- Auto-detects your current workspace (Frontend, Backend, Full Stack, etc.)
- One-click profile switching — quits unneeded apps, launches missing ones
- Learning mode: observes your app patterns and suggests new profiles
- Custom profile creation and editing in Settings

**Smart Cleanups**
- Quick Clean: one-click cleanup of zombies, Docker waste, and idle servers
- Before/after feedback showing memory freed
- SSD health monitoring (data written, lifetime tracking)

**Auto-Optimizer Agent**
- Background agent runs every 5 minutes
- Notifies about zombie processes and idle servers, warns about Chrome leaks
- Asks before it kills zombie processes (_Ask to kill zombie processes_, on by default). It asks only when the zombies use 256 MB or more; smaller sets stay in the popover with a Kill button. No answer in 2 minutes means it kills nothing
- Tracks impact: zombies killed, memory freed, warnings sent
- Toggle on/off from the popover

**Memory Guardrail (anti swap-death)**
- Protects against "swap death" — the spiral where memory pressure climbs, the kernel pages to SSD, and the machine beachballs faster than you can force-quit the runaway process
- Reads the kernel's *real* VM pressure signal (the green/yellow/red in Activity Monitor) — not just `%used`, which can sit at 90% with zero pressure
- Event-driven: reacts the instant the kernel raises pressure via `DispatchSource`, with an 8-second polling backstop — far faster than the 5-minute optimizer
- Per-process RAM ceiling: flags any single workload (local model, runaway build, agent fan-out) that balloons past a configurable cap
- **Ask before kill** (opt-in, off by default: _Offer help at critical pressure (asks before any kill)_): at *critical* pressure, DevPulse finds the cause and asks you what to do. It offers to restart a bloated system daemon (fseventsd, Spotlight) or to quit an app large enough to help (at least 5% of RAM and 1 GB). It never kills without your yes; no answer in 2 minutes means it does nothing. 60-second cooldown and full logging
- Tiered protection: system processes are *never* offered for a kill; editors and terminals (Code, Cursor, Xcode, Ghostty, iTerm…) are offered only as a **last resort** when one of them is itself the runaway, and the dialog warns that it can hold unsaved work
- User allowlist for apps that must never be touched, even as a last resort
- **Pause before kill** _(v1.8)_: when the heaviest offender is an agent job, it is paused (SIGSTOP), not killed — on by default once the guardrail is armed. Optionally pause instead of kill for every process group
- Warnings name the heaviest agent job and the session that started it
- Status banner in the popover (shown under pressure) tells you whether the guardrail is armed and names the likely target; one tap to its settings

**Agent Jobs** _(v1.8)_
- Attributes heavy processes to the coding-agent session that started them (Claude Code, Codex, Gemini CLI, aider, goose, opencode…) by walking the parent-pid tree: `claude → zsh → node → python`
- Jobs that were `nohup`'d or disowned and reparented to launchd are matched to a live session by working folder, and marked as such; when no session folder matches, they are listed as **detached, parent unknown** rather than blamed on anyone
- Popover section "Agent jobs": per session (`claude · splat-pipeline`), each heavy child (CPU ≥ 50% or RSS ≥ 1 GB) with name, CPU%, RSS and elapsed time
- `devpulse jobs [--json]` for the same from the terminal or another agent

**Pause / Resume** _(v1.8)_
- Pause any agent job or app-family row: SIGSTOP to the process and its children; Resume sends SIGCONT and it continues where it left off
- Stops CPU use at once without losing work — the right first move for an overnight training run that is starving the machine
- Never pauses system processes, your terminals, editors and interactive shells, DevPulse itself, or an agent CLI itself (only its children), plus anything on your never-touch list
- Paused state is kept in `~/Library/Application Support/DevPulse/paused.json` (with each process's start time, so a recycled pid is never mistaken for a paused one): the popover shows "Paused" across refreshes, and the CLI and app share it
- `devpulse pause <pid|name>` / `devpulse resume <pid|name|all>`
- The guardrail pauses agent jobs instead of killing them by default, and can pause instead of kill for everything else

**Resource Budget** _(v1.8)_
- `devpulse budget` — an admission check agents call before heavy work: free cores (sampled), available memory, swap, kernel pressure, and optionally how long you've been away from the keyboard
- `--wait` polls until the budget fits (or `--timeout`), so a job queue waits its turn instead of piling on

**RAM Report & Timeline**
- Full report panel via Cmd+Shift+M
- System overview, GPU stats, verdict, waste breakdown, top processes, AI model compatibility
- Memory timeline with event detection (spikes, Docker starts, etc.)
- Weekly summary notification

**Auto-Update**
- Checks GitHub releases on launch
- Shows update badge in footer when a new version is available

## Surviving swap death

"Swap death" is the failure mode where free RAM runs out, the kernel starts
paging to the SSD, and the machine beachballs so hard you often can't even
force-quit the process that caused it. It's the single worst thing a heavy
local-AI / multi-agent dev box does to itself. The Memory Guardrail is built
to catch it. Here's how to set it up.

> _Settings → Optimizer tab → **Memory Guardrail (anti swap-death)**_
>
> <!-- TODO: screenshot of the popover guardrail banner under pressure -->
> <!-- Capture: open the popover while swap/pressure is elevated; the banner -->
> <!-- appears in the header showing armed state + likely target. -->

**1. Keep the guardrail enabled (it is, by default).**
With just this on, DevPulse watches the kernel's real memory-pressure signal
and — when you're heading for trouble — shows a banner in the popover naming
the biggest memory hog, so you can quit it yourself. Non-destructive.

**2. Set a per-process ceiling.**
Pick a cap (e.g. 16–32 GB depending on your RAM) under _Flag any process
over_. Any single workload that balloons past it — a runaway build, a model
that loaded bigger than expected, an agent fan-out — gets flagged immediately.
This is your early warning that one process is about to eat the machine.

**3. Decide whether to arm the guardrail.**
_Offer help at critical pressure (asks before any kill)_ is **off by
default**. Turn it on if you run long workloads (overnight training,
multi-hour agent runs, "70B model on a transatlantic flight") where a freeze
costs you more than one app. When it is on and pressure hits *critical*,
DevPulse finds the cause and asks you what to do. It never kills without your
yes. If you do not answer in 2 minutes, it does nothing.

**4. Trust the protection tiers — but know what they do.**
- **System processes are never offered for a kill** (WindowServer,
  kernel_task, Finder…).
- **Editors and terminals are offered only as a last resort**: when one of
  them is itself the runaway and no other app is large enough to help. The
  dialog then says that it can hold unsaved work, and you decide.
- **Add your own untouchables** to the allowlist (_Never kill these_) for
  anything that must survive no matter what.

**5. Prefer pause for agent jobs (on by default).**
With _Pause agent jobs instead of killing them_ on, the guardrail's first move
at critical pressure is to SIGSTOP the heaviest agent job (a process a Claude
Code / Codex session started) instead of killing anything. The job keeps its
work; resume it from the popover or with `devpulse resume all`. A paused
process still holds its memory, but nothing touches it, so the kernel
compresses or swaps it out first, and its CPU is free at once. If pressure is
still critical after the cooldown, the guardrail pauses the next agent job,
or asks you about the largest app. _Pause instead of kill for everything
else_ pauses the largest process group too, with no question, because a pause
loses no work.

**What happens during an event.** DevPulse shows a _"Critical memory
pressure"_ dialog that names the cause and its size, with one button per
option (_Restart fseventsd_, _Quit &lt;app&gt;_ or _Kill &lt;process&gt;_, _Not Now_). It does
nothing until you click:
- **Quit** closes the app the normal way first, so it can save its state.
  If the app still runs after 10 seconds, DevPulse ends it.
- **Kill** (for a process that is not an app) sends SIGTERM, then SIGKILL
  after 2 seconds.
- **Not Now** keeps that target quiet for 30 minutes. No answer in
  2 minutes means DevPulse does nothing.

The guardrail waits 60 seconds between two prompts or actions. Every prompt,
answer and action goes to
`~/Library/Application Support/DevPulse/guardrail-log.txt`.

**Reading the popover banner.** When you're under pressure the header shows:
- 🛡️ _"Guardrail armed — ask to kill at critical pressure"_ + _"Likely target: …"_ (or _"Would pause agent job: …"_)
- 🛡️ _"Guardrail armed — auto-pause at critical pressure"_ — when _Pause instead of kill for everything else_ is on
- 🛡️ _"Guardrail: warn only"_ — the default; it will warn, not act
- 🛡️ red _"Guardrail armed — acting on critical pressure"_ — pressure is critical now
- a crossed shield if you've disabled it entirely

Tap the banner to jump straight to its settings.

## CLI for local AI agents

DevPulse ships a `devpulse` CLI from the same binary. After install, the build
script symlinks it into `/usr/local/bin` (or `~/.local/bin`). It's the same
intelligence the menu bar shows, but scriptable and JSON-emitting — designed
to be called by local AI models, coding agents, and shell scripts.

```bash
devpulse status                                  # human-readable summary
devpulse status --json                           # machine-readable
devpulse zombies --kill                          # reclaim orphaned dev procs
devpulse ai --before-load 42000 --auto-clean     # pre-flight + auto-reclaim
devpulse watch --interval 15                     # NDJSON stream
devpulse babysit --target-free-mb 8192 --json    # long-run watchdog
devpulse jobs                                    # heavy jobs per agent session
devpulse pause 11193 && devpulse resume all      # SIGSTOP / SIGCONT a job tree
devpulse budget --cpu 6 --mem 8G --wait          # admission check before heavy work
```

`status` and `watch` include battery — percent, AC state, time-to-empty,
low-power mode — so agents on battery can react before the OS does.

### Why this matters for local AI

Local models (Ollama, llama.cpp, MLX, LM Studio, LocalAI) compete for the
same RAM/VRAM as your IDE, browser, Docker, and zombie LSP servers. The
"will this 13B model load?" question is answered by *current* system state,
not the model file size. DevPulse already computes that state — the CLI
exposes it to the agents that need it.

**Pre-flight resource checks.** Before loading a model, an agent runs
`devpulse ai --before-load <SIZE_MB>` and branches on exit code:

```bash
if ! devpulse ai --before-load 8000; then
    devpulse zombies --kill
    devpulse clean --dry-run
fi
```

Exit codes are stable: `0` fits, `1` won't fit, `2` fits after unloading
idle models (names emitted on stdout), `3` tight. The JSON form includes
the unload candidates so agents can act without re-querying.

**Continuous self-tuning.** A long-running agent loop tails
`devpulse watch --json` (NDJSON, one snapshot per tick) and reacts to
`gpu.allocatedMB / gpu.ceilingMB > 0.9` by shrinking its KV cache or
evicting older context — instead of letting the OS swap and tank
inference latency.

**Long-run watchdog.** `devpulse babysit --target-free-mb 8192 --json`
runs as a background process during multi-hour workloads. It watches free
VRAM, battery, and swap; when pressure builds and there's something safe
to reclaim, it auto-cleans (unloads idle models) and
emits a `cleanup` NDJSON event your script can checkpoint on. Built for
the literal "70B model on an 11-hour transatlantic flight" workflow.
It reports zombie processes but kills them only when you pass `--kill`.

```bash
devpulse babysit --duration 660 --target-free-mb 8192 --json > flight.log &
ollama run llama3.3:70b < queue.txt
```

### Agent jobs, pause, and the resource budget

Coding agents start heavy background work through their shell tool — a
COLMAP reconstruction, a Gaussian-splat trainer, an ffmpeg encode — and when
two of them run at once the Mac crawls while the process list says only
"Python 712%". `devpulse jobs` says which session started what:

```
$ devpulse jobs
claude · splat-pipeline  (pid 83966)
   11193  python splat-sfm.py            712%    8.4 GB      12m  +2 children
   11240  brush_app                       96%    3.1 GB      40m  [matched by folder]
detached, parent unknown  (reparented to launchd; no session folder matches)
    4010  ffmpeg                          95%   97 MB      50m

5 agent sessions, 1 with heavy jobs · pause one: devpulse pause <pid>
```

Attribution is by parent-pid ancestry. A job that was `nohup`'d and
reparented to launchd has lost its parent; if its working folder is inside a
live session's folder it is attributed to that session and marked
`[matched by folder]` (JSON: `"attribution": "folder"`). Otherwise it is
listed as detached: whether an agent started it is unknowable after the fact.

`devpulse pause <pid|name>` stops a job and its children with SIGSTOP;
`devpulse resume <pid|name|all>` continues them. A name matches agent-job
labels (`splat-sfm`), process names (`python`) or app-family rows (`Chrome`).
System processes, terminals, editors, interactive shells, DevPulse and the
agent CLI itself are always skipped, and the output says why.

**Resource budget.** An agent calls `devpulse budget` before it starts
something heavy, and waits its turn instead of piling on:

```bash
devpulse budget [--cpu N] [--mem 8G] [--swap-max 80%|8G] [--idle 5m] \
                [--wait] [--timeout 2h] [--interval 30s] [--json]
```

| Check | Passes when |
|---|---|
| `--cpu N` | at least N cores are not busy over a 1-second sample |
| `--mem 8G` | free + reclaimable memory ≥ 8 GB |
| `--swap-max 80%` / `8G` | swap in use ≤ 80% of the swap files, or ≤ 8 GB |
| `--idle 5m` | no keyboard/mouse input for 5 minutes (HIDIdleTime) |
| _(always)_ | kernel memory pressure isn't critical; elevated pressure fails a `--mem` request |

Exit codes: `0` fits, `1` doesn't fit (the failing checks are printed, with
the heaviest agent jobs), `2` `--wait` timed out, `64` bad flags. With
`--wait` it re-checks every 30 s (`--interval`) and prints progress to stderr.

A shell job queue that runs one heavy step at a time, only when the Mac has
room:

```bash
#!/bin/zsh
# run-queue.sh — each job waits until 6 cores and 8 GB are free
for scene in lobby pool rooftop; do
  devpulse budget --cpu 6 --mem 8G --swap-max 80% --wait --timeout 2h || {
    echo "no room for $scene after 2h, skipping"; continue; }
  python heavy.py "$scene"
done
```

Or inline: `devpulse budget --cpu 6 --mem 8G --wait && python heavy.py`.
Overnight-only work adds `--idle 15m` so it starts once you've stepped away.

**Tool surface for coding agents.** Claude Code, Cursor, aider, [Goose](https://github.com/block/goose), and other
agents that already shell out can use `devpulse` as a tool: "free up RAM
before this build," "what's hogging memory in this project's directory,"
"kill stale dev servers for projects I'm not in." Single binary, stable
`--json` schema, no daemon.

**No telemetry, no cloud.** Everything stays local. The CLI is the same
process surface area as the GUI — no extra permissions, no network calls.

## Install

Download the latest DMG from [Releases](https://github.com/Gdewilde/devpulse/releases), open it, and drag DevPulse to Applications.

Or build from source:
```bash
git clone https://github.com/Gdewilde/devpulse.git
cd devpulse
bash build.sh
```

The build script installs the menu bar app to `/Applications/DevPulse.app`
and symlinks the CLI to `/usr/local/bin/devpulse` (or `~/.local/bin/devpulse`).

## Requirements

- macOS 14 Sonoma or later
- Apple Silicon or Intel

## How It Works

DevPulse is a native Swift app that runs in your menu bar. It uses:
- Darwin APIs for memory stats (no shell commands for core metrics)
- `kern.memorystatus_vm_pressure_level` sysctl + `DispatchSource` memory-pressure events for the guardrail
- Metal + IOKit for GPU/VRAM monitoring
- `ps` for process discovery and attribution
- AppleScript for Chrome tab counting and graceful quit
- `docker stats` for container memory
- Ollama HTTP API for model monitoring (`/api/ps`, `/api/generate`)
- `lsof` for port scanning and conflict detection
- GitHub API for update checks
- Local JSON storage for 7-day tracking (~30 KB)
- macOS notifications for alerts

**Footprint:** <30 MB RAM, <0.5% CPU.

## Development

```bash
# Build and install (dev mode, ad-hoc signing)
bash build.sh

# Release build (with Developer ID)
DEVELOPER_ID="Developer ID Application: ..." bash release.sh
```

Project structure:
```
DevPulse/Sources/
  DevPulseApp.swift        — App entry, status bar, popover, actions, update checker
  PopoverView.swift        — SwiftUI popover UI
  AppState.swift           — Observable state model
  MemoryStats.swift        — System memory via Darwin APIs, GPU via Metal/IOKit, SSD health
  TopProcesses.swift       — Process detection, grouping, Docker, Chrome, zombies
  RAMAdvisor.swift         — 7-day tracking, verdicts, "Can I Run AI Models?" database
  OllamaMonitor.swift      — Ollama API client, AI memory budget, smart advisor
  AppAlternatives.swift    — Lighter alternative recommendations engine
  PortMonitor.swift        — Port scanning, conflict detection, process attribution
  AutoOptimizer.swift      — Background optimization agent
  MemoryGuardrail.swift    — Anti swap-death: kernel pressure events, per-process ceiling, ask before any kill
  CleanupActions.swift     — Quick Clean, smart cleanup, dev artifact scanner
  SessionProfiles.swift    — Session profile detection, switching, learning
  Preferences.swift        — App preferences and settings storage
  ProfileSettingsView.swift — Settings panel UI
  TimelineStore.swift      — Memory timeline recording and event detection
```

## License

[Business Source License 1.1](https://mariadb.com/bsl11/) (BUSL-1.1). After the change date, the work is available under [MPL 2.0](https://www.mozilla.org/MPL/2.0/). See `LICENSE` for the full terms and parameters.
