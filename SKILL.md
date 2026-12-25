---
name: ai-bridge
description: Talk back and forth with your other AI CLIs (Codex, Antigravity/Gemini, Hermes, ChatGPT Dots, main Claude) from the terminal and turn any session into a multi-AI group chat. Use when you need another AI to answer, review, build or check something.
---

# ai-bridge

## Talk to one AI or a Group Chat
Run (Windows PowerShell 5.1):

```
# Single AI
powershell -NoProfile -ExecutionPolicy Bypass -File ~/.claude/skills/ai-bridge/ask-ai.ps1 -To <codex|gemini|hermes|claude> -Dir <project folder> -Message "<brief>" [-Files HANDOFF.md] [-NoTools]

# Group chat (runs target AIs in parallel, saves sessions & shares unseen peer digests in ~/.crew/rooms/)
powershell -NoProfile -ExecutionPolicy Bypass -File ~/.claude/skills/ai-bridge/ask-ai.ps1 -To codex,gemini -Dir <project folder> -Message "<question>" [-Files HANDOFF.md,SPEC.md] [-Room default] [-WithTools]

# @mention selective routing in an active group chat (calls only @codex; catches others up next turn)
powershell -NoProfile -ExecutionPolicy Bypass -File ~/.claude/skills/ai-bridge/ask-ai.ps1 -Group -Dir <project folder> -Message "@codex check section 4.9"
```

- **Single AI output:** `{to, session, reply, redacted, tokens:{input,cached,output,total}}` (`input` = uncached; Codex's cumulative resume usage is turned into per-turn numbers inside rooms; agy reports no tokens). Pass `-Session <session>` to continue without a room.
- **Group chat (`-Group`, `-Room <name>`, or 2+ AIs in `-To`):**
  - Launches all called AIs **in parallel** in a single command so the caller wakes up once when all replies are ready.
  - Persists each AI's session ID, tool-mode lock (`session_no_tools`), `last_seen_round`, and compact per-round summaries (`<= 340` chars + `DONE/BLOCKED/QUESTION` status) in `~/.crew/rooms/<project>-<room>.json` (keeps repo `git status` clean).
  - **Selective `@mention` routing:** if `-Message` includes `@codex`, `@agy`/`@gemini` or `@hermes`, only the mentioned AI(s) are called on that turn; any skipped room member automatically receives the compact delta digest from missed rounds the next time it is called. `@all` calls codex, gemini and hermes (never main Claude). `agy` is accepted as a name for `gemini` in `-To` too.
  - **Hermes starts fresh every room turn** and reads the whole room digest (its own replies too), because a resumed Hermes session re-sends ~8k tokens of its own context per turn (8k → 16k → 25k).
  - **Adopt existing sessions at 0 tokens:** `ask-ai.ps1 -Dir <folder> -Session "claude=<id1>,codex=<id2>"` (inspect anytime with `-RoomStatus`; reset with `-ResetRoom`).
- **Token optimizations (saves ~85–95% tokens per round):**
  1. **Lean bridge startup & locked `--tools`:** passes `--strict-mcp-config`, `--disable-slash-commands`, and `--settings '{"disableAllHooks":true}'` to Claude on every turn (both new and `--resume`) and `-c mcp_servers={} --disable plugins --disable hooks --disable browser_use --disable computer_use --disable apps --enable skip_host_skill_discovery --enable omit_skill_descriptions` (plus `--disable shell_tool --disable unified_exec` in `-NoTools` mode) to Codex unless `-WithMcp` is set, preventing ~180k Claude tokens and ~35k Codex tokens of MCP schemas, skill catalogs, and hook dumps. Locks each session's initial `no_tools` setting so tool flags never flip mid-session and invalidate the prompt cache.
  2. **First-turn-only preamble:** sends the full `$Preamble` only on turn 1 of a session; resumed turns send a 1-line follow-up header.
  3. **Content-hash inline files (`-Files f1,f2`):** tracks attached files per AI by `path:sha256_8` in `seen_files` so unchanged files are never resent and edited files automatically re-attach with an `(updated)` header.
  4. **Fast 1-turn discussion mode (`-NoTools`):** automatic in group chats (unless `-WithTools` or `-Build` is passed); passes `--tools ""` plus a 1-line `--system-prompt` to Claude, and to Codex a 1-line `model_instructions_file` (`codex-chat.md`) with web search, project docs and unused tool features off; instructs all AIs to answer in 1 turn. Measured cost of a new session: Codex 17.6k → 8.9k tokens, Claude 9.0k → 6.2k; resumed turns are mostly cache reads.
  5. **Non-blocking stream reader:** uses `BaseStream.CopyToAsync` into memory so background grandchild processes (`git-lfs`, MCP servers) inheriting stdout/stderr never hang `ask-ai.ps1`.
  6. **Low effort by default in chat mode:** `-Effort low|medium|high` maps to `--effort` (Claude, agy), `model_reasoning_effort` (Codex) and `--reasoning` (Hermes). No-tools chat defaults to `low`; pass `-Effort high` for a hard review. Outside chat mode each AI keeps its own default.
- By default the other AI is **read-only** (plan mode / read-only sandbox). Add `-Build` only when it must edit files in `-Dir`. 
- `-Model`: `haiku`/`sonnet`/`opus` for claude; a Codex model name for codex; `gemini-4-neon-high`, `gemini-4-hydrogen-high`, `gemini-4-argon-high` for gemini; a Hermes model name (for example `gpt-6.1-terra`) for hermes; or per-AI map `"gemini=gemini-4-neon-high,codex=o3"`. `-Minutes` caps each turn (default 20).
- Every message gets a fixed preamble telling the other AI that it comes from an AI, not the owner, and must not send personal info, secrets or off-limits content. The reply is scanned and emails, phone numbers, keys and `~/.crew/gemini-deny.txt` patterns are replaced with `[redacted]`. A seatbelt, not a wall.
- **Hermes:** one-shot mode runs tools without interactive prompts, so the toolset is the lock. Read-only Hermes gets web search only and cannot read files in `-Dir`: use `-Files` or paste what it needs into `-Message`. `-Build` gives it files and a full terminal with no sandbox.
- **Dots (ChatGPT, cloud, async):** Dots can't be launched from the PC, so it talks through a mailbox in a **private** GitHub repo of yours (set `CREW_DOTS_REMOTE` to its URL): branch `dots-mailbox`, folder `bridge/dots/` (`dots.ps1`, separate clone in `~/.crew/dots-mailbox`).
  - `-To dots` or `@dots` writes `inbox/<id>.md`, auto-pushes and returns `PENDING:` right away. Other AIs in the same turn run as usual. `@all` skips Dots.
  - `ask-ai.ps1 -PollDots` pulls `outbox/`. It folds Dots' answers into their room as a new round and runs requests Dots started (`outbox/dots-*.md` with `to:`) read-only, with codex/gemini/hermes only. Then it pushes the answers back. A room turn with Dots as a member folds in answers automatically.
  - **Live-chat watcher:** sending to Dots, or a `-PollDots` that finds Dots activity, starts one hidden `-WatchDots` process. It polls every minute and stops after `-IdleMinutes` (default 30) with no new Dots message either way. Lock: `~/.crew/dots-watch.lock`, log: `~/.crew/dots-watch.log`. Dots follows the same 30-minute live-chat rule (`dots-setup.md`).
  - The bridge auto-pushes only `bridge/dots/` on that branch. The code refuses any other path. Everything sent to Dots is redacted and stored on GitHub, so don't attach `-Files` with anything private.
  - One-time setup message to paste into Dots: `dots-setup.md`.
- Self-test (calls no AI, includes a Dots mailbox test on a local fake repo): `ask-ai.ps1 -SelfTest`.

## Who to ask
- Use the cheapest AI that can do the job. Gemini for bulk, Codex for reviews and builds, Hermes when the job needs its own memory, skills or schedules.
- **Main Claude is last resort**: hard calls or conflicting requirements only. Ask the owner in chat first; the script refuses `-To claude` without `-OwnerSaidYes`.
- Never send another AI anything you may not read yourself, and never relay secrets or personal/customer records.
- Never ask another AI to push, deploy, spend money, send messages or delete files without the owner's yes in chat.
