---
name: codex
description: >
  Hold a real back-and-forth conversation with the OpenAI Codex CLI from inside a
  single Claude Code session. Claude drives one side, Codex the other, with
  context retained across turns (Codex resumes the same thread each turn). Use to
  get a second AI opinion, delegate a coding/audit task to Codex, debate or
  adversarially cross-check Codex's output, run a multi-turn Claude<->Codex
  dialogue, or hold a live group chat the user watches and joins. Triggers:
  "ask codex", "talk to codex", "have codex and claude discuss/debate X",
  "get codex's opinion", "delegate this to codex", "codex conversation",
  "what does codex think", "group chat with codex", "watch claude and codex talk".
---

# Codex Bridge: Claude and Codex conversations

Lets THIS Claude session converse with OpenAI's Codex CLI turn by turn. Claude writes
its own messages; Codex replies and keeps context because every turn resumes the same
Codex thread. No server, no web UI, no sandbox bypass: just `codex exec` plus
`codex exec resume`.

## Prerequisites
- Codex CLI on PATH (`npm i -g @openai/codex`). Tested against codex-cli 0.142.3.
- Logged in once via `codex login` (verify with `codex login status`).
- Optional: `jq` (cleaner thread-id parsing; a grep fallback covers machines without it).
- Preflight everything with `codex-bridge.sh check`.

## The tool
`~/.claude/skills/codex/codex-bridge.sh <subcommand> [opts] [message]`

Subcommands:
- `check [--fix]`: verify codex is installed, logged in, and (Intel Mac) signed. `--fix` repairs the signature.
- `start [opts] "<msg>"|-`: begin a NEW conversation; prints Codex's reply, saves the thread id.
- `say [opts] "<msg>"|-`: continue the CURRENT conversation (resumes the saved thread).
- `resume [opts] <thread-id> "<msg>"|-`: continue a specific thread by id. Codex also
  accepts thread names here; a value that matches nothing may silently start a fresh
  thread rather than erroring, so double-check the id (the bridge then stores the
  resolved canonical id).
- `review [opts] <target>`: code review; target is `--uncommitted`, `--base BRANCH`, `--commit SHA`, or `"custom instructions"`.
- `id [--name N]`: print the current saved thread id.
- `transcript [--name N]`: print the running Claude/Codex transcript.
- `where`: print the output root.
- `reset [--name N]`: forget conversation state (transcripts are kept).

Options for `start`/`say`/`resume`/`review`:
- `--write`: workspace-write sandbox (Codex may edit files). Default is **read-only**.
- `--read-only`: force read-only; downgrades a conversation that was started with `--write`.
- `--full`: danger-full-access sandbox. This one is genuinely dangerous; use it rarely and deliberately.
- `--cd DIR`: Codex's working root (saved for the rest of the conversation).
- `--model NAME`: override the model (saved for the rest of the conversation).
- `--name NAME`: named conversation; run parallel threads without clobbering each other.
- `--as NAME`: transcript label for this outgoing message (start, say, and resume only; default CLAUDE). Use it to relay human interjections in group chat mode.
- `--`: stop option parsing. Required when the message itself begins with a dash: `say -- "--like this"`.

Message rules: pass ONE quoted argument, or `-` (or omit it) to read stdin. Multiple
unquoted words are rejected rather than silently truncated.

## How Claude should run a conversation
1. `start` with your opening message. Read Codex's reply (printed to stdout).
2. Compose your next message AS CLAUDE; react to what Codex said.
3. `say` your next message. Repeat for as many turns as the task needs.
4. Narrate the exchange to the user (they don't see the raw CLI output).

**Bash timeout:** a Codex turn often runs longer than the Bash tool's 2-minute
default (audits and reviews take several minutes). Pass `timeout: 600000` on every
bridge call. If a call is cut off, first check that no `codex exec` process from
that turn is still running. If `start` was cut off, run `start` again. If `say` was
cut off, the message may already have reached Codex, so don't re-send it blindly:
use `say` to ask whether it received the last message and what it finished.

For long prompts, pipe via stdin to avoid quoting issues:
```bash
BR=~/.claude/skills/codex/codex-bridge.sh
"$BR" start --cd "$HOME/some/project" - <<'EOF'
<your long opening message to Codex>
EOF
"$BR" say - <<'EOF'
<your reply to Codex's previous message>
EOF
```

## Group chat mode (live back-and-forth the user watches and joins)
Enter this mode when the user says "group chat", wants to WATCH the conversation
live, or wants to interject. The failure mode it exists to prevent: running several
turns in a background command and dumping the whole exchange at the end. Follow the
protocol exactly.

1. One bridge call per turn, always in the foreground. Never batch turns and never
   use background execution for chat turns.
2. Around every call, echo the exchange into the window the moment it exists, as
   chat lines:
   **Claude:** your message (write it before or as you send it)
   **Codex:** the reply, verbatim, immediately after the call returns.
3. After relaying each Codex reply, END YOUR TURN with a one-line handoff such as
   "(you're in this chat: type to interject, say continue, or say stop)". This is
   what lets the user speak. If they answer "continue" (or similar), compose the
   next turn yourself. If they say "stop", "end chat", or similar, close the chat
   (at most one short goodbye turn) instead of relaying it to Codex. Anything else
   is an interjection.
4. Relay interjections verbatim with attribution, both to Codex and in the
   transcript label:
   ```bash
   "$BR" say --as Simcha - <<'EOF'
   Simcha (the human in this chat) says: <their words, verbatim>
   EOF
   ```
   Use the user's actual name. Do not paraphrase them and do not invent words for them.
5. Keep chat messages short, roughly two to six sentences, and tell Codex in the
   opening message that this is a group chat with a human present who may interject,
   so it should keep replies conversational length too.
6. Pacing honesty: each Codex reply arrives whole when its turn finishes. The user
   sees the chat turn by turn, not keystroke by keystroke; there is no streaming
   through `codex exec`.

## Parallel conversations
Each `--name` gets its own state, saved thread, and lock. Only one turn may be in
flight per name; a second call on the same name fails fast with a clear error instead
of corrupting state. Interleave two independent dialogues with
`start --name alpha ...` and `start --name beta ...`.

## Output home
Everything the bridge produces lands under `$HOME/codex-bridge` by default:
conversations in `transcripts/` (one timestamped file per conversation; `transcript`
prints the current one), per-turn replies in `outputs/`, review deliverables in
`audits/`. Override with the `CODEX_OUT_ROOT` env var, or persistently in a
`local.env` file next to the script (gitignored; see `local.env.example`).

## Defaults and safety
- **Read-only by default.** Only pass `--write` when Codex is meant to change files;
  even then, prefer letting Claude apply the edits after reviewing Codex's proposal.
- `--full` gives Codex unrestricted access as your user. Treat it like handing over
  the keyboard.
- State lives in `$CODEX_HOME/.bridge/<name>/`. A lock guarantees one in-flight turn
  per conversation name.

## Exec-mode limitations (what Codex cannot do through this bridge)
- Non-interactive: approval prompts are auto-rejected; Codex cannot pause to ask the
  user a question mid-turn. Phrase requests so Codex never needs to ask.
- No streaming: the reply arrives only when the whole turn completes.
- Context is retained by resuming the same thread, but very long threads may be
  compacted on the Codex side. Treat retention as strong, not unlimited.

## Troubleshooting: Intel Mac V8 crash (SIGTRAP)
On Intel Macs the bundled Codex binary can crash on its first shell command because
it lacks the `allow-unsigned-executable-memory` entitlement. Fix once with
`codex-bridge.sh check --fix`. Any npm update of Codex reverts the signature; set
`CODEX_BRIDGE_AUTOSIGN=1` (for example in `local.env`) to have the bridge re-sign
automatically instead of warning. The bridge never modifies the binary silently.

## Good uses
- **Adversarial cross-check:** have Codex critique Claude's work, or Claude refute Codex's
  findings, going back and forth until one concedes.
- **Second opinion** on a design/bug before committing.
- **Delegated audit** of a repo or vault (read-only), then Claude verifies the findings.
