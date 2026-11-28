# SPDX-License-Identifier: Apache-2.0
# tools/land.ps1 history-export   |   prepare|merge NNN [-DryRun]   |   submit NNN PASS|SKIP [-Title t] [-Evidence text] [-CiDeadlineMin 45] [-Queue] [-DryRun]   (lead only)
# Ref: docs/decisions/0009-build-test-process.md d25 (gate status), d26 (landing), d28 (task and canary format).
# prepare (in the task worktree): refusals (another land.ps1 running, out/bin/astroray_core.dll held), branch and tree
#   checks, rebase on origin/main, deletion commit and push (submit also opens or reuses the PR, so hosted ci runs
#   beside everything below), canary verification (lib/canary.ps1, as tools/canary.ps1; every build is followed by
#   tools/scenes.py), the Blender suites for a diff under blender/ or tests/blender/ (lib/blender.ps1, the list `check
#   full` runs), reviewer inputs in out/land/NNN/, gate, perf, status `astroray/gate`. The canary and the reviewer
#   inputs need the task file and the patch, so the branch sits on the commit before the deletion until the gate and
#   goes to the pushed commit then. A failure after the push undoes the commit with a pushed revert (never a force
#   push); a reset only while it is still local.
# merge: PR head == gated sha, `ci` and `astroray/gate` success, lead comment `REVIEW PASS <sha>`
#   (or `REVIEW SKIP <sha> (O31)` for a diff that is not kernel, physics, sampling, ABI or process),
#   an `evidence:` comment when the task has `Look at:`; squash, confirm on origin/main, PASS, then best-effort cleanup
#   (lib/landing.ps1; a leftover is printed as LEFTOVER and never fails the landing).
# submit: prepare (the PR opens right after the push), post the verdict (and evidence) comments, wait for hosted `ci`
#   on that sha (it has run since the push; ci_wait_s is what is left after the gate), merge; main moved ("re-run prepare") repeats everything, at most 3 attempts. One timing line per landing goes to
#   out/land/history.jsonl of the main checkout (ASTRORAY_LAND_HISTORY names another file), and so does every refusal, failure and `merge` finish: outcome, step, cause (Write-LandOutcome); `history-export` appends the lines the tracked docs/retro/land-history-<machine id>.jsonl lacks. A failed ci run is a FAIL with its URL and never rerun here.
# -Queue (prepare, submit): wait for the land.ps1 that is running instead of refusing (at most ASTRORAY_LAND_QUEUE_TIMEOUT_S,
#   default 3 h, then FAIL); the wait is in lock_wait_s. merge refuses it.
# -DryRun: no push, no gh call, no commit, no gate run; prints what would happen (fixture test).
# The gate is `check gate -Landing` (task 030): it holds the fast window for the whole tier, so builds of other
# worktrees wait while a landing is gated (0009 d8). Its last summary line is the status description.
param(
  [Parameter(Mandatory, Position = 0)][ValidateSet('prepare', 'merge', 'submit', 'history-export')][string]$Mode,
  [Parameter(Position = 1)][ValidatePattern('^\d{3}$')][string]$Number = '',
  [Parameter(Position = 2)][string]$Verdict = '',
  [string]$Title = '',
  [string]$Evidence = '',
  [int]$CiDeadlineMin = 45,
  [switch]$Queue,
  [switch]$DryRun
)
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'lib/canary.ps1')
. (Join-Path $PSScriptRoot 'lib/landing.ps1')
. (Join-Path $PSScriptRoot 'lib/machine.ps1')
$root = (Resolve-Path ((& git rev-parse --show-toplevel).Trim())).Path
Set-Location $root
$mainCheckout = Get-LandingMain $root

# Every machine-lock wait this process sees (canary, Blender suites) is summed into the lock_wait phase.
$script:OrigEnterLock = ${function:Enter-ArMachineLock}
function Enter-ArMachineLock { $w = & $script:OrigEnterLock @args; $script:LandTimes['lock_wait_s'] += $w; return $w }

$script:UndoTo = $null      # the sha before this script's "(land)" commit; set while that commit may be undone
$script:LandSha = $null     # that commit
$script:LandBranch = $null
$script:OriginLand = $null  # a (land) commit a re-prepare dropped locally that origin still carries
$script:TaskTitle = ''
$script:TaskLook = ''
$script:PrNumber = $null   # submit: the PR Invoke-Prepare opened or reused right after its push

function Undo-LandCommit {
  # This attempt's own commit first, then a dropped earlier one origin may still carry.
  Undo-OwnLandCommit
  Restore-OriginLand
}

function Undo-OwnLandCommit {
  # Before the push the commit is only local: reset. Once origin has it, a reset would need a force push, so the
  # commit is reverted and the revert pushed plainly; local and origin both carry the task file again. The branch
  # may still sit on the commit before it (canary phase), and a revert needs the commit in HEAD.
  if (-not $script:UndoTo) { return }
  $to = $script:UndoTo; $script:UndoTo = $null
  # Unknown (ls-remote failed) counts as pushed: a revert is right either way, a reset is not.
  $remote = @(& git ls-remote origin "refs/heads/$($script:LandBranch)" 2>$null)
  $pushed = $LASTEXITCODE -ne 0 -or ($remote.Count -and "$($remote[0])".Split("`t")[0] -eq $script:LandSha)
  if (-not $pushed) {
    & git reset -q --hard $to 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) { Write-Host 'undid (land) commit' } else { Write-Host "WARN land: could not reset the branch to $to; drop the (land) commit by hand" }
    return
  }
  if ("$(& git rev-parse HEAD)".Trim() -ne $script:LandSha) { & git reset -q --hard $script:LandSha 2>&1 | Out-Null }
  & git revert --no-edit $script:LandSha 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) {
    & git revert --abort 2>&1 | Out-Null
    Write-Host "WARN land: could not revert the pushed (land) commit $($script:LandSha); run git revert --no-edit $($script:LandSha); git push"
    return
  }
  & git push -q origin "HEAD:refs/heads/$($script:LandBranch)" 2>&1 | Out-Null
  if ($LASTEXITCODE -eq 0) { Write-Host 'undid (land) commit (reverted and pushed)' }
  else { Write-Host "WARN land: reverted the (land) commit locally but the push failed; run git push origin HEAD:$($script:LandBranch)" }
}

function Restore-OriginLand {
  # A re-prepare dropped an earlier (land) commit locally and this attempt failed before pushing its own: origin's
  # branch still ends in that commit, without the task file. Never a force push: when the commit is in HEAD it is
  # reverted there and pushed; otherwise a revert of it is made on top of origin's tip (plumbing, the work tree is
  # not touched) and pushed, which is a fast-forward of origin. HEAD itself cannot fast-forward origin then.
  if (-not $script:OriginLand) { return }
  $c1 = $script:OriginLand; $script:OriginLand = $null; $b = $script:LandBranch
  $fix = "git push origin `$(git commit-tree $c1~1^{tree} -p $c1 -m 'Revert (land)'):refs/heads/$b"
  $remote = @(& git ls-remote origin "refs/heads/$b" 2>$null)
  if ($LASTEXITCODE -ne 0) { Write-Host "LEFTOVER: origin $b may still carry the (land) commit $c1; fix: if origin/$b is $c1, $fix"; return }
  $tip = if ($remote.Count) { "$($remote[0])".Split("`t")[0] } else { '' }
  if ($tip -ne $c1) { return }   # origin moved on (or the branch is gone): it no longer ends in the dropped commit
  & git merge-base --is-ancestor $c1 HEAD 2>&1 | Out-Null
  if ($LASTEXITCODE -eq 0) {
    & git revert --no-edit $c1 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) {
      & git push -q origin "HEAD:refs/heads/$b" 2>&1 | Out-Null
      if ($LASTEXITCODE -eq 0) { Write-Host "undid (land) commit $($c1.Substring(0, 9)) on origin (reverted and pushed)"; return }
    } else { & git revert --abort 2>&1 | Out-Null }
  }
  $new = "$(& git commit-tree "$c1~1^{tree}" -p $c1 -m "Revert the (land) commit $c1 (land.ps1 failed after a re-prepare)" 2>$null)".Trim()
  if ($LASTEXITCODE -eq 0 -and $new) {
    & git push -q origin "${new}:refs/heads/$b" 2>&1 | Out-Null
    if ($LASTEXITCODE -eq 0) { Write-Host "undid (land) commit $($c1.Substring(0, 9)) on origin (a revert on top of it pushed)"; return }
    $fix = "git push origin ${new}:refs/heads/$b"
  }
  Write-Host "LEFTOVER: origin $b still carries the (land) commit $c1; fix: $fix"
}
# Every way this script ends without a merge or a finish leaves one history line (outcome, step, cause), so
# refusals are data, not ledger prose. The cause comes from the step unless the caller names it.
$script:LandClock = [Diagnostics.Stopwatch]::StartNew()
$script:LandDone = $false      # a merged or merge_finished line is written: nothing after it adds a failed one
$script:MergeSha = $null
$script:LandCauseOf = @{ prepare = 'tree'; rebase = 'rebase'; scenes = 'scenes'; canary = 'canary'; build = 'build'; blender = 'suite'
  gate = 'gate'; perf = 'perf'; status = 'status'; ci = 'ci'; review = 'review'; merge = 'merge' }
function Write-LandOutcome([string]$Outcome, [string]$Cause = '', $Extra = $null) {
  # A history write that fails warns and never changes the exit code. history-export has no task and writes no line.
  if ($Mode -eq 'history-export' -or -not $Number) { return }
  # Set first: a failed write or a throw after a merge must not add a `failed` line for a merged landing.
  if ($Outcome -in 'merged', 'merge_finished') { $script:LandDone = $true }
  try {
    $step = $script:LandStep
    if (-not $Cause -and $Outcome -in 'refused', 'failed') { $Cause = $script:LandCauseOf[$step] }
    $rec = [ordered]@{ task = [int]$Number; date = (Get-Date -Format 's'); mode = $Mode; outcome = $Outcome; step = $step }
    $sha = if ($script:MergeSha) { $script:MergeSha } else { $script:LandSha }
    if ($sha) { $rec['sha'] = $sha }
    if ($Cause) { $rec['cause'] = $Cause }
    $rec['machine'] = Get-ArMachineId
    $rec['elapsed_s'] = [math]::Round($script:LandClock.Elapsed.TotalSeconds, 1)
    if ($DryRun) { $rec['dry_run'] = $true }
    if ($Extra) { foreach ($k in $Extra.Keys) { $rec[$k] = $Extra[$k] } }
    Add-LandingHistory $mainCheckout $rec
  } catch { Write-Host "WARN land: history line not written: $($_.Exception.Message)" }
}
function Refuse([string]$why, [string]$cause = '') { Undo-LandCommit; Write-Host "REFUSE land: $why"; Write-LandOutcome 'refused' $cause; exit 1 }
function Fail([string]$why, [string]$cause = '') { Write-Host "FAIL land: $why"; Undo-LandCommit; Write-LandOutcome 'failed' $cause; exit 1 }
function GitX {
  $o = & git @args 2>&1 | ForEach-Object { "$_" }
  if ($LASTEXITCODE -ne 0) { throw "git $($args -join ' ') failed: $($o -join ' ')" }
  return $o
}

function Get-TaskField([string]$text, [string]$field) {
  $m = [regex]::Match($text, "(?m)^$field\s*(.*)$")
  if ($m.Success) { return $m.Groups[1].Value.Trim() } else { return '' }
}

# The wait of `-Queue` is lock wait like the machine lock's, so it joins lock_wait_s; the printed total is what
# the history line will carry (the self-test reads it).
function Wait-QueuedLand {
  $w = Wait-LandRunning $root
  $script:LandTimes['lock_wait_s'] += $w
  $inv = [Globalization.CultureInfo]::InvariantCulture
  Write-Host "queue: waited $($w.ToString('F1', $inv)) s for another land.ps1 (lock_wait_s now $($script:LandTimes['lock_wait_s'].ToString('F1', $inv)) s)"
}

function Assert-Idle {
  # -Queue waits for the running land.ps1 instead of refusing. The held DLL stays a refusal either way: a
  # process holding it is not another land.ps1, so there is nothing to queue behind.
  $run = $null
  if ($Queue) { Wait-QueuedLand } else { $run = Enter-LandRunning $root }
  if ($run) { Refuse "another land.ps1 is running ($run)" 'busy' }
  $holder = Find-DllHolder $root
  if ($holder) { Refuse "out/bin/astroray_core.dll is loaded by $holder; close it (nothing is killed here)" 'busy' }
}

function Invoke-Scenes {
  # Recordings before anything that renders; a warm machine-wide cache makes this cost well under a second.
  if (-not (Test-Path (Join-Path $root 'tools/scenes.py'))) { return }
  Measure-LandPhase 'scenes_s' {
    $o = & (Get-ArPython) -I (Join-Path $root 'tools/scenes.py') 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) { Refuse "tools/scenes.py failed: $(($o | Select-Object -Last 2) -join ' ')" }
  }
}

function Invoke-Prepare {
  $script:LandStep = 'prepare'   # a re-prepare starts over; the last step of the attempt before is not this one's
  $branch = (GitX branch --show-current)
  if ($branch -notmatch "^task/$Number-") { Refuse "branch '$branch' is not task/$Number-*" 'tree' }
  if ((GitX status --porcelain)) { Refuse 'working tree is not clean' 'tree' }
  $null = GitX fetch origin
  # A re-prepare (main moved after a first prepare) first drops this script's own
  # task-file deletion commit, so the canary and the task file are back for the checks.
  $headMsg = (GitX log -1 --format=%s)
  if ($headMsg -match ' \(land\)$' -and -not (Test-Path (Join-Path $root "tasks/$Number.canary.patch")) -and -not @(Get-ChildItem (Join-Path $root 'tasks') -Filter "$Number-*.md" -ErrorAction SilentlyContinue).Count) {
    Write-Host "re-prepare: dropping previous land commit '$headMsg'"
    $dropped = (GitX rev-parse HEAD)
    $null = GitX reset -q --hard HEAD~1
    # That commit is not this attempt's to undo, but origin may end in it until this attempt pushes its own.
    $script:UndoTo = $null; $script:LandSha = $null; $script:LandBranch = $branch
    $rem = @(& git ls-remote origin "refs/heads/$branch" 2>$null)
    if ($LASTEXITCODE -ne 0 -or ($rem.Count -and "$($rem[0])".Split("`t")[0] -eq $dropped)) { $script:OriginLand = $dropped }
  }
  Measure-LandPhase 'rebase_s' {
    & git rebase origin/main 2>&1 | ForEach-Object { Write-Host $_ }
    if ($LASTEXITCODE -ne 0) {
      $files = @(& git diff --name-only --diff-filter=U) -join ', '
      & git rebase --abort 2>&1 | Out-Null
      Refuse "rebase on origin/main conflicts in: $files; resolve by hand"
    }
  }
  # The branch's own first commit (author date survives the rebase), for the first-commit-to-merge hours.
  $script:FirstCommit = "$(@(& git log origin/main..HEAD --reverse --format=%aI 2>$null) | Select-Object -First 1)".Trim()
  $script:LandStep = 'prepare'

  $taskFile = @(Get-ChildItem (Join-Path $root 'tasks') -Filter "$Number-*.md")
  if ($taskFile.Count -ne 1) { Refuse "expected one tasks/$Number-*.md, found $($taskFile.Count)" }
  $taskText = Get-Content $taskFile[0].FullName -Raw
  $title = ($taskText -split "`n")[0].TrimStart('# ').Trim()
  $script:TaskTitle = $title
  $script:TaskLook = Get-TaskField $taskText 'Look at:'
  $names = @(GitX diff --name-only origin/main HEAD)
  $script:LandStep = 'canary'   # the patch checks below refuse as canary
  # A header under tests/ that defines no test case (e.g. the precompiled header) is
  # support code, not a test; every other changed file under tests/ needs the canary.
  $testsChanged = @($names | Where-Object {
    $_ -like 'tests/*' -and -not ($_ -like '*.h' -and (Test-Path (Join-Path $root $_)) -and
      -not (Select-String -Path (Join-Path $root $_) -Pattern 'TEST_CASE|AR_RT_CASE' -Quiet))
  }).Count -gt 0
  $caseLines = @(GitX diff -U0 origin/main HEAD | Where-Object { $_ -match '^[+-][^+-].*TEST_CASE' }).Count -gt 0
  $patch = Join-Path $root "tasks/$Number.canary.patch"
  $canaryLine = Get-TaskField $taskText 'Canary:'
  if (($testsChanged -or $caseLines) -and -not (Test-Path $patch)) { Refuse 'missing canary patch' }
  if ((Test-Path $patch) -and $canaryLine -notmatch 'must turn red:') { Refuse 'canary patch present but the Canary: line names no tests' }
  # The cheap text checks of the patch run before the push: a stale or malformed patch would otherwise start ci for nothing.
  if (Test-Path $patch) {
    $pp = @(Get-CanaryPatchProblems $patch $root $Number)
    if ($pp.Count) { Refuse ($pp -join '; ') }
  }

  # Deletion commit and push before the canary: hosted ci starts at the PR (submit), beside the canary, the suites,
  # the gate and perf. HEAD goes back to the commit before it, which still holds the task file and the patch the
  # canary and the reviewer inputs read; the gate step moves it to the pushed commit.
  $rm = @($taskFile[0].FullName)
  if (Test-Path $patch) { $rm += $patch }
  if ($DryRun) {
    Write-Host "DRYRUN would: commit deletion of tasks/$Number*, push $branch$(if ($Mode -eq 'submit') { ', open or reuse the PR' }), then canary, Blender suites, check gate, perf, post astroray/gate"
  } else {
    $script:UndoTo = (GitX rev-parse HEAD)
    $script:LandBranch = $branch
    $null = GitX rm -q -- @rm
    $null = GitX commit -q -m "$title (land)"
    $script:LandSha = (GitX rev-parse HEAD)
    $null = GitX push --force-with-lease -u origin HEAD
    $script:OriginLand = $null   # the push replaced a dropped (land) commit on origin
    if ($Mode -eq 'submit') { Open-LandPr $branch }
    $null = GitX reset -q --hard $script:UndoTo
  }

  if (Test-Path $patch) {
    # The canary run is lib/canary.ps1's, the one tools/canary.ps1 gives implementers. Its builds run tools/scenes.py;
    # that time is reported as the scenes phase, not canary.
    $s0 = $script:CanaryScenesSeconds
    Measure-LandPhase 'canary_s' { $script:cr = Invoke-Canary -Number $Number -Root $root }
    $ds = $script:CanaryScenesSeconds - $s0
    $script:LandTimes['scenes_s'] += $ds; $script:LandTimes['canary_s'] -= $ds
    $cr = $script:cr
    $cr.Lines | ForEach-Object { Write-Host $_ }
    if ($cr.Dirty) { Fail 'git apply -R of the canary patch failed; the tree is dirty' }
    if ($cr.Problems.Count) {
      $cr.Problems | ForEach-Object { Write-Host "REFUSE land: $_" }
      Undo-LandCommit
      Write-LandOutcome 'refused'
      exit 1
    }
  } else {
    Write-Host 'canary: none (no tests changed, no patch)'
  }
  # The canary's last build holds a broken or patched tree and the rebase brought in every change landed since the
  # branch began; rebuild (and regenerate recordings) before the Blender suites and the gate, so those run on this
  # tree and the gate's fast tier (B-08) times neither this tool's churn nor other tasks' changes. Every target the
  # canary built is rebuilt: a canary with a non-exe item builds `all`, shared astroray_core included, which
  # astroray_tests_cpu does not depend on. The Blender suites load astroray_core, so a Blender diff builds `all` too.
  $blenderDiff = @($names | Where-Object { $_ -like 'blender/*' -or $_ -like 'tests/blender/*' }).Count -gt 0
  $rebuild = @('astroray_tests_cpu')
  if ((Test-Path $patch) -and $cr.Targets) { $rebuild += @($cr.Targets) }
  if ($blenderDiff) { $rebuild += 'all' }
  if ($rebuild -contains 'all') { $rebuild = @('all') } else { $rebuild = @($rebuild | Select-Object -Unique) }
  $script:LandStep = 'build'
  foreach ($t in $rebuild) {
    & pwsh -NoProfile -File (Join-Path $root 'tools/build.ps1') -Target $t 2>&1 | Select-Object -Last 2 | ForEach-Object { Write-Host $_ }
    if ($LASTEXITCODE -ne 0) { Refuse "build of '$t' before the gate failed" }
  }
  Invoke-Scenes

  # A diff under blender/ or tests/blender/ runs the Blender suites `check full` runs (the gate has no Blender suite).
  if ($blenderDiff) {
    Measure-LandPhase 'blender_suites_s' {
      foreach ($su in (Get-ArFullBlenderSuites -Changed $names -Root $root)) {
        $b = Invoke-ArBlender -Gui:([bool]$su.Gui) -Script (Join-Path $root $su.Script) -TimeoutS $su.TimeoutS 6>$null
        if ($b.ExitCode -ne 0) { Refuse "blender suite $($su.Name) failed (exit $($b.ExitCode)); log $($b.Log)" }
        Write-Host "blender suite $($su.Name): ok"
      }
    }
  } else {
    Write-Host 'blender suites: none (no blender/ or tests/blender/ in the diff)'
  }

  $dir = Join-Path $root "out/land/$Number"
  New-Item -ItemType Directory -Force $dir | Out-Null
  Copy-Item $taskFile[0].FullName (Join-Path $dir 'task.md') -Force
  $null = GitX diff origin/main HEAD "--output=$(Join-Path $dir 'diff.patch')"
  $ri = "out/land/$Number/task.md, out/land/$Number/diff.patch"
  if (Test-Path $patch) { Copy-Item $patch (Join-Path $dir 'canary.patch') -Force; $ri += ", out/land/$Number/canary.patch" }
  Write-Host "reviewer inputs: $ri"
  # Pass time is measured only when the diff can move it (0009 d18, B-38).
  $needPerf = @($names | Where-Object { $_ -match '^(src/kernel/|src/kernel_gpu/|src/device/|src/host/scheduler|src/host/session/|src/host/scene/)' }).Count -gt 0
  if ($needPerf -and $DryRun) { Write-Host 'DRYRUN would run perf (the diff touches kernel, device, scheduler, session or scene code)' }
  elseif (-not $needPerf) { Write-Host 'perf: not needed (no kernel, device, scheduler, session or scene path in the diff)' }
  # B-19's idle and partition-plus-sort shares (tools/perf.ps1 -Shares): the paths that decide them.
  $needShares = @($names | Where-Object { $_ -match '^(src/host/scheduler|src/kernel/stages/queue_build\.h|src/kernel/stages/sort\.h|src/kernel/sched/|src/kernel/launch_config\.h|src/kernel_gpu/(queue_build_|sort_)|src/device/cuda/)' }).Count -gt 0
  if ($needShares -and $DryRun) { Write-Host 'DRYRUN would run perf -Shares (the diff touches the scheduler, queue_build, sort or CUDA device code)' }
  if ($DryRun) {
    Write-Host "PASS prepare $Number (dry run: canary accepted)"
    return
  }

  $sha = $script:LandSha
  $null = GitX reset -q --hard $sha
  $out = @()
  Measure-LandPhase 'gate_s' { $script:gateOut = & pwsh -NoProfile -File (Join-Path $root 'tools/check.ps1') gate -Landing 2>&1 | ForEach-Object { "$_" } }
  $out = @($script:gateOut)
  $state = if ($LASTEXITCODE -eq 0) { 'success' } else { 'failure' }
  $out | Select-Object -Last 4 | ForEach-Object { Write-Host $_ }
  $desc = ($out | Select-Object -Last 1)
  if ($state -eq 'success' -and $needPerf) {
    # Under the lock tools/perf.ps1 takes itself; a failure fails the prepare like a failed gate.
    Measure-LandPhase 'perf_s' { $script:perfOut = @(& pwsh -NoProfile -File (Join-Path $root 'tools/perf.ps1') 2>&1 | ForEach-Object { "$_" }); $script:perfCode = $LASTEXITCODE }
    $perfOut = @($script:perfOut); $perfCode = $script:perfCode
    $perfOut | ForEach-Object { Write-Host $_ }
    if ($perfCode -ne 0) {
      # The gate's "waited N s" stays in the description: the lock-wait phase is read from it below.
      $state = 'failure'
      $waited = if ($desc -match 'waited [\d.]+ s') { " ($($Matches[0]))" } else { '' }
      $desc = "perf failed: $($perfOut | Where-Object { $_ -match '^(FAIL|REFUSE|perf)' } | Select-Object -First 1)"
      if ($desc.Length -gt 100) { $desc = $desc.Substring(0, 100) }
      $desc += $waited
    }
  }
  if ($state -eq 'success' -and $needShares) {
    # B-19's shares: only a diff that can move the idle or the partition share pays two captures (task 160).
    Measure-LandPhase 'perf_shares_s' { $script:shOut = @(& pwsh -NoProfile -File (Join-Path $root 'tools/perf.ps1') -Shares 2>&1 | ForEach-Object { "$_" }); $script:shCode = $LASTEXITCODE }
    $shOut = @($script:shOut); $shCode = $script:shCode
    $shOut | ForEach-Object { Write-Host $_ }
    if ($shCode -ne 0) {
      $state = 'failure'
      $waited = if ($desc -match 'waited [\d.]+ s') { " ($($Matches[0]))" } else { '' }
      $desc = "perf shares failed: $($shOut | Where-Object { $_ -match '^(FAIL|REFUSE|perf)' } | Select-Object -First 1)"
      if ($desc.Length -gt 100) { $desc = $desc.Substring(0, 100) }
      $desc += $waited
    }
  }
  if ($desc -match 'waited ([\d.]+) s') { $script:LandTimes['lock_wait_s'] += [double]$Matches[1] }
  if ($desc.Length -gt 140) { $desc = $desc.Substring(0, 140) }
  # What fails from here is not the gate's: the status post, then (submit) the verdict comments. A red gate keeps its step.
  $gateStep = $script:LandStep
  $script:LandStep = 'status'
  Set-Content -Path (Join-Path $dir 'gate.json') -Value (@{ sha = $sha; state = $state; description = $desc } | ConvertTo-Json)
  # GhX retries a 5xx first; a post that still fails is a failure after the commit like any other (undone).
  try { $null = GhX api "repos/{owner}/{repo}/statuses/$sha" -f "state=$state" -f 'context=astroray/gate' -f "description=$desc" }
  catch { Fail "prepare $Number sha $($sha.Substring(0, 9)): gate $state, but posting astroray/gate failed: $($_.Exception.Message)" }
  if ($state -ne 'success') { $script:LandStep = $gateStep; Fail "prepare $Number sha $($sha.Substring(0, 9)) astroray/gate $state" }
  if ($Mode -eq 'prepare') {
    $pr = GhX pr list --head $branch --state open --json number | ConvertFrom-Json
    if (-not $pr) { Write-Host "no PR yet: gh pr create --base main --head $branch --fill" }
  }
  $script:GatedSha = $sha
  Write-Host "PASS prepare $Number sha $($sha.Substring(0, 9)) astroray/gate $state"
}

function Open-LandPr([string]$branch) {
  # Open or reuse the PR: the hosted ci run starts here, on the pushed sha.
  $pr = @(GhX pr list --head $branch --state open --json number | ConvertFrom-Json)
  if ($pr.Count) { $script:PrNumber = $pr[0].number; return }
  $t = if ($Title) { $Title } else { ($script:TaskTitle -replace "^$Number\s+", "${Number}: ") }
  $bodyText = "Task $Number. Landed through tools/land.ps1.`n`n$([char]::ConvertFromUtf32(0x1F916)) Generated with [Claude Code](https://claude.com/claude-code)"
  $script:PrNumber = Invoke-LandingPrCreate $branch $t $bodyText
  Write-Host "PR #$($script:PrNumber) opened; hosted ci runs beside the canary and the gate"
}

function Find-CiRun([string]$branch, [string]$sha) {
  $runs = @(GhX run list --branch $branch --workflow ci --json 'databaseId,headSha' | ConvertFrom-Json)
  $m = @($runs | Where-Object { $_.headSha -eq $sha })
  if ($m.Count) { return $m[0].databaseId }
  return $null
}

function Wait-Ci([string]$branch, [string]$sha, [int]$pr) {
  # The hosted run must register within 5 min (else the PR is closed and reopened once, 3 min more), then
  # complete before the deadline. A failed run stops the landing with its id; nothing reruns it here.
  $run = $null
  $until = (Get-Date).AddMinutes(5)
  while (-not $run -and (Get-Date) -lt $until) { $run = Find-CiRun $branch $sha; if (-not $run) { Start-Sleep -Seconds 10 } }
  if (-not $run) {
    Write-Host "ci: no run registered for $($sha.Substring(0, 9)) in 5 min; closing and reopening PR #$pr once"
    $null = GhX pr close $pr
    $null = GhX pr reopen $pr
    $until = (Get-Date).AddMinutes(3)
    while (-not $run -and (Get-Date) -lt $until) { $run = Find-CiRun $branch $sha; if (-not $run) { Start-Sleep -Seconds 10 } }
  }
  if (-not $run) { Refuse "ci: no hosted run registered for $sha after reopening PR #$pr" }
  $deadline = (Get-Date).AddMinutes($CiDeadlineMin)
  while ($true) {
    $r = GhX run view $run --json 'status,conclusion,url' | ConvertFrom-Json
    if ($r.status -eq 'completed') {
      if ($r.conclusion -eq 'success') { Write-Host "ci: run $run success"; return }
      Fail "ci run $run concluded $($r.conclusion): $($r.url) (not rerun; read the log, fix, resubmit)"
    }
    if ((Get-Date) -gt $deadline) { Fail "ci run $run still $($r.status) after $CiDeadlineMin min: $($r.url) (not rerun)" }
    Start-Sleep -Seconds 20
  }
}

function Invoke-Merge {
  # Returns 'OK' (squash on origin/main, PASS printed) or 'RERUN' (main moved past the gated sha).
  $script:LandStep = 'merge'
  $task = Find-LandingTask $mainCheckout $Number
  if (-not $task) { Refuse "expected one branch task/$Number-*, found none" }
  $script:Task = $task
  $branch = $task.Branch; $wt = $task.Worktree
  if ($DryRun) {
    Write-Host "DRYRUN would: fetch; require origin/main ancestor of the gated sha (else 're-run prepare')"
    Write-Host "DRYRUN would: require PR head == gated sha, ci and astroray/gate success, lead comment REVIEW PASS <sha> (or REVIEW SKIP <sha> (O31)), evidence: comment if Look at: is not none"
    Write-Host "DRYRUN would: gh pr merge --squash, confirm on origin/main, PASS, then clean up $branch, worktree $wt and its out/"
    return 'OK'
  }
  $gj = if ($wt) { Join-Path $wt "out/land/$Number/gate.json" } else { '' }
  if (-not $gj -or -not (Test-Path $gj)) { Refuse "no out/land/$Number/gate.json in the worktree; run prepare first" }
  $gate = Get-Content $gj -Raw | ConvertFrom-Json
  $sha = $gate.sha
  $null = GitX fetch origin
  & git merge-base --is-ancestor origin/main $sha 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) { Write-Host 're-run prepare: origin/main moved past the gated sha'; return 'RERUN' }
  $pr = @(GhX pr list --head $branch --state open --json 'number,headRefOid' | ConvertFrom-Json)
  if ($pr.Count -ne 1) { Refuse "expected one open PR for $branch, found $($pr.Count)" }
  if ($pr[0].headRefOid -ne $sha) { Refuse "PR head $($pr[0].headRefOid) is not the gated sha $sha" }
  $n = $pr[0].number
  $script:LandStep = 'ci'
  $ci = $false
  $runs = GhX api "repos/{owner}/{repo}/commits/$sha/check-runs" | ConvertFrom-Json
  foreach ($r in $runs.check_runs) { if ($r.name -eq 'ci' -and $r.conclusion -eq 'success') { $ci = $true } }
  $st = @(GhX api "repos/{owner}/{repo}/commits/$sha/statuses" | ConvertFrom-Json)
  $g = $st | Where-Object { $_.context -eq 'astroray/gate' } | Select-Object -First 1
  if (-not $ci) { $c = $st | Where-Object { $_.context -eq 'ci' } | Select-Object -First 1; $ci = ($c -and $c.state -eq 'success') }
  if (-not $ci) { Refuse "ci is not success on $sha" }
  if (-not $g -or $g.state -ne 'success') { Refuse "astroray/gate is not success on $sha" 'gate' }
  Write-Host "ci success; astroray/gate success: $($g.description)"
  $script:LandStep = 'review'
  $lead = (GhX repo view --json owner --jq .owner.login)
  $cm = (GhX pr view $n --json comments | ConvertFrom-Json).comments | Where-Object { $_.author.login -eq $lead }
  $body = @($cm | ForEach-Object { $_.body }) -join "`n"
  $pass = [regex]::Matches($body, '(?m)^REVIEW PASS ([0-9a-f]{7,40})\b') | Where-Object { $sha.StartsWith($_.Groups[1].Value) }
  $skip = [regex]::Matches($body, '(?m)^REVIEW SKIP ([0-9a-f]{7,40}) \(O31\)') | Where-Object { $sha.StartsWith($_.Groups[1].Value) }
  if (-not $pass -and -not $skip) { Refuse "no lead comment 'REVIEW PASS $($sha.Substring(0, 9))' (or 'REVIEW SKIP <sha> (O31)')" }
  $look = Get-TaskField (Get-Content (Join-Path $wt "out/land/$Number/task.md") -Raw) 'Look at:'
  if ($look -and $look -notmatch '^none\b' -and $body -notmatch '(?m)^evidence:') { Refuse 'task has Look at: but no lead comment starting evidence:' 'evidence' }

  $script:LandStep = 'merge'
  Set-Location $mainCheckout
  $script:UndoTo = $null   # from here the branch is being merged; never reset it
  $mc = Invoke-LandingPrMerge $n $sha
  $null = GitX fetch origin
  & git merge-base --is-ancestor $mc origin/main 2>&1 | Out-Null
  if ($LASTEXITCODE -ne 0) { Refuse "squash commit $mc is not on origin/main" }
  $script:MergeSha = $mc; $script:MergePr = $n
  Write-Host "PASS merge $Number squash $($mc.Substring(0, 9)) on origin/main"
  return 'OK'
}

function Invoke-Submit {
  if ($DryRun) {
    Write-Host "DRYRUN plan: prepare: rebase, deletion commit, push, open or reuse the PR (hosted ci starts), then canary with scenes, Blender suites for a Blender diff, rebuild, gate, perf"
    Write-Host "DRYRUN plan: comment REVIEW $Verdict <sha>$(if ($Evidence) { '; comment evidence:' }); wait for hosted ci on that sha (deadline $CiDeadlineMin min, no rerun)"
    Write-Host "DRYRUN plan: merge (on 're-run prepare' prepare again, at most 3 attempts); PASS, best-effort cleanup, timing line, history"
    Invoke-Prepare
    Write-Host "PASS submit $Number (dry run: nothing pushed)"
    return
  }
  $attempts = 0
  $result = 'RERUN'
  while ($result -eq 'RERUN') {
    if ($attempts -ge 3) { Refuse "main moved on each of $attempts attempts; submit again when it is quiet" }
    $attempts++
    if ($attempts -gt 1) { Write-Host "submit: attempt $attempts of 3" }
    Invoke-Prepare
    $sha = $script:GatedSha
    $branch = (GitX branch --show-current)
    $n = $script:PrNumber
    $script:LandStep = 'review'
    $null = GhX pr comment $n --body $(if ($Verdict -eq 'PASS') { "REVIEW PASS $sha" } else { "REVIEW SKIP $sha (O31)" })
    if ($Evidence) { $null = GhX pr comment $n --body $(if ($Evidence -match '^evidence:') { $Evidence } else { "evidence: $Evidence" }) }
    Measure-LandPhase 'ci_wait_s' { Wait-Ci $branch $sha ([int]$n) }
    Measure-LandPhase 'merge_s' { $script:mergeResult = Invoke-Merge }
    $result = $script:mergeResult
  }
  Complete-Submit $attempts
}

function Complete-Submit([int]$attempts) {
  # After the PASS line: timing, history, the PR body table, then cleanup. None of it fails a merged landing.
  $times = $script:LandTimes
  $prev = $null
  try { $prev = Get-LandingLastGate $mainCheckout } catch { Write-Host "WARN land: last history line unreadable: $($_.Exception.Message)" }
  Write-Host (Format-LandingTiming $times $attempts)
  $gate = [math]::Round($times['gate_s'], 1)
  if ($prev -and $null -ne $prev.gate_s) { Write-Host ("gate {0:N1} s ({1:+0.0;-0.0;+0.0} s against task {2})" -f $gate, ($gate - [double]$prev.gate_s), $prev.task) }
  else { Write-Host "gate $('{0:N1}' -f $gate) s (no earlier landing line)" }
  $extra = [ordered]@{ verdict = $Verdict; attempts = $attempts }
  if ($script:FirstCommit) { $extra['first_commit'] = $script:FirstCommit }
  foreach ($k in 'rebase_s', 'scenes_s', 'canary_s', 'blender_suites_s', 'gate_s', 'ci_wait_s', 'merge_s', 'lock_wait_s', 'perf_s', 'perf_shares_s') { if ($times.Contains($k)) { $extra[$k] = [math]::Round($times[$k], 1) } }
  Write-LandOutcome 'merged' '' $extra
  try {
    $table = "`n`n| phase | seconds |`n|---|---|`n" + ((@($times.Keys) | ForEach-Object { "| $($_ -replace '_s$', '') | $('{0:N1}' -f $times[$_]) |" }) -join "`n") + "`n| attempts | $attempts |"
    $old = (GhX pr view $script:MergePr --json body | ConvertFrom-Json).body
    $null = GhX pr edit $script:MergePr --body ($old + $table)
  } catch { Write-Host "WARN land: PR body not updated with timings: $($_.Exception.Message)" }
}

try {
  # Rule 5: a redirected history is said aloud, so a run is never silently kept out of the real file.
  if ($env:ASTRORAY_LAND_HISTORY) { Write-Host "history: ASTRORAY_LAND_HISTORY redirects the history to $($env:ASTRORAY_LAND_HISTORY)" }
  # merge takes no landing marker, so there is nothing to queue behind: say so instead of ignoring the switch.
  if ($Mode -eq 'history-export') {
    # The lead's copy of the live history into the tracked per-machine file (the live file stays the append file).
    $tracked = Join-Path $root "docs/retro/land-history-$(Get-ArMachineId).jsonl"
    $added = Export-LandingHistory (Get-LandingHistoryPath $mainCheckout) $tracked
    Write-Host "history-export: $added line(s) added to $tracked"
    exit 0
  }
  if (-not $Number) { Write-Host "REFUSE land: $Mode needs a task number"; exit 1 }
  if ($Mode -eq 'merge' -and $Queue) { Refuse '-Queue applies to prepare and submit; merge takes no landing marker and does not wait' 'usage' }
  if ($Mode -ne 'merge') {
    if ($Mode -eq 'submit') {
      if ($Verdict -notin 'PASS', 'SKIP') { Refuse "submit needs a verdict: land.ps1 submit $Number PASS|SKIP" 'review' }
      $tf = @(Get-ChildItem (Join-Path $root 'tasks') -Filter "$Number-*.md")
      if ($tf.Count -eq 1) {
        $look = Get-TaskField (Get-Content $tf[0].FullName -Raw) 'Look at:'
        if ($look -and $look -notmatch '^none\b' -and -not $Evidence) { Refuse "task $Number has Look at: ($look); view the images and pass -Evidence 'what you saw'" 'evidence' }
      }
    }
    Assert-Idle
  }
  if (-not $env:ASTRORAY_DEPS_CACHE) { $env:ASTRORAY_DEPS_CACHE = Join-Path $mainCheckout 'third_party/_cache' }
  switch ($Mode) {
    'prepare' { Invoke-Prepare }
    'merge' {
      if ((Invoke-Merge) -eq 'RERUN') { Write-LandOutcome 'refused' 'merge'; exit 1 }
      Write-LandOutcome 'merge_finished'
      if (-not $DryRun) { $null = Invoke-LandingCleanup -Main $mainCheckout -Task $script:Task }
    }
    'submit' {
      Invoke-Submit
      if (-not $DryRun) { $null = Invoke-LandingCleanup -Main $mainCheckout -Task $script:Task }
    }
  }
} catch {
  Undo-LandCommit
  Write-Host "FAIL land $Mode ${Number}: $($_.Exception.Message)"
  if (-not $script:LandDone -and $Mode -ne 'history-export') { Write-LandOutcome 'failed' }
  exit 1
} finally {
  Exit-LandRunning
}
