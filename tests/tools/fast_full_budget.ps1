# SPDX-License-Identifier: Apache-2.0
# B-10 (0009 d13, ruling 118, owner decision 47): Get-ArFullVerdict on canned step lists and a canned gate.json. A run
# within 1,200 s net passes and names no slow steps; one over it fails on the reference machine and names the three slowest
# steps in order (the nested gate's flattened as gate/<step>, its builds and the full tier's build probe left out); the
# gate's build and compile seconds and the probe build are subtracted before the comparison; another machine id prints
# `off-reference` and passes; the full table beyond the 20-line cap reaches the log. No tier is run. Run by tests/tools/run_fast.ps1.
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).Path
. (Join-Path $root 'tools/lib/python.ps1')
. (Join-Path $root 'tools/lib/machine.ps1')
. (Join-Path $root 'tools/lib/summary.ps1')
$bad = 0
function Check([string]$what, [bool]$ok, $out = $null) {
  if (-not $ok) { Write-Host "FAIL fast_full_budget: $what"; if ($null -ne $out) { Write-Host "  $($out | Out-String)" }; $script:bad++ }
}
function S([string]$n, [double]$s) { [pscustomobject]@{ name = $n; seconds = $s; pass = $true } }
$gate = [pscustomobject]@{ tier = 'gate'; seconds = 150.0; waited = 2.0; steps = @(
    (S 'fast' 9), (S 'build dev' 40), (S 'compile timing' 30), (S 'analytic cuda' 23), (S 'blender smoke' 22)) }
# The gate step's wall time is its net seconds plus the 70 s of build dev and compile timing that the gate keeps off its clock.
$steps = @((S 'gate' 220), (S 'tools fixtures' 60), (S 'blender suite' 100), (S 'denoise check' 424), (S 'build probe' 50), (S 'cpu full tests' 15))
$ref = 'rtx5070ti-8c16t'
$saveEnv = $env:ASTRORAY_OFF_REFERENCE
try {
  $script:ArMachineIdForTest = $ref
  # Wall 1,100 s: 70 s gate builds and 50 s probe build leave 980 s.
  $v = Get-ArFullVerdict -Steps $steps -Gate $gate -Seconds 1100 -Limit 1200
  Check 'under the limit passes' ($v.Verdict -eq 'PASS') $v
  Check 'the gate builds and the probe build are subtracted' ([math]::Abs($v.Net - 980.0) -lt 1e-6 -and [math]::Abs($v.Excluded - 120.0) -lt 1e-6) $v
  Check 'under the limit prints no slow list' ($v.Slowest.Count -eq 0 -and $v.SlowText -eq '') $v
  # Wall 1,260 s is 1,140 s net: the excluded seconds keep it passing; 1,330 s is 1,210 s net and fails.
  $v = Get-ArFullVerdict -Steps $steps -Gate $gate -Seconds 1260 -Limit 1200
  Check 'a wall time over the limit passes when the excluded seconds bring it under' ($v.Verdict -eq 'PASS') $v
  $v = Get-ArFullVerdict -Steps $steps -Gate $gate -Seconds 1330 -Limit 1200
  Check 'over the limit fails on the reference machine' ($v.Verdict -eq 'FAIL') $v
  Check 'the three slowest steps in order, the gate flattened, builds left out' ((@($v.Slowest | ForEach-Object { $_.name }) -join ',') -eq 'denoise check,blender suite,tools fixtures') $v
  Check 'the slowest text names them with seconds' ($v.SlowText -eq 'denoise check 424.0 s, blender suite 100.0 s, tools fixtures 60.0 s') $v
  Check 'a failing verdict does not waive the summary comparison' (-not $v.Waive) $v
  $v = Get-ArFullVerdict -Steps $steps -Gate $gate -Seconds 1100 -Limit 1200
  Check 'a plain pass does not waive' (-not $v.Waive) $v
  # A machine with a B-10 profile: the verdict is PASS with a profile line and a derived limit above 1,200 s. The summary
  # must not compare the net against 1,200 s again, so the verdict says Waive; its slowest steps are still named.
  $prof = { param($m, $l) [pscustomobject]@{ Verdict = 'PASS'; Limit = 1500.0; Line = 'profile profbox-4c8t B-10: 1210 s against 1200 s, limit 1500 s' } }
  $v = Get-ArFullVerdict -Steps $steps -Gate $gate -Seconds 1330 -Limit 1200 -Resolve $prof
  Check 'a profile pass above the reference limit waives the summary comparison and keeps its line' ($v.Verdict -eq 'PASS' -and $v.Waive -and $v.Line -like 'profile profbox-4c8t B-10:*' -and $v.Limit -eq 1500) $v
  Check 'a profile pass above the reference limit names its slowest steps' ($v.Slowest.Count -eq 3) $v
  # The excluded seconds leave the tier clock inside the function (the summary compares the clock, not this verdict).
  $before = $script:ArExcluded
  $v = Get-ArFullVerdict -Steps $steps -Gate $gate -Seconds 1100 -Limit 1200
  Check 'the excluded seconds are added to the tier clock exactly once' ([math]::Abs(($script:ArExcluded - $before) - 120.0) -lt 1e-6) ($script:ArExcluded - $before)
  # The budgets.toml limit in seconds: B-10's 20 is minutes; a unit it does not know is refused.
  Check 'B-10 20 min is 1,200 s' ((Get-ArBudgetSeconds ([pscustomobject]@{ limit = 20; unit = 'min' }) 'B-10') -eq 1200.0)
  Check 'a row in seconds is read as seconds' ((Get-ArBudgetSeconds ([pscustomobject]@{ limit = 0.41; unit = 's' }) 'B-12') -eq 0.41)
  foreach ($entry in @([pscustomobject]@{ limit = 5; unit = 'ms' }, [pscustomobject]@{ limit = 5; unit = '' }, $null)) {
    $threw = $false
    try { $null = Get-ArBudgetSeconds $entry 'B-xx' } catch { $threw = $true }
    Check "an unknown unit or a missing row is refused ($($entry.unit))" $threw
  }
  # A gate step that is the slowest shows as gate/<step>.
  $big = [pscustomobject]@{ tier = 'gate'; seconds = 100.0; waited = 0.0; steps = @((S 'build dev' 500), (S 'analytic cuda' 400), (S 'analytic cpu' 300), (S 'scenes' 1)) }
  $v = Get-ArFullVerdict -Steps @((S 'gate' 700), (S 'cpu full tests' 20)) -Gate $big -Seconds 1900 -Limit 1200
  Check 'a gate step is named gate/<step> and the gate build step is not listed' ((@($v.Slowest | ForEach-Object { $_.name }) -join ',') -eq 'gate/analytic cuda,gate/analytic cpu,cpu full tests') $v
  # Another machine prints and passes.
  $script:ArMachineIdForTest = 'fakebox-4c8t'
  $v = Get-ArFullVerdict -Steps $steps -Gate $gate -Seconds 1330 -Limit 1200
  Check 'another machine id prints off-reference and passes' ($v.Verdict -eq 'OFF' -and $v.Line -like 'off-reference fakebox-4c8t B-10:*') $v
  Check 'the off-reference run still names its slowest steps' ($v.Slowest.Count -eq 3) $v
  # Hosted ci has no machine id: the limit alone.
  $v = Get-ArFullVerdict -Steps $steps -Gate $gate -Seconds 1330 -Limit 1200 -NoMachine
  Check 'no machine id: over the limit fails' ($v.Verdict -eq 'FAIL') $v
  # The summary's console table stays at 20 lines, the log keeps every step.
  $script:ArMachineIdForTest = $ref
  Start-ArSummary 'fixture'
  1..25 | ForEach-Object { Add-ArStep "step $_" 1.0 $true }
  $out = @(Complete-ArSummary -Pass $true 6>&1 | ForEach-Object { "$_" })
  $logLines = @(Get-Content (Join-Path $root 'out/check/fixture.log'))
  Check 'the console table is cut at 20 lines' (($out | Where-Object { $_ -like 'ok *' }).Count -eq 18 -and $out -contains '... more steps in the log') $out
  Check 'the log keeps all 25 steps' (@($logLines | Where-Object { $_ -like 'ok   step *' }).Count -eq 25) $logLines
  Remove-Item (Join-Path $root 'out/check/fixture.log'), (Join-Path $root 'out/check/fixture.json') -ErrorAction SilentlyContinue
} finally {
  $script:ArMachineIdForTest = ''
  if ($null -ne $saveEnv) { $env:ASTRORAY_OFF_REFERENCE = $saveEnv } else { Remove-Item Env:ASTRORAY_OFF_REFERENCE -ErrorAction SilentlyContinue }
}
if ($bad) { exit 1 }
Write-Host 'PASS fast_full_budget'
