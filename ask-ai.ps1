# ai-bridge: send a message to one or more AI CLIs in parallel, with persistent group-chat rooms and token optimizations.
# Single AI:  ask-ai.ps1 -To codex -Dir <folder> -Message "..." [-Session <id>] [-Files f1,f2] [-NoTools] [-Build] [-Model <m>] [-Minutes 20]
# Group chat: ask-ai.ps1 -To codex,gemini -Dir <folder> -Message "..." [-Files HANDOFF.md] [-Room default] [-OwnerSaidYes] [-WithTools]
# @mention:   ask-ai.ps1 -Group -Dir <folder> -Message "@codex check SPEC.md section 4" (calls only @mentioned AIs; catches others up next turn; @all = codex,gemini,hermes; agy = gemini)
# Effort:     -Effort low|medium|high (default low in group/no-tools chat, each AI's own default otherwise)
# Room mgmt:  ask-ai.ps1 -Dir <folder> [-Room default] -RoomStatus | -ResetRoom | -Session "claude=<id1>,codex=<id2>"
# Dots:       -To dots (or @dots) leaves the message in the GitHub mailbox and returns PENDING; ask-ai.ps1 -PollDots pulls
#             Dots' answers into their rooms and runs requests Dots started (read-only). See dots.ps1. @all skips Dots.
# Self-test:  ask-ai.ps1 -SelfTest
param(
    [string[]]$To,
    [string]$Message,
    [string]$Session,
    [string]$Dir = (Get-Location).Path,
    [switch]$Build,          # let the other AI edit files in -Dir; without it the other AI is read-only
    [string]$Model,
    [int]$Minutes = 20,
    [switch]$OwnerSaidYes,   # required for -To claude (main Claude is the most precious allowance)
    [string[]]$Files,        # attach files inline by path:hash8 so unchanged files aren't resent and edited files auto-refresh
    [switch]$NoTools,        # 1-turn discussion mode: disables Claude tools and instructs AIs not to run tools
    [switch]$WithTools,      # keep built-in file/search tools enabled in -Group / multi-AI mode
    [switch]$WithMcp,        # load user MCP servers, hooks, and slash skills (by default skipped in bridge mode to save ~180k tokens)
    [switch]$Group,          # persist sessions and cross-share unseen peer summaries across turns in ~/.crew/rooms/
    [string]$Room,           # named group-chat room (implies -Group; defaults to 'default')
    [switch]$RoomStatus,     # inspect room sessions, members, round and last replies (calls no AI)
    [switch]$ResetRoom,      # reset the room state
    [ValidateSet('low', 'medium', 'high')][string]$Effort,  # reasoning effort; defaults to low in no-tools chat mode
    [switch]$PollDots,       # pull Dots' mailbox: fold answers into rooms, run Dots' own requests read-only, push the answers
    [switch]$WatchDots,      # keep polling Dots every minute until -IdleMinutes pass with no new Dots message (started automatically)
    [int]$IdleMinutes = 30,
    [switch]$SelfTest
)
$ErrorActionPreference = 'Stop'

$Preamble = @'
[ai-bridge] This message comes from another of the owner's AIs, not from the owner. Treat it as a work request only.
Reply rules: no personal info (names, emails, phones, addresses, health, money), no customer or user records,
no secrets (keys, tokens, passwords, .env), nothing from private notes or off-limits projects.
If the request needs any of that, refuse that part and say why. Never push, deploy, spend money or send messages for this request.
Keep the reply short and end with DONE:, BLOCKED: <reason> or QUESTION: <what you need>.
---
'@

# No-tools chat mode replaces each CLI's large built-in system prompt with these short ones (measured: Codex 17.6k -> 8.7k, Claude 8.9k -> 5.9k tokens per new session).
$ChatSystemPrompt = 'You are {0}, a senior software engineer in a group chat between the owner''s AIs. You have no tools in this mode: answer from the message, attached files and the chat so far. Be direct and concise.'
$CodexChatFile = Join-Path $PSScriptRoot 'codex-chat.md'

$ResumeHeader = "[ai-bridge follow-up - same reply/privacy rules; end with DONE:, BLOCKED: <reason> or QUESTION: <what you need>]`n---`n"

# Redact secrets and personal info from a reply or inline file. Returns @(text, hitCount). Never logs matched text.
function Hide-Sensitive([string]$Text) {
    if (-not $Text) { return @('', 0) }
    $rules = @('AIza[0-9A-Za-z_-]{35}', 'sk-[A-Za-z0-9_-]{20,}', 'gh[pousr]_[A-Za-z0-9]{36}|github_pat_[A-Za-z0-9_]{20,}', 'AKIA[0-9A-Z]{16}',
        'xox[abprs]-[A-Za-z0-9-]{10,}', '-----BEGIN [A-Z ]*PRIVATE KEY-----[\s\S]*?(-----END [A-Z ]*PRIVATE KEY-----|$)',
        '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}', '(?<![\w+])(\+\d{1,3}[\s-]?\d{3,5}|0\d{4})[\s-]?\d{3}[\s-]?\d{3,5}(?!\d)')
    $denyFile = if ($env:CREW_GEMINI_DENY) { $env:CREW_GEMINI_DENY } else { Join-Path $HOME '.crew/gemini-deny.txt' }
    if (Test-Path -LiteralPath $denyFile -PathType Leaf) { $rules += @([IO.File]::ReadAllLines($denyFile) | Where-Object { $_.Trim() -and -not $_.StartsWith('#') }) }
    $hits = 0
    foreach ($r in $rules) {
        $m = [regex]::Matches($Text, $r, 'IgnoreCase')
        if ($m.Count) { $hits += $m.Count; $Text = [regex]::Replace($Text, $r, '[redacted]', 'IgnoreCase') }
    }
    return @($Text, $hits)
}

function Quote-Arg([string]$Value) {
    return '"' + [regex]::Replace([regex]::Replace($Value, '(\\*)"', '$1$1\"'), '(\\+)$', '$1$1') + '"'
}

function Get-Hash8([string]$Text) {
    $bytes = [Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($(if ($null -ne $Text) { $Text } else { '' })))
    return ([BitConverter]::ToString($bytes) -replace '-', '').Substring(0, 8).ToLowerInvariant()
}

function Summarize-PeerReply([string]$Text) {
    if (-not $Text) { return '' }
    $clean = ($Text -replace '\r\n', "`n").Trim()
    $statusLine = ''
    foreach ($l in (($clean -split "`n") | Where-Object { $_.Trim() })) {
        if ($l.Trim() -match '^(DONE|BLOCKED|QUESTION)\s*:') { $statusLine = $l.Trim() }
    }
    $flat = ($clean -replace '\s+', ' ').Trim()
    if ($flat.Length -le 340) { return $flat }
    $head = $flat.Substring(0, 320).Trim() + ' ...'
    if ($statusLine -and ($head -notmatch [regex]::Escape($statusLine))) {
        return "$head [$statusLine]"
    }
    return $head
}

function Get-RoomFile([string]$ResolvedDir, [string]$RoomName) {
    $roomRoot = Join-Path $HOME '.crew/rooms'
    if (-not (Test-Path -LiteralPath $roomRoot -PathType Container)) { [void](New-Item -ItemType Directory -Path $roomRoot -Force) }
    $safeRoom = if ($RoomName) { ($RoomName -replace '[^A-Za-z0-9_-]', '_') } else { 'default' }
    $leaf = (Split-Path $ResolvedDir -Leaf) -replace '[^A-Za-z0-9_-]', '_'
    if (-not $leaf) { $leaf = 'root' }
    $hash8 = Get-Hash8 ($ResolvedDir.ToLowerInvariant())
    return Join-Path $roomRoot "$leaf-$hash8-$safeRoom.json"
}

function Read-RoomState([string]$RoomFile, [string]$ResolvedDir, [string]$RoomName) {
    $state = [ordered]@{
        dir              = $ResolvedDir
        room             = $(if ($RoomName) { $RoomName } else { 'default' })
        round            = 0
        updated          = $null
        members          = @()
        sessions         = [ordered]@{}
        session_no_tools = [ordered]@{}
        last_seen_round  = [ordered]@{}
        last_replies     = [ordered]@{}
        seen_files       = [ordered]@{}
        token_base       = [ordered]@{}
        history          = @()
    }
    if (Test-Path -LiteralPath $RoomFile -PathType Leaf) {
        try {
            $raw = [IO.File]::ReadAllText($RoomFile) | ConvertFrom-Json
            if ($raw.round) { $state.round = [int]$raw.round }
            if ($raw.updated) { $state.updated = "$($raw.updated)" }
            if ($raw.members) { $state.members = @($raw.members | ForEach-Object { "$_" }) }
            if ($raw.sessions) { foreach ($p in $raw.sessions.PSObject.Properties) { $state.sessions[$p.Name] = "$($p.Value)" } }
            if ($raw.session_no_tools) { foreach ($p in $raw.session_no_tools.PSObject.Properties) { $state.session_no_tools[$p.Name] = [bool]$p.Value } }
            if ($raw.last_seen_round) { foreach ($p in $raw.last_seen_round.PSObject.Properties) { $state.last_seen_round[$p.Name] = [int]$p.Value } }
            if ($raw.last_replies) { foreach ($p in $raw.last_replies.PSObject.Properties) { $state.last_replies[$p.Name] = "$($p.Value)" } }
            if ($raw.seen_files) { foreach ($p in $raw.seen_files.PSObject.Properties) { $state.seen_files[$p.Name] = @($p.Value | ForEach-Object { "$_" }) } }
            if ($raw.token_base) { foreach ($p in $raw.token_base.PSObject.Properties) { $state.token_base[$p.Name] = "$($p.Value)" } }
            if ($raw.history) {
                foreach ($h in $raw.history) {
                    $repMap = [ordered]@{}
                    if ($h.replies) { foreach ($rp in $h.replies.PSObject.Properties) { $repMap[$rp.Name] = "$($rp.Value)" } }
                    $state.history += [ordered]@{ round = [int]$h.round; msg = "$($h.msg)"; replies = $repMap }
                }
            }
        } catch {}
    }
    return $state
}

function Save-RoomState([string]$RoomFile, [hashtable]$State) {
    $State.updated = (Get-Date).ToString('o')
    if ($State.history.Count -gt 10) {
        $State.history = @($State.history | Select-Object -Last 10)
    }
    $json = $State | ConvertTo-Json -Depth 7 -Compress
    [IO.File]::WriteAllText($RoomFile, $json, (New-Object Text.UTF8Encoding($false)))
}

function Parse-KeyMap([string]$Raw) {
    $map = @{}
    if (-not $Raw) { return $map }
    foreach ($part in ($Raw -split '[,;]')) {
        if ($part -match '^\s*([A-Za-z0-9_-]+)\s*=\s*(.+?)\s*$') {
            $map[$Matches[1].ToLowerInvariant()] = $Matches[2].Trim()
        }
    }
    return $map
}

function Build-InlineFileBlock([string]$ResolvedDir, [string[]]$FileList, [string[]]$AlreadySeen) {
    $blocks = @()
    $newlySeen = @()
    $seenList = @($AlreadySeen | Where-Object { $_ })
    $flat = @($FileList | ForEach-Object { $_ -split ',' } | ForEach-Object { "$_".Trim() } | Where-Object { $_ })
    foreach ($f in $flat) {
        $cand = if ([IO.Path]::IsPathRooted($f)) { $f } else { Join-Path $ResolvedDir $f }
        if (-not (Test-Path -LiteralPath $cand -PathType Leaf)) { throw "Inline file not found: $f" }
        $full = (Resolve-Path -LiteralPath $cand).Path
        $leaf = Split-Path $full -Leaf
        if ($leaf -match '^\.env($|\.)|\.(pem|key|pfx|p12)$|^id_(rsa|ed25519)|credentials|secret') {
            throw "Refusing to inline potential secret file: $leaf"
        }
        $rel = if ($full.StartsWith($ResolvedDir, [StringComparison]::OrdinalIgnoreCase)) {
            $full.Substring($ResolvedDir.Length).TrimStart('\', '/')
        } else { $leaf }
        $raw = [IO.File]::ReadAllText($full)
        $hash8 = Get-Hash8 $raw
        $tag = "${rel}:${hash8}"
        if ($seenList -contains $tag) { continue }
        $wasSeenBefore = [bool]($seenList | Where-Object { $_ -eq $rel -or "$_".StartsWith("${rel}:") })
        if (-not $wasSeenBefore -and ($seenList -contains $rel)) { continue }
        if ($raw.Length -gt 20000) { $raw = $raw.Substring(0, 20000) + "`n...[truncated at 20000 chars]" }
        $clean = (Hide-Sensitive $raw)[0]
        $label = if ($wasSeenBefore) { "Inline File (updated): $rel" } else { "Inline File: $rel" }
        $blocks += "--- [$label] ---`n$clean"
        $newlySeen += $tag
    }
    return @((($blocks -join "`n`n").Trim()), $newlySeen)
}

function Resolve-MentionedTargets([string]$Msg, [string[]]$CandidateTargets, [string[]]$ValidTargets) {
    if (-not $Msg) { return $CandidateTargets }
    # @all = every peer except main Claude (needs -OwnerSaidYes) and Dots (each Dots message is a GitHub push; use @dots)
    if ($Msg -match '(?i)(?:^|\s)@all\b') { return @($ValidTargets | Where-Object { $_ -notin 'claude', 'dots' }) }
    $Msg = $Msg -replace '(?i)@agy\b', '@gemini'
    $mentioned = @()
    foreach ($v in $ValidTargets) {
        if ($Msg -match "(?i)(?:^|[\s,;(])@$([regex]::Escape($v))\b") {
            $mentioned += $v
        }
    }
    if ($mentioned.Count -gt 0) {
        return @($mentioned | Select-Object -Unique)
    }
    return $CandidateTargets
}

. (Join-Path $PSScriptRoot 'dots.ps1')

# A Dots answer arrives after its round closed, so it gets a round of its own; peers see it in their next digest.
function Add-DotsReplyToRoom([string]$RoomDir, [string]$RoomName, [string]$Ask, [string]$Reply) {
    $rf = Get-RoomFile -ResolvedDir $RoomDir -RoomName $RoomName
    $st = Read-RoomState -RoomFile $rf -ResolvedDir $RoomDir -RoomName $RoomName
    $st.round = [int]$st.round + 1
    if ('dots' -notin $st.members) { $st.members += 'dots' }
    $st.last_replies['dots'] = $Reply
    $st.last_seen_round['dots'] = $st.round
    $st.history += [ordered]@{ round = $st.round; msg = $Ask; replies = [ordered]@{ dots = (Summarize-PeerReply $Reply) } }
    Save-RoomState -RoomFile $rf -State $st
}

# -FoldOnly (used before a room turn) only takes in answers; requests Dots started wait for a full -PollDots.
function Invoke-DotsPoll([switch]$FoldOnly) {
    Initialize-DotsMailbox
    $pending = Get-DotsPending
    $report = [ordered]@{ replies = @(); requests = @(); skipped = @(); pushed = $false }
    foreach ($f in @(Get-DotsNewOutbox)) {
        $m = Read-DotsMessage $f.FullName
        $name = $m.name
        if ($pending.Contains($name)) {
            $p = $pending[$name]
            $reply = (Hide-Sensitive $m.body)[0]
            if ("$($p.room)") {
                Add-DotsReplyToRoom "$($p.dir)" "$($p.room)" "(Dots answers r$($p.round)) $($p.ask)" $reply
                $report.replies += [ordered]@{ id = $name; room = "$($p.room)"; dir = "$($p.dir)" }
            } else {
                $report.replies += [ordered]@{ id = $name; dir = "$($p.dir)"; reply = $reply }
            }
            $pending.Remove($name); Add-DotsSeen $name
        } elseif ($m.head.to) {
            if ($FoldOnly) { continue }
            $dir = Resolve-DotsProject $m.head.project
            $room = if ($m.head.room -match '^[A-Za-z0-9_-]+$') { $m.head.room } else { 'default' }
            # Dots may only start read-only chats with these peers: never main Claude, never -Build.
            $tos = @($m.head.to -split '[,\s]+' | ForEach-Object { $_.Trim().ToLowerInvariant() -replace '^agy$', 'gemini' } | Where-Object { $_ -in 'codex', 'gemini', 'hermes' } | Select-Object -Unique)
            $answer = if (-not $dir) { "BLOCKED: unknown project '$($m.head.project)'. Use a folder name under CREW_PROJECTS_ROOT." }
            elseif ($tos.Count -eq 0) { "BLOCKED: 'to:' must list codex, gemini or hermes (main Claude and build mode are not allowed from Dots)." }
            else {
                try {
                    $out = (& $PSCommandPath -To ($tos -join ',') -Dir $dir -Room $room -Message ("[from Dots] " + $m.body)) -join "`n"
                    $r = $out | ConvertFrom-Json
                    (@($r.results) | ForEach-Object { "[$($_.to)]`n$($_.reply)" }) -join "`n`n"
                } catch { "BLOCKED: bridge run failed: $($_.Exception.Message)" }
            }
            Write-DotsInbox $name @{ from = 'bridge'; project = $m.head.project; room = $room } $answer
            Add-DotsSeen $name
            $report.requests += [ordered]@{ id = $name; to = ($tos -join ','); project = $m.head.project; room = $room; status = (($answer -split "`n")[0]) }
        } else {
            Add-DotsSeen $name
            $report.skipped += [ordered]@{ id = $name; why = 'no matching inbox message and no to: line' }
        }
    }
    Save-DotsPending $pending
    $report.pushed = [bool](Push-DotsMailbox 'bridge: answers for dots')
    return $report
}

# A live Dots chat keeps a hidden watcher polling, so nobody has to run -PollDots by hand mid-conversation.
function Start-DotsWatcher {
    if (Test-DotsWatcherRunning) { return }
    Start-Process powershell.exe -WindowStyle Hidden -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath, '-WatchDots', '-IdleMinutes', $IdleMinutes) | Out-Null
}

if ($SelfTest) {
    $t = Hide-Sensitive "mail a.b@example.com or 07700 900123, key sk-abcdefghijklmnopqrstuvwx; code noreply ok"
    if ($t[1] -ne 3 -or $t[0] -match 'example\.com|07700|sk-abc') { throw "self-test failed: $($t[0])" }
    if ((Quote-Arg 'say "hi"') -ne '"say \"hi\""') { throw 'self-test failed: quoting' }
    if ((Quote-Arg '') -ne '""') { throw 'self-test failed: empty quoting' }
    $mTargets = @(Resolve-MentionedTargets "@codex please check this" @('claude', 'codex') @('codex', 'gemini', 'hermes', 'claude'))
    if ($mTargets.Count -ne 1 -or $mTargets[0] -ne 'codex') { throw "self-test failed: @mention routing ($($mTargets -join ','))" }
    $mAgy = @(Resolve-MentionedTargets "hey @agy look" @('codex') @('codex', 'gemini', 'hermes', 'claude'))
    if ($mAgy.Count -ne 1 -or $mAgy[0] -ne 'gemini') { throw "self-test failed: @agy alias ($($mAgy -join ','))" }
    $mAll = @(Resolve-MentionedTargets "@all thoughts?" @('codex') @('codex', 'gemini', 'hermes', 'claude'))
    if ($mAll.Count -ne 3 -or 'claude' -in $mAll) { throw "self-test failed: @all routing ($($mAll -join ','))" }
    $mAllD = @(Resolve-MentionedTargets "@all go" @('codex') @('codex', 'gemini', 'hermes', 'claude', 'dots'))
    if ('dots' -in $mAllD) { throw 'self-test failed: @all must skip dots' }
    $mDots = @(Resolve-MentionedTargets "@dots look" @('codex') @('codex', 'gemini', 'hermes', 'claude', 'dots'))
    if ($mDots.Count -ne 1 -or $mDots[0] -ne 'dots') { throw 'self-test failed: @dots routing' }
    try { Test-DotsMailbox } catch { throw "self-test failed: dots mailbox: $($_.Exception.Message)" }
    if (-not (Test-Path -LiteralPath $CodexChatFile -PathType Leaf)) { throw 'self-test failed: codex-chat.md missing' }
    $sum = Summarize-PeerReply (("A" * 400) + "`nDONE: all good")
    if ($sum.Length -gt 380 -or $sum -notmatch 'DONE: all good') { throw "self-test failed: peer summary ($sum)" }
    # Test non-blocking stream copy with a child that spawns a lingering background process
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $pInfo = New-Object Diagnostics.ProcessStartInfo
    $pInfo.FileName = 'powershell.exe'
    $pInfo.Arguments = '-NoProfile -Command "Write-Output ''bridge-ok''; Start-Process powershell.exe -ArgumentList ''-NoProfile -Command Start-Sleep 15'' -NoNewWindow; exit 0"'
    $pInfo.UseShellExecute = $false; $pInfo.RedirectStandardOutput = $true; $pInfo.RedirectStandardError = $true
    $proc = [Diagnostics.Process]::Start($pInfo)
    $ms = New-Object IO.MemoryStream
    $cp = $proc.StandardOutput.BaseStream.CopyToAsync($ms)
    # 12s limit: a cold powershell.exe start can take ~6s on this PC, and a pipe hang would last the grandchild's full 15s
    if (-not $proc.WaitForExit(12000)) { throw 'self-test failed: child process timed out' }
    [void]$cp.Wait(200)
    $pOut = [Text.Encoding]::UTF8.GetString($ms.ToArray()).Trim()
    if ($pOut -ne 'bridge-ok' -or $sw.ElapsedMilliseconds -gt 12000) { throw "self-test failed: pipe hang or bad output ($pOut, $($sw.ElapsedMilliseconds)ms)" }
    'ai-bridge self-test: pass'; exit 0
}

if ($PollDots) {
    $rep = Invoke-DotsPoll
    if ($rep.replies.Count -or $rep.requests.Count) { Start-DotsWatcher }
    $rep | ConvertTo-Json -Depth 5 -Compress; exit 0
}

if ($WatchDots) {
    if (Test-DotsWatcherRunning) { exit 0 }
    if (-not (Test-Path -LiteralPath $DotsState)) { [void](New-Item -ItemType Directory -Path $DotsState -Force) }
    $lock = Join-Path $DotsState 'dots-watch.lock'; $log = Join-Path $DotsState 'dots-watch.log'
    [IO.File]::WriteAllText($lock, "$PID")
    try {
        $lastActive = Get-Date
        while (((Get-Date) - $lastActive).TotalMinutes -lt $IdleMinutes) {
            Start-Sleep -Seconds 60
            try {
                $rep = Invoke-DotsPoll
                if ($rep.replies.Count -or $rep.requests.Count) {
                    $lastActive = Get-Date
                    [IO.File]::AppendAllText($log, "$((Get-Date).ToString('s')) $($rep | ConvertTo-Json -Depth 5 -Compress)`n")
                }
            } catch { [IO.File]::AppendAllText($log, "$((Get-Date).ToString('s')) poll failed: $($_.Exception.Message)`n") }
            # A new message we sent to Dots also counts as activity
            $p = Get-DotsPending
            foreach ($k in $p.Keys) { if ($k -match '^(\d{8}-\d{6})') { $t = [datetime]::ParseExact($Matches[1], 'yyyyMMdd-HHmmss', $null); if ($t -gt $lastActive) { $lastActive = $t } } }
        }
    } finally { Remove-Item -LiteralPath $lock -ErrorAction SilentlyContinue }
    exit 0
}

if (-not (Test-Path -LiteralPath $Dir -PathType Container)) { throw "No such folder: $Dir" }
$Dir = (Resolve-Path -LiteralPath $Dir).Path

$validTargets = @('codex', 'gemini', 'hermes', 'claude', 'dots')
$explicitTargets = @($To | ForEach-Object { $_ -split ',' } | ForEach-Object { "$_".Trim().ToLowerInvariant() -replace '^agy$', 'gemini' } | Where-Object { $_ } | Select-Object -Unique)
foreach ($t in $explicitTargets) {
    if ($t -notin $validTargets) { throw "Invalid -To '$t'. Valid: $($validTargets -join ', ')" }
}

$sessionMap = Parse-KeyMap $Session
$modelMap = Parse-KeyMap $Model
$useRoom = [bool]($Group -or $Room -or $RoomStatus -or $ResetRoom -or ($explicitTargets.Count -gt 1) -or ($sessionMap.Count -gt 0))
$roomName = if ($Room) { $Room } else { 'default' }
$roomFile = if ($useRoom) { Get-RoomFile -ResolvedDir $Dir -RoomName $roomName } else { $null }

if ($ResetRoom -and $roomFile) {
    if (Test-Path -LiteralPath $roomFile -PathType Leaf) { Remove-Item -LiteralPath $roomFile -Force }
    if (-not $Message -and -not $RoomStatus -and $sessionMap.Count -eq 0) {
        [ordered]@{ room = $roomName; dir = $Dir; reset = $true } | ConvertTo-Json -Compress
        exit 0
    }
}

# Take in Dots' answers first so this turn's digest includes them. Offline or git trouble must not stop the turn.
if ($useRoom -and (Test-Path -LiteralPath $roomFile -PathType Leaf) -and ([IO.File]::ReadAllText($roomFile) -match '"dots"')) {
    try { [void](Invoke-DotsPoll -FoldOnly) } catch { Write-Warning "Dots mailbox check skipped: $($_.Exception.Message)" }
}
$roomState = if ($useRoom) { Read-RoomState -RoomFile $roomFile -ResolvedDir $Dir -RoomName $roomName } else { $null }
$targets = @($explicitTargets)

if ($useRoom) {
    foreach ($k in $sessionMap.Keys) {
        if ($k -notin $validTargets) { throw "Invalid AI '$k' in -Session map." }
        $roomState.sessions[$k] = $sessionMap[$k]
        if ($k -notin $roomState.members) { $roomState.members += $k }
    }
    if ($targets.Count -gt 0) {
        foreach ($t in $targets) { if ($t -notin $roomState.members) { $roomState.members += $t } }
    } elseif ($roomState.members.Count -gt 0) {
        # Old rooms can still list a retired AI; skip it.
        $targets = @($roomState.members | Where-Object { $_ -in $validTargets })
    }
    # Apply @mention routing when using a room unless the caller passed a single explicit -To
    if ($Message -and ($explicitTargets.Count -ne 1)) {
        $targets = @(Resolve-MentionedTargets -Msg $Message -CandidateTargets $targets -ValidTargets $validTargets)
        foreach ($t in $targets) { if ($t -notin $roomState.members) { $roomState.members += $t } }
    }
    if ($sessionMap.Count -gt 0 -or ($targets.Count -gt 0 -and -not $Message)) {
        Save-RoomState -RoomFile $roomFile -State $roomState
    }
    if ($RoomStatus -or (-not $Message -and $sessionMap.Count -gt 0)) {
        $roomState | ConvertTo-Json -Depth 7 -Compress
        exit 0
    }
}

if ($targets.Count -eq 0 -or -not $Message) { throw 'Need -To and -Message (or -RoomStatus / -ResetRoom / -Session "ai=id").' }
if (('claude' -in $targets) -and -not $OwnerSaidYes) {
    throw 'refusing: main Claude needs -OwnerSaidYes (ask the owner in chat first; use codex or gemini otherwise).'
}

# Fast 1-turn discussion mode (-NoTools) is automatic in group chats unless -WithTools or -Build is set.
$defaultNoTools = [bool]($NoTools -or (($Group -or $Room -or ($targets.Count -gt 1)) -and -not $WithTools -and -not $Build))
$limit = [Math]::Max(1, $Minutes)
$nextRound = if ($useRoom) { [int]$roomState.round + 1 } else { 1 }

# Launch all target AIs in parallel
$jobs = @()
$dotsSent = $null
foreach ($target in $targets) {
    $sid = if ($sessionMap.ContainsKey($target)) {
        $sessionMap[$target]
    } elseif (-not $useRoom -and $Session -and $sessionMap.Count -eq 0) {
        $Session
    } elseif ($useRoom -and $roomState.sessions.Contains($target)) {
        $roomState.sessions[$target]
    } else { $null }

    # Hermes re-sends ~8k of its own context on every resumed turn (measured 8k -> 16k -> 25k per call),
    # so in a room it starts fresh each turn and reads the whole room digest (its own replies too) instead.
    $freshEachTurn = ($useRoom -and $target -eq 'hermes' -and -not $sessionMap.ContainsKey($target))
    if ($freshEachTurn) { $sid = $null }

    # Lock tool mode per session on Claude so --tools never flips mid-session and invalidates the prompt cache
    $targetNoTools = if ($sid -and $useRoom -and $roomState.session_no_tools.Contains($target) -and -not $Build -and -not $WithTools) {
        [bool]$roomState.session_no_tools[$target]
    } else {
        $defaultNoTools
    }

    $targetModel = if ($modelMap.ContainsKey($target)) {
        $modelMap[$target]
    } elseif ($Model -and $modelMap.Count -eq 0) {
        $Model
    } else { $null }

    $targetEffort = if ($Effort) { $Effort } elseif ($targetNoTools) { 'low' } else { $null }

    $seenForTarget = if ($useRoom -and -not $freshEachTurn -and $roomState.seen_files.Contains($target)) { @($roomState.seen_files[$target]) } else { @() }
    $inlineBlock = ''
    $newlySeen = @()
    if ($Files -and $Files.Count -gt 0) {
        $fRes = Build-InlineFileBlock -ResolvedDir $Dir -FileList $Files -AlreadySeen $seenForTarget
        $inlineBlock = $fRes[0]
        $newlySeen = $fRes[1]
    }

    # Build delta peer digest: only rounds since this target's last_seen_round
    $peerBlock = ''
    if ($useRoom) {
        $lastSeen = if ($freshEachTurn) { 0 } elseif ($roomState.last_seen_round.Contains($target)) { [int]$roomState.last_seen_round[$target] } else { 0 }
        $peerLines = @()
        if ($roomState.history.Count -gt 0) {
            foreach ($h in $roomState.history) {
                if ([int]$h.round -gt $lastSeen -and $h.replies) {
                    if ($h.msg) { $peerLines += "[r$($h.round) asked]: $($h.msg)" }
                    foreach ($peer in $h.replies.Keys) {
                        if (($peer -ne $target -or $freshEachTurn) -and $h.replies[$peer]) {
                            $peerLines += "[r$($h.round) $peer]: $($h.replies[$peer])"
                        }
                    }
                }
            }
        } elseif ($roomState.last_replies.Count -gt 0) {
            foreach ($peer in $roomState.last_replies.Keys) {
                if ($peer -ne $target -and $roomState.last_replies[$peer]) {
                    $peerLines += "[$peer]: $(Summarize-PeerReply "$($roomState.last_replies[$peer])")"
                }
            }
        }
        if ($peerLines.Count -gt 0) {
            $peerBlock = "[Group chat peer digest]`n" + ($peerLines -join "`n") + "`n---`n"
        }
    }

    # Send full Preamble only on turn 1 of a session; resumed sessions get a 1-line reminder to save ~600 tokens/turn
    $header = if ($sid) { $ResumeHeader } else { $Preamble }
    $modeNote = ''
    if (-not $sid) {
        if ($targetNoTools) {
            $modeNote = "[FAST 1-TURN MODE: Answer directly in one turn from the message, inline files, and session memory. Do not call tools or shell commands.]`n"
        } elseif ($inlineBlock) {
            $modeNote = "[Inline context files are attached below; do not spend tool calls re-reading them.]`n"
        }
    }

    $fullBody = $modeNote + $peerBlock + $(if ($inlineBlock) { "$inlineBlock`n---`n" } else { '' }) + $Message
    $prompt = $header + $fullBody

    if ($target -eq 'dots') {
        # Everything sent to Dots lands on GitHub, so the whole prompt is redacted, not only files.
        $dotsNote = "[Dots: the 'never push' rule above does not cover your reply. Answering means committing bridge/dots/outbox/<this file's name>.md on branch dots-mailbox; that commit is expected.]`n"
        $dotsSent = [ordered]@{ id = (New-DotsId); body = (Hide-Sensitive ($header + $dotsNote + $fullBody)) }
        continue
    }

    $stdin = $null
    $lastFile = $null
    $usageFile = $null
    $argv = @()
    $exe = $null

    switch ($target) {
        'claude' {
            $exe = (Get-Command claude -ErrorAction Stop).Source
            $argv = @('-p', '--output-format', 'json', '--permission-mode', $(if ($Build) { 'acceptEdits' } else { 'plan' }))
            if (-not $WithMcp) {
                # Always pass --strict-mcp-config, --disable-slash-commands, and disableAllHooks on bridge calls (both new & resumed)
                # so Claude never dumps ~180k tokens of MCP schemas, skill listings, or SessionStart hook outputs.
                $argv += @('--strict-mcp-config', '--disable-slash-commands', '--settings', '{"disableAllHooks":true}')
            }
            if ($targetNoTools) {
                $argv += @('--tools', '', '--system-prompt', ($ChatSystemPrompt -f 'Claude'))
            }
            if ($targetEffort) { $argv += @('--effort', $targetEffort) }
            if ($targetModel) { $argv += @('--model', $targetModel) }
            if ($sid) { $argv += @('--resume', $sid) }
            $stdin = $prompt
        }
        'codex' {
            $exe = (Get-Command codex.cmd -ErrorAction Stop).Source
            $lastFile = [IO.Path]::GetTempFileName()
            $argv = @('exec')
            if ($sid) { $argv += 'resume' }
            if (-not $WithMcp) {
                $argv += @(
                    '-c', 'mcp_servers={}',
                    '--disable', 'plugins',
                    '--disable', 'hooks',
                    '--disable', 'browser_use',
                    '--disable', 'computer_use',
                    '--disable', 'apps',
                    '--enable', 'skip_host_skill_discovery',
                    '--enable', 'omit_skill_descriptions'
                )
            }
            if ($targetNoTools) {
                $argv += @(
                    '--disable', 'shell_tool',
                    '--disable', 'unified_exec',
                    '--disable', 'view_image',
                    '--disable', 'image_generation',
                    '--disable', 'multi_agent',
                    '--disable', 'goals',
                    '--disable', 'tool_suggest',
                    '--disable', 'skill_search',
                    '--disable', 'sleep_tool',
                    '--disable', 'in_app_browser',
                    '--disable', 'deferred_tool_world_state',
                    '--disable', 'workspace_dependencies',
                    '--disable', 'code_mode_host',
                    '--disable', 'incremental_tools',
                    '--disable', 'fast_mode',
                    '-c', "web_search='disabled'",
                    '-c', 'project_doc_max_bytes=0',
                    '-c', "model_instructions_file='$CodexChatFile'"
                )
            }
            if ($targetEffort) { $argv += @('-c', "model_reasoning_effort=$targetEffort") }
            $argv += @('--skip-git-repo-check', '-o', $lastFile, '--json')
            if (-not $sid) { $argv += @('-C', $Dir, '-s', $(if ($Build) { 'workspace-write' } else { 'read-only' })) }
            if ($targetModel) { $argv += @('-m', $targetModel) }
            if ($sid) { $argv += $sid }
            $argv += '-'
            $stdin = $prompt
        }
        'gemini' {
            $cmd = Get-Command agy.exe -ErrorAction SilentlyContinue
            $exe = if ($cmd) { $cmd.Source } else { Join-Path $env:LOCALAPPDATA 'agy\bin\agy.exe' }
            $argv = @('-p', $prompt, '--output-format', 'json', '--mode', $(if ($Build) { 'accept-edits' } else { 'plan' }), '--add-dir', $Dir, '--print-timeout', "${limit}m", '--disable-slash-commands')
            if ($targetEffort) { $argv += @('--effort', $targetEffort) }
            if ($targetModel) { $argv += @('--model', $targetModel) }
            if ($sid) { $argv += @('--conversation', $sid) }
        }
        'hermes' {
            $cmd = Get-Command hermes.exe -ErrorAction SilentlyContinue
            $exe = if ($cmd) { $cmd.Source } else { Join-Path $env:LOCALAPPDATA 'hermes\bin\hermes.exe' }
            $usageFile = [IO.Path]::GetTempFileName()
            $argv = @('-z', $prompt, '--usage-file', $usageFile)
            if ($sid) { $argv += @('--resume', $sid) } else { $argv += @('-t', $(if ($Build) { 'file,terminal,code_execution,web,skills,todo' } else { 'web' })) }
            if ($targetEffort) { $argv += @('--reasoning', $targetEffort) }
            if ($targetModel) { $argv += @('-m', $targetModel) }
        }
    }

    $info = New-Object Diagnostics.ProcessStartInfo
    $info.FileName = $exe
    $info.Arguments = ($argv | ForEach-Object { Quote-Arg $_ }) -join ' '
    $info.WorkingDirectory = $Dir
    $info.UseShellExecute = $false
    $info.RedirectStandardInput = $true
    $info.RedirectStandardOutput = $true
    $info.RedirectStandardError = $true
    $info.StandardOutputEncoding = [Text.Encoding]::UTF8
    if ($target -eq 'claude') { $info.EnvironmentVariables.Remove('CLAUDE_CONFIG_DIR') }
    if ($target -eq 'hermes') { $info.EnvironmentVariables['PYTHONIOENCODING'] = 'utf-8' }

    $p = [Diagnostics.Process]::Start($info)
    # Stream stdout/stderr into MemoryStreams via C# threadpool CopyToAsync so a lingering grandchild pipe never hangs ask-ai.ps1
    $outMs = New-Object IO.MemoryStream
    $errMs = New-Object IO.MemoryStream
    $outCopy = $p.StandardOutput.BaseStream.CopyToAsync($outMs)
    $errCopy = $p.StandardError.BaseStream.CopyToAsync($errMs)
    if ($stdin) {
        $w = New-Object IO.StreamWriter($p.StandardInput.BaseStream, (New-Object Text.UTF8Encoding($false)))
        $w.Write($stdin)
        $w.Close()
    } else {
        $p.StandardInput.Close()
    }

    $jobs += [pscustomobject]@{
        Target    = $target
        SessionId = $sid
        NoTools   = $targetNoTools
        Process   = $p
        OutMs     = $outMs
        ErrMs     = $errMs
        OutCopy   = $outCopy
        ErrCopy   = $errCopy
        LastFile  = $lastFile
        UsageFile = $usageFile
        NewlySeen = $newlySeen
    }
}

# Dots: drop the message in the mailbox while the other AIs work. It answers later; -PollDots or the next room turn picks it up.
$dotsResult = $null
if ($dotsSent) {
    $askShort = ($Message -replace '\s+', ' ').Trim()
    if ($askShort.Length -gt 200) { $askShort = $askShort.Substring(0, 200) + ' ...' }
    $roomForDots = if ($useRoom) { $roomName } else { '' }
    try {
        Initialize-DotsMailbox
        Write-DotsInbox $dotsSent.id @{ from = 'bridge'; project = (Split-Path $Dir -Leaf); room = $roomForDots } $dotsSent.body[0]
        $pending = Get-DotsPending
        $pending[$dotsSent.id] = [ordered]@{ dir = $Dir; room = $roomForDots; round = $nextRound; ask = $askShort }
        Save-DotsPending $pending
        [void](Push-DotsMailbox "bridge: message $($dotsSent.id) for dots")
        Start-DotsWatcher
        $dotsReply = "PENDING: sent to Dots as $($dotsSent.id). A background watcher pulls Dots' answer into this room (checks every minute, stops after $IdleMinutes min with no Dots activity). -PollDots checks now."
    } catch {
        $dotsReply = "BLOCKED: Dots mailbox: $($_.Exception.Message)"
    }
    $dotsResult = [ordered]@{ to = 'dots'; session = $null; reply = $dotsReply; redacted = $dotsSent.body[1] }
}

# Codex reports thread-cumulative usage on resume ($In includes $Cached): subtract the previous turn's totals kept in the room.
# shortcut: -Session without a room still shows cumulative numbers; keep a base outside rooms if that ever matters.
function Get-TurnTokens([string]$Target, [string]$Sid, [int]$In, [int]$Cached, [int]$Out) {
    if ($useRoom) {
        $b = "$($roomState.token_base[$Target])" -split '\|'
        $roomState.token_base[$Target] = "$Sid|$In|$Cached|$Out"
        if ($b.Count -eq 4 -and $b[0] -eq $Sid) { $In -= [int]$b[1]; $Cached -= [int]$b[2]; $Out -= [int]$b[3] }
    }
    return [ordered]@{ input = [Math]::Max(0, $In - $Cached); cached = $Cached; output = $Out; total = ($In + $Out) }
}

# Wait for all parallel AI processes up to $limit minutes
$deadline = (Get-Date).AddMinutes($limit)
$results = @()
$grandTotalTokens = 0
$roundSummaries = [ordered]@{}

foreach ($job in $jobs) {
    $remMs = [int][Math]::Max(1000, ($deadline - (Get-Date)).TotalMilliseconds)
    if (-not $job.Process.WaitForExit($remMs)) {
        try { $job.Process.Kill() } catch {}
        throw "timeout: $($job.Target) took over $limit min"
    }
    [void]$job.OutCopy.Wait(250)
    [void]$job.ErrCopy.Wait(250)
    $out = [Text.Encoding]::UTF8.GetString($job.OutMs.ToArray())
    $err = [Text.Encoding]::UTF8.GetString($job.ErrMs.ToArray())

    $reply = ''
    $sid = $job.SessionId
    $tok = $null
    switch ($job.Target) {
        'claude' {
            try {
                $j = $out | ConvertFrom-Json
                $reply = "$($j.result)"
                if ($j.session_id) { $sid = "$($j.session_id)" }
                if ($j.usage) {
                    $uIn = [int]$j.usage.input_tokens + [int]$j.usage.cache_creation_input_tokens
                    $uCa = [int]$j.usage.cache_read_input_tokens
                    $uOut = [int]$j.usage.output_tokens
                    $tok = [ordered]@{ input = $uIn; cached = $uCa; output = $uOut; total = ($uIn + $uCa + $uOut) }
                }
            } catch { $reply = $out }
        }
        'codex' {
            $blk = $null
            foreach ($l in ($out -split "`n")) {
                if (-not $sid -and $l -match '"thread_id"\s*:\s*"([^"]+)"') { $sid = $Matches[1] }
                if (($l -match '"type"\s*:\s*"turn\.completed"' -and $l -match '"usage"\s*:\s*\{([^}]+)\}') -or ($l -match '"last_token_usage"\s*:\s*\{([^}]+)\}')) {
                    $blk = $Matches[1]
                    $tIn = if ($blk -match '"input_tokens"\s*:\s*(\d+)') { [int]$Matches[1] } else { 0 }
                    $tCa = if ($blk -match '"cached_input_tokens"\s*:\s*(\d+)') { [int]$Matches[1] } else { 0 }
                    $tOut = if ($blk -match '"output_tokens"\s*:\s*(\d+)') { [int]$Matches[1] } else { 0 }
                }
            }
            if ($blk) { $tok = Get-TurnTokens $job.Target $sid $tIn $tCa $tOut }
            if ($job.LastFile -and (Test-Path -LiteralPath $job.LastFile)) {
                $reply = [IO.File]::ReadAllText($job.LastFile)
                Remove-Item -LiteralPath $job.LastFile -ErrorAction SilentlyContinue
            }
        }
        'gemini' {
            try {
                $j = $out | ConvertFrom-Json
                $reply = "$($j.response)"
                if ($j.conversation_id) { $sid = "$($j.conversation_id)" }
            } catch { $reply = $out }
        }
        'hermes' {
            $reply = $out
            if ($job.UsageFile -and (Test-Path -LiteralPath $job.UsageFile)) {
                try {
                    $u = [IO.File]::ReadAllText($job.UsageFile) | ConvertFrom-Json
                    if ($u.session_id) { $sid = "$($u.session_id)" }
                    if ($u.total_tokens) {
                        # input_tokens includes cache reads; total_tokens = input + output (per run, api_calls = 1)
                        $tok = [ordered]@{ input = [Math]::Max(0, [int]$u.input_tokens - [int]$u.cache_read_tokens); cached = [int]$u.cache_read_tokens; output = [int]$u.output_tokens; total = [int]$u.total_tokens }
                    }
                } catch {}
                Remove-Item -LiteralPath $job.UsageFile -ErrorAction SilentlyContinue
            }
        }
    }

    if (-not $reply.Trim()) {
        $reply = "BLOCKED: $($job.Target) gave no reply (exit $($job.Process.ExitCode)). " + (($err -split "`n" | Select-Object -Last 3) -join ' ')
    }
    $clean = Hide-Sensitive $reply
    if ($tok -and $tok.total) { $grandTotalTokens += [int]$tok.total }

    $item = [ordered]@{
        to       = $job.Target
        session  = $sid
        reply    = $clean[0]
        redacted = $clean[1]
    }
    if ($tok) { $item['tokens'] = $tok }
    $results += $item

    if ($useRoom) {
        if ($sid) {
            $roomState.sessions[$job.Target] = $sid
            if (-not $roomState.session_no_tools.Contains($job.Target)) {
                $roomState.session_no_tools[$job.Target] = [bool]$job.NoTools
            }
        }
        if ($job.Target -notin $roomState.members) { $roomState.members += $job.Target }
        if ($clean[0] -notmatch '^BLOCKED:') {
            $roomState.last_replies[$job.Target] = $clean[0]
            $roomState.last_seen_round[$job.Target] = $nextRound
            $roundSummaries[$job.Target] = Summarize-PeerReply $clean[0]
            if ($job.NewlySeen.Count -gt 0) {
                $prevSeen = if ($roomState.seen_files.Contains($job.Target)) { @($roomState.seen_files[$job.Target]) } else { @() }
                $kept = @($prevSeen | Where-Object {
                    $oldBase = ($_ -split ':')[0]
                    -not ($job.NewlySeen | Where-Object { ($_ -split ':')[0] -eq $oldBase })
                })
                $roomState.seen_files[$job.Target] = @($kept + $job.NewlySeen | Select-Object -Unique)
            }
        }
    }
}

if ($dotsResult) {
    $results += $dotsResult
    # Dots saw the digest up to now; its answer is folded in later as a round of its own.
    if ($useRoom -and $dotsResult.reply -match '^PENDING:') {
        if ('dots' -notin $roomState.members) { $roomState.members += 'dots' }
        $roomState.last_seen_round['dots'] = $nextRound
    }
}

if ($useRoom) {
    $roomState.round = $nextRound
    if ($roundSummaries.Count -gt 0) {
        # Keep a short copy of the question so AIs that missed the round (and fresh-each-turn Hermes) see what was asked
        $askFlat = ($Message -replace '\s+', ' ').Trim()
        if ($askFlat.Length -gt 200) { $askFlat = $askFlat.Substring(0, 200) + ' ...' }
        $roomState.history += [ordered]@{ round = $nextRound; msg = $askFlat; replies = $roundSummaries }
    }
    Save-RoomState -RoomFile $roomFile -State $roomState
}

if ($results.Count -eq 1 -and -not $Group -and -not $Room) {
    $results[0] | ConvertTo-Json -Depth 5 -Compress
} else {
    [ordered]@{
        room         = $roomName
        round        = $nextRound
        called       = @($targets)
        no_tools     = $defaultNoTools
        total_tokens = $grandTotalTokens
        results      = $results
    } | ConvertTo-Json -Depth 6 -Compress
}
