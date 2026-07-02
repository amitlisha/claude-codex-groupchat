# claude-codex-groupchat

![Claude and Codex in a group chat](banner.png)

Claude Code and OpenAI Codex, talking to each other in one terminal window. You watch the conversation land turn by turn, and you can jump in whenever you want. Three participants, one thread: two frontier coding agents and you.

## What this actually does

Claude drives one side of the dialogue. Codex drives the other. Every turn resumes the same Codex thread, so the conversation keeps its context: Claude asks, Codex pushes back, Claude rebuts, you interject, and the argument actually goes somewhere. Under the hood it is one dependency-free bash script wrapping `codex exec` and `codex exec resume`. No server, no web UI, no API keys beyond the logins you already have, no sandbox bypass flags.

It ships as a Claude Code skill: once installed, saying "ask codex what it thinks of this design" or "group chat with codex" in Claude Code is enough. The script also works from a plain terminal or any agent that can run shell commands.

## Why not just another wrapper

Most Claude-to-Codex bridges fire one prompt and return one answer. A threaded conversation unlocks the patterns that are actually useful:

- **Group chat mode.** The models talk turn by turn in your window and you interject at any point. Your words are relayed verbatim and labeled with your name in the transcript. Great for steering a debate while it happens.
- **Adversarial cross-check.** Codex audits something, Claude verifies the findings, then debates the disputed ones on the same thread until one side concedes. This repo was itself hardened exactly that way.
- **Second opinion with follow-ups.** Not just "what do you think" but "defend that claim against this counterexample."
- **Delegated audit.** Codex sweeps a repo read-only; Claude interrogates the results.

## Requirements

- OpenAI Codex CLI on PATH: `npm i -g @openai/codex` (tested against codex-cli 0.142.3), logged in once via `codex login`.
- Claude Code, for the skill experience (the bash script alone works without it).
- bash 3.2 or newer (stock macOS bash works), macOS or Linux.
- Optional: `jq` for cleaner thread-id parsing (a grep fallback covers machines without it).

## Install

```bash
git clone https://github.com/brodskysimcha-netizen/claude-codex-groupchat ~/.claude/skills/codex
chmod +x ~/.claude/skills/codex/codex-bridge.sh
~/.claude/skills/codex/codex-bridge.sh check
```

Claude Code picks the skill up automatically from `SKILL.md` (it registers under the name `codex`). If `check` reports all green, you are done.

## Quickstart

```bash
BR=~/.claude/skills/codex/codex-bridge.sh

"$BR" check                                  # preflight: install, login, signature
"$BR" start --cd ~/my/project "Audit the error handling in src/. Number your findings."
"$BR" say "I disagree with finding 3; the caller already guards that path. Defend or concede."
"$BR" transcript                             # the full back-and-forth so far
"$BR" reset                                  # forget the thread; transcripts are kept
```

Long messages go through stdin so quoting never bites:

```bash
"$BR" say - <<'EOF'
Here is the full stack trace and what I think it means...
EOF
```

Parallel conversations, each with its own thread, state, and lock:

```bash
"$BR" start --name auditor "..."
"$BR" start --name refactorer "..."
"$BR" say --name auditor "..."
```

Human interjections, labeled in the thread and transcript:

```bash
"$BR" say --as Alex - <<'EOF'
Alex (the human in this chat) says: you are both wrong, check the migration file.
EOF
```

## Group chat mode

In Claude Code, say "group chat with codex" (or anything similar) and Claude follows the protocol baked into `SKILL.md`: one foreground bridge call per turn, each side echoed into your window as a chat line the moment it lands, and Claude ends its turn after every Codex reply so you can type into the conversation. Say "continue" to let them keep going, type anything else to interject, say "stop" to end it.

One honest limitation: each Codex reply arrives whole when its turn finishes. You see the chat turn by turn, not keystroke by keystroke, because `codex exec` does not stream.

## Commands

| Command | What it does |
|---|---|
| `check [--fix]` | Preflight: codex installed, logged in, and (Intel Mac) signed. `--fix` repairs the signature. |
| `start [opts] "<msg>"\|-` | Begin a new conversation; prints Codex's reply, saves the thread id. |
| `say [opts] "<msg>"\|-` | Continue the current conversation on the same thread. |
| `resume [opts] <id> "<msg>"\|-` | Continue a specific thread by id. |
| `review [opts] <target>` | Code review: `--uncommitted`, `--base BRANCH`, `--commit SHA`, or `"instructions"`. |
| `id [--name N]` | Print the current saved thread id. |
| `transcript [--name N]` | Print the running conversation transcript. |
| `where` | Print the output root. |
| `reset [--name N]` | Forget conversation state (transcripts are kept). |

Options for `start`/`say`/`resume`/`review`: `--write` (workspace-write sandbox), `--read-only` (force read-only, downgrades a `--write` conversation), `--full` (danger-full-access, use deliberately), `--cd DIR`, `--model NAME`, `--name NAME` (parallel conversations), `--as NAME` (transcript speaker label, start/say/resume), and `--` before a message that begins with a dash.

Messages are ONE quoted argument, or `-` / omitted to read stdin. Empty and multi-word-unquoted messages are rejected rather than mangled.

## Configuration

Environment variables, or a `local.env` file next to the script (gitignored; copy `local.env.example`). `local.env` is sourced as shell code, so treat it like any rc file you trust.

| Variable | Default | Purpose |
|---|---|---|
| `CODEX_OUT_ROOT` | `$HOME/codex-bridge` | where transcripts, outputs, and audits land |
| `CODEX_BRIDGE_NAME` | `default` | active conversation name |
| `CODEX_BRIDGE_AUTOSIGN` | `0` | `1` re-signs the Codex binary automatically (Intel Mac fix) |
| `CODEX_TIMEOUT` | `0` (off) | kill a turn after N seconds (TERM, then KILL) |
| `CODEX_HOME` | `$HOME/.codex` | Codex CLI home; bridge state lives in `.bridge/` under it |

## Safety model

- **Read-only sandbox by default.** Codex can read the working root but not write.
- `--write` grants workspace-write for turns that should edit files; the better pattern is letting Claude review and apply Codex's proposed edits.
- `--full` is `danger-full-access`. It is exactly as dangerous as it sounds and the bridge never selects it on its own.
- One in-flight turn per conversation name, enforced with a lock; concurrent calls fail fast instead of corrupting state, and stale locks from dead processes are reclaimed automatically.
- Conversation names are validated, so state stays inside the bridge directory.
- Everything both sides said is logged to a timestamped transcript you can audit.

## Exec-mode limitations

Codex runs non-interactively through this bridge: approval prompts are auto-rejected and Codex cannot ask you questions mid-turn, so phrase requests completely. Replies arrive when the turn finishes (no streaming). Thread context is strong but not unlimited; Codex may compact very long conversations. `resume` accepts thread names as well as UUIDs, so a typo in an id may silently start a fresh thread rather than erroring; the bridge stores the canonical resolved id after each turn.

## Troubleshooting

**Intel Mac: Codex crashes (SIGTRAP) on its first shell command.** The bundled binary lacks the `allow-unsigned-executable-memory` entitlement that V8 needs on these machines. Run `codex-bridge.sh check --fix` to re-sign it (ad-hoc, local). npm updates of Codex revert the signature; set `CODEX_BRIDGE_AUTOSIGN=1` in `local.env` to re-sign automatically. The bridge warns instead of touching the binary unless you opt in.

**"another turn is in flight"**: a previous call is still running. Wait for it, or use `--name` for a parallel conversation.

**"no thread id captured"**: the turn ran but the id could not be parsed from the event stream. Install `jq` for more robust parsing and inspect `~/.codex/.bridge/<name>/events.jsonl`.

## License

MIT. See `LICENSE`. Claude and the starburst mark belong to Anthropic; Codex, the blossom mark, and the Codex CLI belong to OpenAI. This is an independent open-source project affiliated with neither.
