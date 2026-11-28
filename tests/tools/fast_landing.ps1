# SPDX-License-Identifier: Apache-2.0
# CPU-only checks of tools/lib/landing.ps1 on a real throwaway repo: cleanup (a worktree whose out/ holds an open
# file ends in a LEFTOVER line whose fix works once the file is closed; an unregistered leftover directory is
# deleted under .claude/worktrees/ and only reported outside it; a clean worktree is removed), exact branch choice, the running-land marker, the merge and PR-create
# calls after a 5xx (a `gh` stub), the history line in the main checkout, and `submit -Queue` (a second land.ps1
# waits for the running one, a plain second one is refused, and the wait is counted in lock_wait_s; started first
# and judged last so that its time overlaps the other checks), `merge -Queue` (refused), and Wait-LandRunning itself
# (it takes the marker when it returns, and fails past ASTRORAY_LAND_QUEUE_TIMEOUT_S). Run by tests/tools/run_fast.ps1
# (gate step `tools tests`).
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
. (Join-Path $root 'tools/lib/landing.ps1')
$bad = 0
function Check([string]$what, [bool]$ok, $out = @()) { if (-not $ok) { Write-Host "FAIL fast_landing: $what"; @($out) | Select-Object -Last 6 | ForEach-Object { Write-Host "  $_" }; $script:bad++ } }
function G { & git -C $main @args 2>&1 | Out-Null; if ($LASTEXITCODE -ne 0) { throw "git $args failed" } }
function Find-Safe([string]$n) { try { return Find-LandingTask $main $n } catch { Write-Host "fast_landing: Find-LandingTask $n threw: $($_.Exception.Message)"; return $null } }

$tmp = Join-Path ([IO.Path]::GetTempPath()) "astroray_fast_landing_$PID"
$main = Join-Path $tmp 'main'
$wts = Join-Path $main '.claude/worktrees'   # where Claude agent worktrees live; cleanup deletes directories only there
$stream = $null
$qprocs = @()
try {
  New-Item -ItemType Directory -Force $tmp | Out-Null
  # The queue case. A stand-in script named land.ps1 is the running land.ps1 of a throwaway repository (the real
  # tools/land.ps1 takes a live process whose command line holds land.ps1 for the owner of the marker), and the
  # marker names it at once. A plain submit is then refused and a -Queue submit waits; the stand-in leaves 0.25 s
  # after the queued one says it waits, and the queued one runs on, past the idle check, to the first refusal of
  # an empty repository (not a task branch).
  $qrepo = Join-Path $tmp 'queue_repo'
  & git init -q -b main $qrepo
  New-Item -ItemType Directory -Force (Join-Path $qrepo 'tasks') | Out-Null
  $mkFile = Get-LandingMarker $qrepo
  $qout = Join-Path $tmp 'queue_out'
  New-Item -ItemType Directory -Force $qout | Out-Null
  $standin = Join-Path $tmp 'standin/land.ps1'
  New-Item -ItemType Directory -Force (Split-Path $standin) | Out-Null
  Set-Content $standin @"
param([string]`$marker, [string]`$queueOut)
`$sw = [Diagnostics.Stopwatch]::StartNew()
while (-not ((Test-Path `$queueOut) -and (Select-String -Path `$queueOut -Pattern '^queue: waiting for another land\.ps1' -Quiet)) -and `$sw.Elapsed.TotalSeconds -lt 30) { Start-Sleep -Milliseconds 20 }
Start-Sleep -Milliseconds 250
Remove-Item -Force `$marker
"@
  $env:ASTRORAY_LAND_QUEUE_POLL_S = '0.1'
  $holderP = Start-Process pwsh -ArgumentList @('-NoProfile', '-File', $standin, $mkFile, (Join-Path $qout 'queue.out')) -PassThru -NoNewWindow
  $null = $holderP.Handle; $qprocs += $holderP
  Set-Content $mkFile (@{ pid = $holderP.Id; start = $holderP.StartTime.ToString('o') } | ConvertTo-Json -Compress)
  # Stand-ins for Wait-LandRunning called here: each holds the marker of its own repository until a release file
  # appears, then removes the marker as a finishing land.ps1 does.
  $holdScript = Join-Path $tmp 'standin_hold/land.ps1'
  New-Item -ItemType Directory -Force (Split-Path $holdScript) | Out-Null
  Set-Content $holdScript @"
param([string]`$marker, [string]`$release)
`$sw = [Diagnostics.Stopwatch]::StartNew()
while (-not (Test-Path `$release) -and `$sw.Elapsed.TotalSeconds -lt 60) { Start-Sleep -Milliseconds 20 }
Remove-Item -Force `$marker
"@
  $waitRepos = @{}
  foreach ($k in 'claim', 'timeout') {
    $r = Join-Path $tmp "wait_$k"
    & git init -q -b main $r
    $mk = Get-LandingMarker $r
    $rel = Join-Path $tmp "wait_$k.release"
    $hp = Start-Process pwsh -ArgumentList @('-NoProfile', '-File', $holdScript, $mk, $rel) -PassThru -NoNewWindow
    $null = $hp.Handle; $qprocs += $hp
    Set-Content $mk (@{ pid = $hp.Id; start = $hp.StartTime.ToString('o') } | ConvertTo-Json -Compress)
    $waitRepos[$k] = @{ Repo = $r; Marker = $mk; Release = $rel }
  }
  # The caller of Wait-LandRunning, as a child so that its waits overlap the checks below. The owner of the
  # 'claim' marker is released 0.25 s after the wait began.
  $waitScript = Join-Path $tmp 'waitcases.ps1'
  Set-Content $waitScript @'
param([string]$lib, [string]$tRepo, [string]$tMarker, [string]$cRepo, [string]$cMarker, [string]$cRelease)
$ErrorActionPreference = 'Stop'
. $lib
'SELF ' + $PID
$env:ASTRORAY_LAND_QUEUE_TIMEOUT_S = '0.3'
try { $null = Wait-LandRunning $tRepo 6>$null; 'TIMEOUT none' } catch { 'TIMEOUT ' + $_.Exception.Message }
$env:ASTRORAY_LAND_QUEUE_TIMEOUT_S = $null
'TMARKER ' + ((Get-Content $tMarker -Raw | ConvertFrom-Json).pid)
$rj = Start-ThreadJob -ScriptBlock { param($f) Start-Sleep -Milliseconds 250; Set-Content $f release } -ArgumentList $cRelease
$w = Wait-LandRunning $cRepo 6>$null
'CLAIM ' + $w.ToString([Globalization.CultureInfo]::InvariantCulture)
'CMARKER ' + ((Get-Content $cMarker -Raw | ConvertFrom-Json).pid)
Exit-LandRunning
'@
  $waitP = Start-Process pwsh -ArgumentList @('-NoProfile', '-File', $waitScript, (Join-Path $root 'tools/lib/landing.ps1'), $waitRepos['timeout'].Repo, $waitRepos['timeout'].Marker, $waitRepos['claim'].Repo, $waitRepos['claim'].Marker, $waitRepos['claim'].Release) -PassThru -NoNewWindow -RedirectStandardOutput (Join-Path $qout 'wait.out') -RedirectStandardError (Join-Path $qout 'wait.err')
  $null = $waitP.Handle; $qprocs += $waitP
  $landArgs = @('-NoProfile', '-File', (Join-Path $root 'tools/land.ps1'), 'submit', '999', 'PASS', '-DryRun')
  $plainP = Start-Process pwsh -ArgumentList $landArgs -WorkingDirectory $qrepo -PassThru -NoNewWindow -RedirectStandardOutput (Join-Path $qout 'plain.out') -RedirectStandardError (Join-Path $qout 'plain.err')
  $queueP = Start-Process pwsh -ArgumentList ($landArgs + '-Queue') -WorkingDirectory $qrepo -PassThru -NoNewWindow -RedirectStandardOutput (Join-Path $qout 'queue.out') -RedirectStandardError (Join-Path $qout 'queue.err')
  # merge takes no marker: the switch must be refused, not ignored.
  $mergeP = Start-Process pwsh -ArgumentList @('-NoProfile', '-File', (Join-Path $root 'tools/land.ps1'), 'merge', '999', '-Queue', '-DryRun') -WorkingDirectory $qrepo -PassThru -NoNewWindow -RedirectStandardOutput (Join-Path $qout 'merge.out') -RedirectStandardError (Join-Path $qout 'merge.err')
  $null = $plainP.Handle; $null = $queueP.Handle; $null = $mergeP.Handle; $qprocs += $plainP; $qprocs += $queueP; $qprocs += $mergeP
  & git init -q --bare -b main (Join-Path $tmp 'origin.git')
  & git clone -q (Join-Path $tmp 'origin.git') $main 2>$null
  G -c user.email=t@example.invalid -c user.name=t commit -q --allow-empty -m base
  G push -q origin HEAD:main
  G worktree add -q -b task/1201-q (Join-Path $wts 'task_1201-q')
  G branch task/9990-n
  G worktree add -q -b task/120-y (Join-Path $wts 'task_120-y')
  & git -C (Join-Path $tmp 'origin.git') branch task/120-y main
  G worktree add -q -b task/121-z (Join-Path $wts 'task_121-z')
  G push -q origin task/121-z
  G worktree add -q -b task/1202-o (Join-Path $tmp 'task_1202-o')
  $mainPath = Get-LandingMain $main
  Check 'main checkout is the first worktree' ((Resolve-Path $mainPath).Path -eq (Resolve-Path $main).Path)

  # The exact branch: a worktree on task/1201-q is not 120, a plain branch task/9990-n is not 999.
  $t120 = Find-Safe '120'
  Check 'task/120-y is chosen for 120 (task/1201-q is not)' ($t120 -and $t120.Branch -eq 'task/120-y')
  Check 'no branch for 999 (task/9990-n is not)' ($null -eq (Find-Safe '999'))

  # A worktree whose out/ holds an open file: git unregisters it but cannot delete it. One LEFTOVER line names the
  # directory, which exists; its fix works once the file is closed. The remote branch goes, task/1201-q stays.
  $wt120 = Join-Path $wts 'task_120-y'
  New-Item -ItemType Directory -Force (Join-Path $wt120 'out') | Out-Null
  $stream = [IO.File]::Open((Join-Path $wt120 'out/held.bin'), 'Create', 'ReadWrite', 'None')
  $o = @(Invoke-LandingCleanup -Main $main -Task $t120 -SleepS 0 6>&1 | ForEach-Object { "$_" })
  Check 'the leftover count is the last output' ([int]$o[-1] -gt 0)
  $lo = @($o | Where-Object { $_ -match '^LEFTOVER: worktree .*task_120-y.*; fix: (.+)$' })
  Check 'one LEFTOVER line names the worktree' ($lo.Count -eq 1)
  Check 'the directory it names exists' (Test-Path $wt120)
  Check 'the remote branch is deleted although the worktree is not' (@(& git -C $main ls-remote --heads origin task/120-y).Count -eq 0)
  & git -C $main show-ref --verify --quiet refs/heads/task/1201-q
  Check 'task/1201-q survives the cleanup of 120' ($LASTEXITCODE -eq 0)
  $stream.Dispose(); $stream = $null
  if ($lo.Count -eq 1) {
    $fix = [regex]::Match($lo[0], '; fix: (.+)$').Groups[1].Value -replace '^close that process, then ', ''
    try { Invoke-Expression $fix 2>&1 | Out-Null } catch { }
    Check "the printed fix removes the directory once the file is closed ($fix)" (-not (Test-Path $wt120))
  }

  # Unregistered but still on disk (what a failed `git worktree remove` leaves): the directory itself is deleted.
  # task/1201-q's worktree is reused here: its lookup checks are done.
  $t1201 = Find-Safe '1201'
  Remove-Item -Recurse -Force (Join-Path $main '.git/worktrees/task_1201-q')
  $o = @(Invoke-LandingCleanup -Main $main -Task $t1201 -SleepS 0 6>&1 | ForEach-Object { "$_" })
  Check 'an unregistered leftover directory is deleted' ((-not (Test-Path (Join-Path $wts 'task_1201-q'))) -and [int]$o[-1] -eq 0)

  # The same outside .claude/worktrees/: the directory is never deleted here, one LEFTOVER line gives the fix.
  $wt1202 = Join-Path $tmp 'task_1202-o'
  $t1202 = Find-Safe '1202'
  Remove-Item -Recurse -Force (Join-Path $main '.git/worktrees/task_1202-o')
  $o = @(Invoke-LandingCleanup -Main $main -Task $t1202 -SleepS 0 6>&1 | ForEach-Object { "$_" })
  Check 'an unregistered directory outside .claude/worktrees survives' (Test-Path $wt1202)
  Check 'one LEFTOVER line gives its Remove-Item fix' (@($o | Where-Object { $_ -match "^LEFTOVER: worktree directory .*task_1202-o.*; fix: .*Remove-Item -LiteralPath '.*task_1202-o' -Recurse -Force$" }).Count -eq 1)

  # A clean worktree: removed, local and remote branch deleted, nothing left over.
  $t121 = Find-Safe '121'
  $o = @(Invoke-LandingCleanup -Main $main -Task $t121 -SleepS 0 6>&1 | ForEach-Object { "$_" })
  Check 'a clean cleanup returns 0' ([int]$o[-1] -eq 0)
  Check 'the worktree directory is gone' (-not (Test-Path (Join-Path $wts 'task_121-z')))
  & git -C $main show-ref --verify --quiet refs/heads/task/121-z
  Check 'the local branch is deleted' ($LASTEXITCODE -ne 0)
  Check 'the remote branch is deleted' (@(& git -C $main ls-remote --heads origin task/121-z).Count -eq 0)

  # The running-land marker is per repository: claimed, reclaimed from a dead owner, released. An empty marker is a
  # land.ps1 between creating and writing it while young, stale when old; a stale marker replaced since it was read
  # is not deleted.
  $mk = Get-LandingMarker $main
  Check 'the marker is claimed' ($null -eq (Enter-LandRunning $main))
  Check 'the marker file exists' (Test-Path $script:LandMarker)
  Exit-LandRunning
  $dead = @{ pid = 999999; start = (Get-Date).ToString('o') } | ConvertTo-Json -Compress
  Set-Content $mk $dead
  Check 'a dead owner is reclaimed' ($null -eq (Enter-LandRunning $main))
  Exit-LandRunning
  Check 'the marker is released' (-not (Test-Path $mk))
  [IO.File]::WriteAllText($mk, '')
  Check 'a young empty marker is live' ($null -ne (Enter-LandRunning $main))
  (Get-Item $mk).LastWriteTimeUtc = (Get-Date).ToUniversalTime().AddMinutes(-1)
  Check 'an old empty marker is reclaimed' ($null -eq (Enter-LandRunning $main))
  Exit-LandRunning
  [IO.File]::WriteAllText($mk, 'fresh owner')
  Remove-LandingStaleMarker $mk 'stale owner'
  Check 'a marker replaced since it was read survives' ((Test-Path $mk) -and [IO.File]::ReadAllText($mk) -eq 'fresh owner')
  Remove-LandingStaleMarker $mk 'fresh owner'
  Check 'a marker still holding the stale text is removed' (-not (Test-Path $mk))
  Check 'no renamed marker is left behind' (@(Get-ChildItem (Split-Path $mk) -Filter 'astroray-land.json*').Count -eq 0)

  # Merge and PR create are not idempotent: after a 5xx that persists, the PR itself decides.
  $script:GhDelays = @(0, 0, 0)
  $script:ghState = 'MERGED'
  function gh {
    $a = $args -join ' '
    if ($a -like 'pr merge*' -or $a -like 'pr create*') { $global:LASTEXITCODE = 1; return 'HTTP 502: Bad Gateway' }
    if ($a -like 'pr view*') { $global:LASTEXITCODE = 0; return (@{ state = $script:ghState; mergeCommit = @{ oid = 'c0ffee0123456789' } } | ConvertTo-Json -Compress) }
    if ($a -like 'pr list*') { $global:LASTEXITCODE = 0; return '[{"number":7}]' }
    $global:LASTEXITCODE = 1; return "unexpected gh $a"
  }
  $mc = $null
  try { $mc = Invoke-LandingPrMerge 5 'abc' 6>$null } catch { }
  Check 'a merge that failed after a 5xx but is MERGED returns its merge commit' ($mc -eq 'c0ffee0123456789')
  $script:ghState = 'OPEN'
  $threw = $false
  try { $null = Invoke-LandingPrMerge 5 'abc' 6>$null } catch { $threw = $true }
  Check 'a merge that failed and is not merged fails' $threw
  $n = $null
  try { $n = Invoke-LandingPrCreate 'task/120-y' 't' 'b' 6>$null } catch { }
  Check 'a create that failed after a 5xx uses the PR open for the head' ($n -eq 7)

  # History: one JSON line per landing in the main checkout; the last gate_s comes back.
  Check 'no history, no previous gate' ($null -eq (Get-LandingLastGate $main))
  Add-LandingHistory $main ([ordered]@{ task = 5; sha = 'abc'; gate_s = 41.5 })
  Add-LandingHistory $main ([ordered]@{ task = 7; sha = 'def'; gate_s = 43.0 })
  $lines = @(Get-Content (Join-Path $main 'out/land/history.jsonl'))
  Check 'two history lines' ($lines.Count -eq 2)
  $last = Get-LandingLastGate $main
  Check 'the previous landing is the last line' ($last.task -eq 7 -and $last.gate_s -eq 43.0)
  # A refused, a failed and a merge_finished line follow: none is a landing, so the "gate against task N" line still
  # reads task 7; a dry-run line is no history for the export.
  Add-LandingHistory $main ([ordered]@{ task = 8; date = '2026-11-29T01:00:00'; mode = 'submit'; outcome = 'refused'; step = 'gate'; cause = 'gate'; machine = 'm'; elapsed_s = 9.5 })
  Add-LandingHistory $main ([ordered]@{ task = 8; date = '2026-11-29T02:00:00'; mode = 'submit'; outcome = 'failed'; step = 'perf'; cause = 'perf'; machine = 'm'; elapsed_s = 19.5 })
  Add-LandingHistory $main ([ordered]@{ task = 7; date = '2026-11-29T03:00:00'; mode = 'merge'; outcome = 'merge_finished'; step = 'merge'; machine = 'm'; elapsed_s = 2.5 })
  Add-LandingHistory $main ([ordered]@{ task = 9; date = '2026-11-29T04:00:00'; mode = 'prepare'; outcome = 'refused'; step = 'tree'; cause = 'tree'; dry_run = $true })
  $last = Get-LandingLastGate $main
  Check 'refused, failed and merge_finished lines are not the previous landing' ($last.task -eq 7 -and $last.gate_s -eq 43.0 -and -not $last.outcome) $last
  $liveHist = Join-Path $main 'out/land/history.jsonl'
  Check 'the writer keeps outcome, step and cause as given' (@(Get-Content $liveHist | Where-Object { $_ -match '"outcome":"failed","step":"perf","cause":"perf"' }).Count -eq 1)

  # history-export: the live lines the tracked file lacks, in order, exact-line dedupe, no dry-run line; a second
  # run adds nothing; ASTRORAY_LAND_HISTORY moves the live file (tests never write the real one).
  $tracked = Join-Path $tmp 'tracked.jsonl'
  [IO.File]::WriteAllText($tracked, ((Get-Content $liveHist)[0] + "`n"), [Text.UTF8Encoding]::new($false))
  $added = Export-LandingHistory $liveHist $tracked
  $tl = @(Get-Content $tracked)
  Check 'export adds the 4 live lines the tracked file lacks (not the dry-run one)' ($added -eq 4 -and $tl.Count -eq 5) $tl
  Check 'export keeps file order' (($tl -join "`n") -eq ((@(Get-Content $liveHist | Where-Object { $_ -notmatch 'dry_run' })) -join "`n"))
  Check 'a second export adds nothing' ((Export-LandingHistory $liveHist $tracked) -eq 0 -and @(Get-Content $tracked).Count -eq 5)
  # Append only: an existing line keeps its bytes (here a CRLF one); a missing live file is an error, not a new file.
  $tr = Join-Path $tmp 'tracked_crlf.jsonl'
  $first = (Get-Content $liveHist)[0]
  [IO.File]::WriteAllText($tr, "$first`r`n", [Text.UTF8Encoding]::new($false))
  $null = Export-LandingHistory $liveHist $tr
  Check 'export keeps existing bytes' ([IO.File]::ReadAllText($tr).StartsWith("$first`r`n"))
  $gone = Join-Path $tmp 'no_live.jsonl'; $tr2 = Join-Path $tmp 'tracked2.jsonl'
  $threwLive = $false
  try { $null = Export-LandingHistory $gone $tr2 } catch { $threwLive = $true }
  Check 'a missing live file is an error and creates nothing' ($threwLive -and -not (Test-Path $tr2) -and -not (Test-Path $gone))
  $env:ASTRORAY_LAND_HISTORY = Join-Path $tmp 'override/h.jsonl'
  try {
    Add-LandingHistory $main ([ordered]@{ task = 1; outcome = 'refused'; step = 'tree' })
    Check 'ASTRORAY_LAND_HISTORY redirects the write' ((Test-Path $env:ASTRORAY_LAND_HISTORY) -and @(Get-Content $liveHist).Count -eq 6)
  } finally { Remove-Item Env:ASTRORAY_LAND_HISTORY }
  # gate_table.py counts a refused or failed line as one red gate run only at the gate step; merged lines keep their rule.
  $gh = Join-Path $tmp 'gate_hist.jsonl'
  $gl = @(
    '{"task":1,"date":"2026-01-01T00:00:00","verdict":"PASS","attempts":1}',
    '{"task":2,"date":"2026-01-02T00:00:00","verdict":"PASS","attempts":2}',
    '{"task":3,"date":"2026-01-03T00:00:00","outcome":"refused","step":"gate"}',
    '{"task":4,"date":"2026-01-04T00:00:00","outcome":"failed","step":"perf"}',
    '{"task":5,"date":"2026-01-05T00:00:00","outcome":"merge_finished","step":"merge"}',
    '{"task":6,"date":"2026-01-06T00:00:00","outcome":"refused","step":"gate","dry_run":true}')
  [IO.File]::WriteAllText($gh, (($gl -join "`n") + "`n"), [Text.UTF8Encoding]::new($false))
  . (Join-Path $root 'tools/lib/python.ps1')
  $gr = @(& (Get-ArPython) -I -c "import sys; sys.path.insert(0, sys.argv[1]); import gate_table; print([r for _, r in gate_table.read_history(sys.argv[2])])" (Join-Path $root 'tools') $gh 2>&1 | ForEach-Object { "$_" })
  Check 'gate_table reds: merged by its rule, refused at gate red, other steps and merge_finished and dry runs skipped' ($gr[-1] -eq '[False, True, True]') $gr

  # Write-LandOutcome itself, taken from land.ps1 with its cause map, driven without gh: the merged, merge_finished,
  # RERUN (refused at merge), cause-from-step and dry-run shapes, the history-export silence and the LandDone guard.
  # Not reachable here (fixture cases in run_cases.ps1 cover Refuse, Fail and the step moves; a real landing alone
  # covers the merged line written by Complete-Submit): the call sites that need `gh` or a merge.
  $ast = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'tools/land.ps1'), [ref]$null, [ref]$null)
  $wo = $ast.FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Write-LandOutcome' }, $true)
  $co = $ast.FindAll({ param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$script:LandCauseOf' }, $true)
  Check 'land.ps1 defines Write-LandOutcome and its cause map' ($wo.Count -eq 1 -and $co.Count -eq 1)
  if ($wo.Count -eq 1 -and $co.Count -eq 1) {
    . (Join-Path $root 'tools/lib/machine.ps1')
    . ([scriptblock]::Create($wo[0].Extent.Text))
    Invoke-Expression $co[0].Extent.Text
    $script:ArMachineIdForTest = 'tm'
    $mainCheckout = $main; $Number = '777'; $Mode = 'submit'; $DryRun = $false
    $script:LandClock = [Diagnostics.Stopwatch]::StartNew(); $script:LandDone = $false; $script:LandSha = 'abc'; $script:MergeSha = $null
    $woh = Join-Path $tmp 'wo/h.jsonl'
    $env:ASTRORAY_LAND_HISTORY = $woh
    function Read-Wo { @(Get-Content $woh -ErrorAction SilentlyContinue | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json }) }
    try {
      $script:LandStep = 'review'; Write-LandOutcome 'refused'
      $r = (Read-Wo)[-1]
      Check 'refused: cause from the step, sha, machine, task, mode' ($r.outcome -eq 'refused' -and $r.step -eq 'review' -and $r.cause -eq 'review' -and $r.sha -eq 'abc' -and $r.machine -eq 'tm' -and $r.task -eq 777 -and $r.mode -eq 'submit') $r
      Check 'a refusal does not set LandDone' (-not $script:LandDone)
      $script:LandStep = 'status'; Write-LandOutcome 'failed'
      $r = (Read-Wo)[-1]
      Check 'failed after a green gate: step status, cause status' ($r.outcome -eq 'failed' -and $r.step -eq 'status' -and $r.cause -eq 'status') $r
      $script:LandStep = 'build'; Write-LandOutcome 'refused'
      Check 'build has its own cause' ((Read-Wo)[-1].cause -eq 'build')
      $script:LandStep = 'merge'; $Mode = 'merge'; Write-LandOutcome 'refused' 'merge'
      $r = (Read-Wo)[-1]
      Check 'RERUN shape: refused, step merge, cause merge' ($r.outcome -eq 'refused' -and $r.step -eq 'merge' -and $r.cause -eq 'merge' -and $r.mode -eq 'merge') $r
      $Mode = 'submit'; $DryRun = $true; Write-LandOutcome 'refused' 'busy'; $DryRun = $false
      Check 'a dry run is flagged' ((Read-Wo)[-1].dry_run -eq $true)
      $script:MergeSha = 'squash1'; $script:LandStep = 'merge'
      Write-LandOutcome 'merged' '' ([ordered]@{ verdict = 'PASS'; attempts = 1; first_commit = '2026-11-29T01:00:00+00:00'; gate_s = 12.5 })
      $r = (Read-Wo)[-1]
      Check 'merged shape: squash sha, verdict, attempts, first_commit, gate_s, no cause' ($r.outcome -eq 'merged' -and $r.sha -eq 'squash1' -and $r.verdict -eq 'PASS' -and $r.attempts -eq 1 -and $r.first_commit -and $r.gate_s -eq 12.5 -and -not $r.cause) $r
      Check 'a merged line sets LandDone' $script:LandDone
      $script:LandDone = $false; $Mode = 'merge'; Write-LandOutcome 'merge_finished'
      $r = (Read-Wo)[-1]
      Check 'merge_finished shape: no cause, LandDone set' ($r.outcome -eq 'merge_finished' -and -not $r.cause -and $script:LandDone) $r
      $n0 = (Read-Wo).Count
      $Mode = 'history-export'; Write-LandOutcome 'failed'; $Mode = 'prepare'; $Number = ''; Write-LandOutcome 'failed'; $Number = '777'
      Check 'history-export, or no task number, writes no line' ((Read-Wo).Count -eq $n0)
      # A history path that cannot be written: WARN, no throw, and LandDone is set before the write.
      $script:LandDone = $false; $Mode = 'submit'
      $env:ASTRORAY_LAND_HISTORY = $tmp
      $msg = @(Write-LandOutcome 'merged' '' ([ordered]@{ verdict = 'PASS'; attempts = 1 }) 6>&1 | ForEach-Object { "$_" })
      Check 'a history write that fails warns and still sets LandDone' ($script:LandDone -and @($msg | Where-Object { $_ -like 'WARN land: history line not written*' }).Count -eq 1) $msg
    } finally { Remove-Item Env:ASTRORAY_LAND_HISTORY -ErrorAction SilentlyContinue }
  }

  # Wait-LandRunning (run by a child started above): past ASTRORAY_LAND_QUEUE_TIMEOUT_S it fails loudly, naming the
  # limit, and it has not taken the marker; it returns only once the owner is gone, and then the marker is its own:
  # another queued land.ps1 must not start beside it.
  $null = $waitP.WaitForExit(30000)
  $wl = @(Get-Content (Join-Path $qout 'wait.out') -ErrorAction SilentlyContinue | ForEach-Object { "$_" })
  function Get-WaitLine([string]$key) { return @($wl | Where-Object { $_ -like "$key *" } | ForEach-Object { $_.Substring($key.Length + 1) }) }
  $self = @(Get-WaitLine 'SELF')[0]
  $tl = @(Get-WaitLine 'TIMEOUT')
  Check 'a queue wait past ASTRORAY_LAND_QUEUE_TIMEOUT_S fails, naming it' ($tl.Count -eq 1 -and $tl[0] -match 'over the 0\.3 s limit \(ASTRORAY_LAND_QUEUE_TIMEOUT_S\)') $wl
  $tm = @(Get-WaitLine 'TMARKER')
  Check 'a queue wait that timed out did not take the marker' ($tm.Count -eq 1 -and $tm[0] -ne $self) $wl
  $cl = @(Get-WaitLine 'CLAIM')
  $cw = if ($cl.Count -eq 1) { [double]::Parse($cl[0], [Globalization.CultureInfo]::InvariantCulture) } else { -1 }
  Check 'Wait-LandRunning returns once the owner has gone, after waiting for it' ($cw -ge 0.2 -and $cw -lt 10) $wl
  $cm = @(Get-WaitLine 'CMARKER')
  Check 'Wait-LandRunning owns the marker when it returns (its pid)' ($cm.Count -eq 1 -and $cm[0] -eq $self) $wl

  # Undo after the early push: the (land) commit is on origin while the branch still sits on the commit before it
  # (the canary phase). The undo must put the revert on top of the pushed commit and push it plainly (a fast-forward
  # of origin, never a force push), leaving local and origin equal and the task file back.
  $fn = [Management.Automation.Language.Parser]::ParseFile((Join-Path $root 'tools/land.ps1'), [ref]$null, [ref]$null).FindAll({ param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Undo-OwnLandCommit' }, $true)
  Check 'land.ps1 defines Undo-OwnLandCommit' ($fn.Count -eq 1)
  if ($fn.Count -eq 1) {
    . ([scriptblock]::Create($fn[0].Extent.Text))
    $env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@example.invalid'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@example.invalid'
    $u = Join-Path $tmp 'undo_wt'
    & git clone -q (Join-Path $tmp 'origin.git') $u 2>$null
    function U { & git -C $u @args 2>&1 | Out-Null; if ($LASTEXITCODE -ne 0) { throw "git $args failed" } }
    U checkout -q -b task/777-u
    New-Item -ItemType Directory -Force (Join-Path $u 'tasks') | Out-Null
    Set-Content (Join-Path $u 'tasks/777-u.md') 'task'
    U add -A; U commit -q -m 'work'
    $pre = (& git -C $u rev-parse HEAD).Trim()
    U rm -q -- tasks/777-u.md; U commit -q -m 'u (land)'
    $land = (& git -C $u rev-parse HEAD).Trim()
    U push -q -u origin HEAD
    U reset -q --hard $pre
    $script:UndoTo = $pre; $script:LandSha = $land; $script:LandBranch = 'task/777-u'
    Push-Location $u
    try { Undo-OwnLandCommit 6>$null } finally { Pop-Location }
    $tip = ("$(& git -C $u ls-remote origin refs/heads/task/777-u)".Split("`t")[0]).Trim()
    $head = (& git -C $u rev-parse HEAD).Trim()
    & git -C $u merge-base --is-ancestor $land $tip
    Check 'undo while the branch is behind the pushed commit: origin only moved forward' ($LASTEXITCODE -eq 0 -and $tip -ne $land)
    Check 'undo: local branch equals origin' ($tip -eq $head)
    Check 'undo: the task file is back' (Test-Path (Join-Path $u 'tasks/777-u.md'))
  }

  # land.ps1 prepare itself, run in a throwaway repository with stand-ins for gh, build.ps1 and check.ps1 (the stand-in
  # check.ps1 records, at gate time, HEAD, origin's tip and whether the task file is in the tree). This is what shows
  # the order of the real code path, not the printed plan: the deletion commit is on origin before the canary and the
  # gate, the gate runs on the pushed commit, and a canary problem after the push is undone with a pushed revert.
  $env:GIT_AUTHOR_NAME = 't'; $env:GIT_AUTHOR_EMAIL = 't@example.invalid'; $env:GIT_COMMITTER_NAME = 't'; $env:GIT_COMMITTER_EMAIL = 't@example.invalid'
  $lo = Join-Path $tmp 'land_origin.git'
  $lr = Join-Path $tmp 'land_repo'
  & git init -q --bare -b main $lo
  & git clone -q $lo $lr 2>$null
  function L { & git -C $lr @args 2>&1 | Out-Null; if ($LASTEXITCODE -ne 0) { throw "git $args failed" } }
  L config core.autocrlf false
  New-Item -ItemType Directory -Force (Join-Path $lr 'tools'), (Join-Path $lr 'tasks'), (Join-Path $lr 'docs') | Out-Null
  Copy-Item (Join-Path $root 'tools/land.ps1') (Join-Path $lr 'tools/land.ps1')
  Copy-Item (Join-Path $root 'tools/lib') (Join-Path $lr 'tools/lib') -Recurse
  Set-Content (Join-Path $lr 'tools/build.ps1') 'exit 0'
  Set-Content (Join-Path $lr 'tools/check.ps1') @'
$h = (& git rev-parse HEAD).Trim()
$o = ("$(& git ls-remote origin refs/heads/$(& git branch --show-current))".Split("`t")[0]).Trim()
$t = @(Get-ChildItem tasks -Filter '99*-*.md' -ErrorAction SilentlyContinue).Count
New-Item -ItemType Directory -Force out | Out-Null
Set-Content out/gate_probe.txt "head=$h origin=$o taskfiles=$t"
'PASS gate 1.0 s (budget 180 s, waited 0.0 s)'
'@
  [IO.File]::WriteAllText((Join-Path $lr 'docs/x.txt'), "a`n")
  [IO.File]::WriteAllText((Join-Path $lr '.gitignore'), "out/`n")
  L add -A; L commit -q -m base; L push -q origin HEAD:main
  $ghDir = Join-Path $tmp 'ghstub'
  New-Item -ItemType Directory -Force $ghDir | Out-Null
  Set-Content (Join-Path $ghDir 'gh.cmd') "@echo off`r`nif `"%1`"==`"pr`" (echo []& exit /b 0)`r`necho {}`r`nexit /b 0"
  $oldPath = $env:PATH
  $env:PATH = "$ghDir;$env:PATH"
  function Invoke-FixtureLand([string[]]$a) {
    Push-Location $lr
    try { return @(& pwsh -NoProfile -File (Join-Path $lr 'tools/land.ps1') @a 2>&1 | ForEach-Object { "$_" }) } finally { Pop-Location }
  }
  try {
    # 999: a task with no canary patch.
    L checkout -q -b task/999-fx
    Set-Content (Join-Path $lr 'tasks/999-fx.md') "# 999 fixture`nCanary: none"
    L add -A; L commit -q -m 'task 999'
    $dry = Invoke-FixtureLand @('prepare', '999', '-DryRun')
    $iPush = ($dry | Select-String -Pattern '^DRYRUN would: commit deletion of tasks/999\*, push task/999-fx' | Select-Object -First 1).LineNumber
    $iCan = ($dry | Select-String -Pattern '^canary: none' | Select-Object -First 1).LineNumber
    Check 'prepare -DryRun: the deletion commit and push come before the canary step' ($iPush -and $iCan -and $iPush -lt $iCan) $dry
    $real = Invoke-FixtureLand @('prepare', '999')
    Check 'prepare passes in the fixture' (@($real | Where-Object { $_ -match '^PASS prepare 999 sha' }).Count -eq 1) $real
    $probe = Get-Content (Join-Path $lr 'out/gate_probe.txt') -ErrorAction SilentlyContinue
    $m = [regex]::Match("$probe", 'head=(\w+) origin=(\w*) taskfiles=(\d+)')
    $tip = ("$(& git -C $lr ls-remote origin refs/heads/task/999-fx)".Split("`t")[0]).Trim()
    Check 'the gate ran on the pushed commit (HEAD == origin tip, task file deleted)' ($m.Success -and $m.Groups[1].Value -eq $m.Groups[2].Value -and $m.Groups[3].Value -eq '0') $probe
    Check 'after prepare the branch is the pushed commit' ($tip -eq (& git -C $lr rev-parse HEAD).Trim() -and $tip -ne '')

    # 998: a canary patch that applies, with a Canary: line that names no test; Invoke-Canary reports the problem
    # before any build, after the push, so the landing commit must be reverted on origin.
    L checkout -q main
    L checkout -q -b task/998-bad
    New-Item -ItemType Directory -Force (Join-Path $lr 'tasks') | Out-Null
    Set-Content (Join-Path $lr 'tasks/998-bad.md') "# 998 fixture`nCanary: must turn red:"
    [IO.File]::WriteAllText((Join-Path $lr 'docs/x.txt'), "b`n")
    & git -C $lr diff --output=tasks/998.canary.patch -- docs 2>&1 | Out-Null
    L checkout -q -- docs/x.txt
    L add -A; L commit -q -m 'task 998'
    $badOut = Invoke-FixtureLand @('prepare', '998')
    $tip = ("$(& git -C $lr ls-remote origin refs/heads/task/998-bad)".Split("`t")[0]).Trim()
    Check 'a canary problem after the push is refused' (@($badOut | Where-Object { $_ -match '^REFUSE land: canary names no test' }).Count -eq 1) $bad
    & git -C $lr cat-file -e "${tip}:tasks/998-bad.md" 2>$null
    Check 'a canary problem after the push is undone with a pushed revert (task file back on origin)' ($tip -and $LASTEXITCODE -eq 0) $badOut
    Check 'after the undo local equals origin' ($tip -eq (& git -C $lr rev-parse HEAD).Trim()) $badOut
  } finally { $env:PATH = $oldPath }

  # Judged last: what the plain and the queued submit printed.
  $null = $plainP.WaitForExit(30000); $null = $queueP.WaitForExit(30000); $null = $mergeP.WaitForExit(30000)
  $po = @(Get-Content (Join-Path $qout 'plain.out') -ErrorAction SilentlyContinue)
  $qo = @(Get-Content (Join-Path $qout 'queue.out') -ErrorAction SilentlyContinue)
  $mo2 = @(Get-Content (Join-Path $qout 'merge.out') -ErrorAction SilentlyContinue)
  Check 'merge -Queue is refused' (@($mo2 | Where-Object { $_ -match '^REFUSE land: -Queue applies to prepare and submit' }).Count -eq 1 -and $mergeP.ExitCode -ne 0) $mo2
  Check 'a submit without -Queue is refused while another land.ps1 runs' (@($po | Where-Object { $_ -match '^REFUSE land: another land\.ps1 is running \(pid \d+' }).Count -eq 1) $po
  Check 'the queued submit says it waits, naming the owner' (@($qo | Where-Object { $_ -match '^queue: waiting for another land\.ps1 \(pid \d+' }).Count -ge 1) $qo
  # The stand-in leaves 0.25 s after the queued submit first said it waits, so the wait is at least that, and the
  # running total of lock_wait_s (nothing else waited in this run) is the wait itself.
  $qm = @($qo | ForEach-Object { [regex]::Match($_, '^queue: waited ([\d.]+) s for another land\.ps1 \(lock_wait_s now ([\d.]+) s\)') } | Where-Object { $_.Success })
  Check 'the queued submit reports its wait once' ($qm.Count -eq 1) $qo
  if ($qm.Count -eq 1) {
    $qw = [double]::Parse($qm[0].Groups[1].Value, [Globalization.CultureInfo]::InvariantCulture)
    $qt = [double]::Parse($qm[0].Groups[2].Value, [Globalization.CultureInfo]::InvariantCulture)
    Check 'the queue wait is at least the stand-in''s remaining hold' ($qw -ge 0.2) $qo
    Check 'lock_wait_s includes the queue wait' ([math]::Abs($qt - $qw) -le 0.11 -and $qt -ge 0.2) $qo
  }
  Check 'the queued submit then runs past the idle check (first refusal: not a task branch)' (@($qo | Where-Object { $_ -match "^REFUSE land: branch 'main' is not task/999-" }).Count -eq 1) $qo
  # The printed plan puts the push and the PR before the canary, so hosted ci runs beside canary, gate and perf.
  Check 'the submit plan pushes and opens the PR before the canary' (@($qo | Where-Object { $_ -match '^DRYRUN plan: prepare: rebase, deletion commit, push, open or reuse the PR.*, then canary.*, gate' }).Count -eq 1) $qo
  Check 'the marker is released after both' (-not (Test-Path $mkFile))
} finally {
  Set-Location $root
  $env:ASTRORAY_LAND_QUEUE_POLL_S = $null
  foreach ($p in $qprocs) { if ($p -and -not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } }
  if ($stream) { $stream.Dispose() }
  & git -C $main worktree prune 2>$null
  Remove-Item -Recurse -Force $tmp -ErrorAction SilentlyContinue
}
if ($bad) { exit 1 }
Write-Host 'PASS fast_landing'
