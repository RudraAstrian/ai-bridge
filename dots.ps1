# ai-bridge Dots mailbox helpers, dot-sourced by ask-ai.ps1.
# Dots (ChatGPT, cloud) can't be launched from this PC, so messages go through files in a GitHub repo:
#   bridge/dots/inbox/<id>.md   written by this PC (questions for Dots, and answers to Dots' requests)
#   bridge/dots/outbox/<id>.md  written by Dots   (answers to inbox files with the SAME name, or new requests named dots-*.md)
# A separate clone (~/.crew/dots-mailbox) on its own branch is used. Set CREW_DOTS_REMOTE to the URL of a PRIVATE repo of yours.
# Push-DotsMailbox refuses any commit that touches a path outside bridge/dots/.

$DotsMailbox = if ($env:CREW_DOTS_MAILBOX) { $env:CREW_DOTS_MAILBOX } else { Join-Path $HOME '.crew/dots-mailbox' }
$DotsBranch = if ($env:CREW_DOTS_BRANCH) { $env:CREW_DOTS_BRANCH } else { 'dots-mailbox' }
$DotsState = if ($env:CREW_DOTS_STATE) { $env:CREW_DOTS_STATE } else { Join-Path $HOME '.crew' }
$DotsPrefix = 'bridge/dots/'

function Invoke-DotsGit([string[]]$GitArgs, [string]$In = $DotsMailbox) {
    $ErrorActionPreference = 'Continue'  # git writes progress to stderr; only the exit code means failure
    $out = & git -C $In @GitArgs 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) { throw "git $($GitArgs[0]) failed: $(($out | Select-Object -Last 3) -join ' ')" }
    return $out
}

function Initialize-DotsMailbox {
    if (Test-Path -LiteralPath (Join-Path $DotsMailbox '.git')) {
        Invoke-DotsGit @('fetch', '-q', 'origin') | Out-Null
        $hasRemote = [bool](Invoke-DotsGit @('branch', '-r', '--list', "origin/$DotsBranch"))
        if ($hasRemote) { Invoke-DotsGit @('rebase', '-q', "origin/$DotsBranch") | Out-Null }
        return
    }
    $remote = $env:CREW_DOTS_REMOTE
    if (-not $remote) { throw 'Set CREW_DOTS_REMOTE to the URL of a private GitHub repo to use Dots.' }
    $parent = Split-Path $DotsMailbox -Parent
    if (-not (Test-Path -LiteralPath $parent)) { [void](New-Item -ItemType Directory -Path $parent -Force) }
    Invoke-DotsGit @('clone', '-q', $remote, $DotsMailbox) $parent | Out-Null
    $hasRemote = [bool](Invoke-DotsGit @('branch', '-r', '--list', "origin/$DotsBranch"))
    if ($hasRemote) { Invoke-DotsGit @('checkout', '-q', '-B', $DotsBranch, "origin/$DotsBranch") | Out-Null }
    else { Invoke-DotsGit @('checkout', '-q', '-b', $DotsBranch) | Out-Null }
}

function Push-DotsMailbox([string]$CommitMsg) {
    Invoke-DotsGit @('add', '--', $DotsPrefix) | Out-Null
    $staged = @(Invoke-DotsGit @('diff', '--cached', '--name-only') | Where-Object { $_ })
    $bad = @($staged | Where-Object { -not $_.StartsWith($DotsPrefix) })
    if ($bad.Count) { Invoke-DotsGit @('reset', '-q') | Out-Null; throw "refusing Dots push: staged path outside $DotsPrefix ($($bad -join ', '))" }
    if ($staged.Count) { Invoke-DotsGit @('commit', '-q', '-m', $CommitMsg) | Out-Null }
    $hasRemote = [bool](Invoke-DotsGit @('branch', '-r', '--list', "origin/$DotsBranch"))
    $base = if ($hasRemote) { "origin/$DotsBranch" } else { (Invoke-DotsGit @('rev-parse', '--abbrev-ref', 'origin/HEAD') | Select-Object -First 1) }
    # Guard every commit that would leave this PC (incl. ones an earlier failed push left behind), not only the one just made
    $outgoing = @(Invoke-DotsGit @('log', '--name-only', '--format=', "$base..HEAD") | Where-Object { $_ } | Select-Object -Unique)
    if ($outgoing.Count -eq 0) { return $false }
    $bad = @($outgoing | Where-Object { -not $_.StartsWith($DotsPrefix) })
    if ($bad.Count) { throw "refusing Dots push: outgoing commits touch $($bad -join ', ')" }
    for ($i = 1; $i -le 4; $i++) {
        try {
            if ($hasRemote) { Invoke-DotsGit @('pull', '-q', '--rebase', 'origin', $DotsBranch) | Out-Null }
            Invoke-DotsGit @('push', '-q', 'origin', "HEAD:refs/heads/$DotsBranch") | Out-Null
            return $true
        } catch {
            if ($i -eq 4) { throw }
            Start-Sleep -Seconds (2 * $i); $hasRemote = $true
        }
    }
}

function New-DotsId { return (Get-Date).ToString('yyyyMMdd-HHmmss') + '-' + ([guid]::NewGuid().ToString('N').Substring(0, 4)) }

function Format-DotsMessage([hashtable]$Head, [string]$Body) {
    $lines = foreach ($k in @('id', 'from', 'project', 'room', 'to')) { if ($Head[$k]) { "${k}: $($Head[$k])" } }
    return (($lines -join "`n") + "`n---`n" + $Body.Trim() + "`n")
}

function Read-DotsMessage([string]$Path) {
    $raw = ([IO.File]::ReadAllText($Path) -replace '\r\n', "`n")
    $head = @{}; $body = $raw
    $cut = [regex]::Match($raw, '(?m)^---\s*$')
    if ($cut.Success) {
        foreach ($l in ($raw.Substring(0, $cut.Index) -split "`n")) {
            if ($l -match '^\s*([A-Za-z_]+)\s*:\s*(.*?)\s*$') { $head[$Matches[1].ToLowerInvariant()] = $Matches[2] }
        }
        $body = $raw.Substring($cut.Index + $cut.Length)
    }
    return @{ name = [IO.Path]::GetFileNameWithoutExtension($Path); head = $head; body = $body.Trim() }
}

# Write one inbox file per message; never edit Dots' files, so the two sides can't conflict.
function Write-DotsInbox([string]$Id, [hashtable]$Head, [string]$Body) {
    $dir = Join-Path $DotsMailbox 'bridge/dots/inbox'
    if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
    $Head['id'] = $Id
    [IO.File]::WriteAllText((Join-Path $dir "$Id.md"), (Format-DotsMessage $Head $Body), (New-Object Text.UTF8Encoding($false)))
}

function Get-DotsPending {
    $f = Join-Path $DotsState 'dots-pending.json'
    $map = [ordered]@{}
    if (Test-Path -LiteralPath $f) { try { foreach ($p in ([IO.File]::ReadAllText($f) | ConvertFrom-Json).PSObject.Properties) { $map[$p.Name] = $p.Value } } catch {} }
    return $map
}

function Save-DotsPending($Map) {
    if (-not (Test-Path -LiteralPath $DotsState)) { [void](New-Item -ItemType Directory -Path $DotsState -Force) }
    [IO.File]::WriteAllText((Join-Path $DotsState 'dots-pending.json'), ($Map | ConvertTo-Json -Depth 4 -Compress), (New-Object Text.UTF8Encoding($false)))
}

# Outbox files not handled yet. Handled = named in dots-seen.txt.
function Get-DotsNewOutbox {
    $dir = Join-Path $DotsMailbox 'bridge/dots/outbox'
    if (-not (Test-Path -LiteralPath $dir)) { return @() }
    $seenFile = Join-Path $DotsState 'dots-seen.txt'
    $seen = if (Test-Path -LiteralPath $seenFile) { @([IO.File]::ReadAllLines($seenFile)) } else { @() }
    return @(Get-ChildItem -LiteralPath $dir -Filter '*.md' -File | Sort-Object Name | Where-Object { $_.BaseName -notin $seen })
}

function Add-DotsSeen([string]$Name) {
    if (-not (Test-Path -LiteralPath $DotsState)) { [void](New-Item -ItemType Directory -Path $DotsState -Force) }
    [IO.File]::AppendAllText((Join-Path $DotsState 'dots-seen.txt'), "$Name`n")
}

# project: <name> from Dots -> a folder directly under CREW_PROJECTS_ROOT, nothing else: answers go to GitHub.
# Returns $null if not allowed (or the root is unset).
function Resolve-DotsProject([string]$Name) {
    if (-not $env:CREW_PROJECTS_ROOT -or -not $Name -or $Name -notmatch '^[A-Za-z0-9._-]+$' -or $Name -match '^\.' -or $Name -match '(?i)private') { return $null }
    $cand = Join-Path $env:CREW_PROJECTS_ROOT $Name
    if (Test-Path -LiteralPath $cand -PathType Container) { return (Resolve-Path -LiteralPath $cand).Path }
    return $null
}

# One background watcher at a time; the lock holds its PID so a crashed watcher doesn't block a new one.
function Test-DotsWatcherRunning {
    $lock = Join-Path $DotsState 'dots-watch.lock'
    if (-not (Test-Path -LiteralPath $lock)) { return $false }
    $watchPid = 0; [void][int]::TryParse(([IO.File]::ReadAllText($lock)).Trim(), [ref]$watchPid)
    return [bool]($watchPid -and (Get-Process -Id $watchPid -ErrorAction SilentlyContinue))
}

function Test-DotsMailbox {
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("dots-test-" + [guid]::NewGuid().ToString('N').Substring(0, 6))
    [void](New-Item -ItemType Directory -Path $tmp)
    $saved = @($script:DotsMailbox, $script:DotsState, $env:CREW_DOTS_REMOTE, $env:CREW_PROJECTS_ROOT)
    try {
        $env:CREW_PROJECTS_ROOT = Join-Path $tmp 'projects'
        foreach ($n in 'demo', 'my-private') { [void](New-Item -ItemType Directory -Path (Join-Path $env:CREW_PROJECTS_ROOT $n) -Force) }
        if (-not (Resolve-DotsProject 'demo')) { throw 'allowed project not resolved' }
        $bare = Join-Path $tmp 'remote.git'; $seed = Join-Path $tmp 'seed'; $dots = Join-Path $tmp 'dots'
        Invoke-DotsGit @('init', '-q', '--bare', '-b', 'master', $bare) $tmp | Out-Null
        Invoke-DotsGit @('clone', '-q', $bare, $seed) $tmp | Out-Null
        [IO.File]::WriteAllText((Join-Path $seed 'README.md'), 'seed')
        Invoke-DotsGit @('add', '.') $seed | Out-Null
        Invoke-DotsGit @('-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-q', '-m', 'seed') $seed | Out-Null
        Invoke-DotsGit @('push', '-q', 'origin', 'master') $seed | Out-Null

        $env:CREW_DOTS_REMOTE = $bare; $script:DotsMailbox = Join-Path $tmp 'mb'; $script:DotsState = Join-Path $tmp 'state'
        Initialize-DotsMailbox
        Invoke-DotsGit @('config', 'user.name', 't') | Out-Null; Invoke-DotsGit @('config', 'user.email', 't@t') | Out-Null
        Write-DotsInbox 'q1' @{ from = 'bridge'; project = 'demo'; room = 'default' } 'hello dots'
        if (-not (Push-DotsMailbox 'test: inbox')) { throw 'nothing pushed' }
        $heads = Invoke-DotsGit @('ls-remote', '--heads', $bare) $tmp
        if (-not ($heads -match "refs/heads/$DotsBranch")) { throw 'mailbox branch not pushed' }

        # Guard: a file outside bridge/dots/ must never be pushed
        [IO.File]::WriteAllText((Join-Path $DotsMailbox 'README.md'), 'changed')
        Invoke-DotsGit @('add', 'README.md') | Out-Null
        $blocked = $false; try { Write-DotsInbox 'q2' @{} 'x'; [void](Push-DotsMailbox 'test: bad') } catch { $blocked = $_.Exception.Message -match 'refusing' }
        if (-not $blocked) { throw 'path guard did not block' }
        Invoke-DotsGit @('checkout', '-q', '--', 'README.md') | Out-Null

        # Dots side: answer q1 by writing outbox/q1.md on the branch
        Invoke-DotsGit @('clone', '-q', '-b', $DotsBranch, $bare, $dots) $tmp | Out-Null
        $ob = Join-Path $dots 'bridge/dots/outbox'; [void](New-Item -ItemType Directory -Path $ob -Force)
        [IO.File]::WriteAllText((Join-Path $ob 'q1.md'), "from: dots`n---`nhi bridge`nDONE: ok")
        Invoke-DotsGit @('add', '.') $dots | Out-Null
        Invoke-DotsGit @('-c', 'user.name=d', '-c', 'user.email=d@d', 'commit', '-q', '-m', 'dots reply') $dots | Out-Null
        Invoke-DotsGit @('push', '-q', 'origin', $DotsBranch) $dots | Out-Null

        Initialize-DotsMailbox
        $new = @(Get-DotsNewOutbox)
        if ($new.Count -ne 1 -or $new[0].BaseName -ne 'q1') { throw "outbox not seen ($($new.Count))" }
        $m = Read-DotsMessage $new[0].FullName
        if ($m.head.from -ne 'dots' -or $m.body -notmatch 'DONE: ok') { throw 'outbox parse failed' }
        Add-DotsSeen 'q1'
        if (@(Get-DotsNewOutbox).Count -ne 0) { throw 'seen list ignored' }
        if (Resolve-DotsProject '..\x') { throw 'project name escaped' }
        if (Resolve-DotsProject 'my-private') { throw 'private folder reachable' }
        [IO.File]::WriteAllText((Join-Path $DotsState 'dots-watch.lock'), "$PID")
        if (-not (Test-DotsWatcherRunning)) { throw 'live watcher lock not seen' }
        [IO.File]::WriteAllText((Join-Path $DotsState 'dots-watch.lock'), '999999')
        if (Test-DotsWatcherRunning) { throw 'stale watcher lock blocks new watcher' }
    } finally {
        $script:DotsMailbox = $saved[0]; $script:DotsState = $saved[1]; $env:CREW_DOTS_REMOTE = $saved[2]; $env:CREW_PROJECTS_ROOT = $saved[3]
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}
