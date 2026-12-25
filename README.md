# ai-bridge

Send one message to several AI CLIs (Claude, Codex, Antigravity/Gemini, Hermes) in parallel, with persistent
group-chat rooms, `@mention` routing, secret redaction on replies and token-saving defaults.
ChatGPT Dots can join through a mailbox in a private GitHub repo.

## Needs
- Windows with PowerShell 5.1, and git
- The CLIs you want to talk to, installed and signed in (`claude`, `codex`, `agy`, `hermes`)

## Install
```
git clone https://github.com/RudraAstrian/ai-bridge "$HOME/.claude/skills/ai-bridge"
```

## Use
```
powershell -NoProfile -ExecutionPolicy Bypass -File ask-ai.ps1 -To codex,gemini -Dir <project folder> -Message "<question>"
powershell -NoProfile -ExecutionPolicy Bypass -File ask-ai.ps1 -SelfTest
```
Full options are in [SKILL.md](SKILL.md).

## Settings (environment variables)
| Name | What for |
|---|---|
| `CREW_DOTS_REMOTE` | URL of a **private** repo used as the Dots mailbox (see [dots-setup.md](dots-setup.md)) |
| `CREW_PROJECTS_ROOT` | Folder whose subfolders Dots may ask questions about |
| `CREW_GEMINI_DENY` | File of extra regex patterns to redact (default `~/.crew/gemini-deny.txt`) |

## Safety
Other AIs run read-only unless you pass `-Build`. Redaction is a seatbelt, not a wall: don't attach private files.

## License
[Apache 2.0](LICENSE). If you share it or build on it, keep the [NOTICE](NOTICE) credit.
