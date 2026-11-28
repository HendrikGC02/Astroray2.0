# SPDX-License-Identifier: Apache-2.0
# Step collector and the 20-line summary with its JSON (0009 d9). Dot-source this file.
$script:ArSteps = @()
$script:ArTier = ''
$script:ArClock = $null
$script:ArExcluded = 0.0
$script:ArRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)

function Start-ArSummary {
  # Call after the locks are held so the tier time excludes lock wait.
  param([Parameter(Mandatory)][string]$Tier)
  $script:ArTier = $Tier
  $script:ArSteps = @()
  $script:ArExcluded = 0.0
  $script:ArClock = [Diagnostics.Stopwatch]::StartNew()
  $dir = Join-Path $script:ArRoot 'out/check'
  New-Item -ItemType Directory -Force $dir | Out-Null
  Set-Content -Path (Join-Path $dir "$Tier.log") -Value "$Tier $(Get-Date -Format o)"
}

function Add-ArExcluded {
  # A lock wait inside the run is not work (0009 d8): it leaves the tier time as well as the budget.
  param([Parameter(Mandatory)][double]$Seconds)
  $script:ArExcluded += $Seconds
}

function Get-ArSeconds {
  return [math]::Max(0.0, $script:ArClock.Elapsed.TotalSeconds - $script:ArExcluded)
}

function Add-ArStep {
  param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][double]$Seconds, [bool]$Pass = $true)
  $script:ArSteps += [pscustomobject]@{ name = $Name; seconds = [math]::Round($Seconds, 2); pass = $Pass }
}

function Complete-ArSummary {
  # Budget is $null while the tier has no budget row.
  # OverWaived: the tier is over its budget and passes on purpose (off-reference machine, owner decision 47): the budget
  # stays in the last line and the Reason says why.
  param([bool]$Pass = $true, [double]$Waited = 0, $Budget = $null, [string]$Reason = '', [switch]$OverWaived)
  $secs = Get-ArSeconds
  $dir = Join-Path $script:ArRoot 'out/check'
  $sha = (& git -C $script:ArRoot rev-parse --short HEAD 2>$null)
  $over = ($null -ne $Budget) -and ($secs -gt $Budget) -and -not $OverWaived
  $ok = $Pass -and -not $over
  $bt = if ($null -ne $Budget) { "$Budget s" } else { 'n/a' }
  $lines = @()
  foreach ($s in $script:ArSteps) {
    $lines += ("{0,-4} {1} {2:N1} s" -f ($(if ($s.pass) { 'ok' } else { 'FAIL' })), $s.name, $s.seconds)
  }
  # The console keeps the 20-line cap (0009 d9); the log keeps every step, so a slow run can be read step by step.
  $table = $lines
  if ($lines.Count -gt 19) { $lines = @($lines[0..17]) + @("... more steps in the log") }
  $word = if ($ok) { 'PASS' } else { 'FAIL' }
  $tail = ("{0} {1} {2:N1} s (budget {3}, waited {4:N1} s)" -f $word, $script:ArTier, $secs, $bt, $Waited)
  if ($Reason) { $tail += " $Reason" }
  $lines += $tail
  $lines | ForEach-Object { Write-Host $_ }
  Add-Content -Path (Join-Path $dir "$($script:ArTier).log") -Value ($table + @($tail))
  $json = [ordered]@{
    tier = $script:ArTier; pass = $ok; seconds = [math]::Round($secs, 2); waited = [math]::Round($Waited, 2)
    budget = $Budget; sha = "$sha"; steps = @($script:ArSteps)
  }
  $json | ConvertTo-Json -Depth 4 | Set-Content -Path (Join-Path $dir "$($script:ArTier).json")
  return $ok
}

# Build steps of the full tier's own list that B-10's clock leaves out (ruling 118; the nested gate's builds and compile
# timing leave it through the gate's own seconds, below). A task that adds a build step to `full` names it here.
$script:ArFullBuildSteps = @('build probe')
# The gate's steps that are builds or compile timing (check.ps1 gate table, Build = $true): not work in the slowest list.
$script:ArGateBuildSteps = @('build dev', 'compile timing')

function Get-ArSlowestSteps {
  # The $n slowest counted steps, the nested gate's steps flattened as gate/<step> (its build steps and the `gate` step's
  # own wall time left out). Steps: objects with name and seconds; Gate: the nested gate's JSON object, or $null.
  param([Parameter(Mandatory)][int]$N, [Parameter(Mandatory)]$Steps, $Gate = $null, [string[]]$Skip = $script:ArFullBuildSteps)
  $rows = @()
  foreach ($s in @($Steps)) {
    if ($s.name -eq 'gate' -and $Gate) { continue }
    if ($s.name -in $Skip) { continue }
    $rows += [pscustomobject]@{ name = "$($s.name)"; seconds = [double]$s.seconds }
  }
  if ($Gate) {
    foreach ($s in @($Gate.steps)) {
      if ($s.name -in $script:ArGateBuildSteps) { continue }
      $rows += [pscustomobject]@{ name = "gate/$($s.name)"; seconds = [double]$s.seconds }
    }
  }
  return @($rows | Sort-Object @{ Expression = 'seconds'; Descending = $true }, name | Select-Object -First $N)
}


function Get-ArBudgetSeconds {
  # A budgets.toml row's limit in seconds, for the rows the tiers read as seconds (B-08, B-10, B-12). A unit it does not
  # know throws: a limit is never read in the wrong unit.
  param([Parameter(Mandatory)]$Entry, [Parameter(Mandatory)][string]$Id)
  if ($null -eq $Entry) { throw "budgets.toml has no limit for $Id" }
  switch ("$($Entry.unit)") {
    's' { return [double]$Entry.limit }
    'min' { return [double]$Entry.limit * 60.0 }
    default { throw "budgets.toml $Id has unit '$($Entry.unit)', expected s or min" }
  }
}

function Get-ArFullVerdict {
  # B-10 (ruling 118): `check full` wall time less the nested gate's build steps and compile timing (the gate step's wall
  # time less the gate's own net seconds, which also holds the gate's lock waits and start-up: its waits join `waited`) and
  # less the full tier's own build steps. Cold reference renders count. Seconds is the clock before those exclusions
  # (default: now); the excluded seconds leave the tier clock here, once, so the summary's own comparison sees the net.
  # Limit in seconds. Verdict as Resolve-ArTimingRow (PASS, FAIL, OFF). Waive: the verdict passes although the net is over
  # Limit (off-reference, or a profile's derived limit): the summary must not compare against Limit again. The slowest
  # three steps whenever the net is over Limit. Resolve: a test's stand-in for Resolve-ArTimingRow.
  param([Parameter(Mandatory)]$Steps, $Gate = $null, [double]$Seconds = (Get-ArSeconds), [Parameter(Mandatory)][double]$Limit,
    [string[]]$BuildSteps = $script:ArFullBuildSteps, [switch]$NoMachine, [scriptblock]$Resolve = $null)
  $gateEx = 0.0
  $gs = @(@($Steps) | Where-Object { $_.name -eq 'gate' })
  if ($Gate -and $gs.Count -gt 0) { $gateEx = [math]::Max(0.0, [double]$gs[0].seconds - [double]$Gate.seconds) }
  $buildEx = [double](@(@($Steps) | Where-Object { $_.name -in $BuildSteps } | Measure-Object -Property seconds -Sum).Sum)
  Add-ArExcluded ($gateEx + $buildEx)
  $net = [math]::Max(0.0, $Seconds - $gateEx - $buildEx)
  $v = if ($Resolve) { & $Resolve $net $Limit } else { Resolve-ArTimingRow -Row 'B-10' -Measured $net -Limit $Limit -NoMachine:$NoMachine }
  $slow = @()
  if ($net -gt $Limit) { $slow = Get-ArSlowestSteps -N 3 -Steps $Steps -Gate $Gate -Skip $BuildSteps }
  return [pscustomobject]@{ Verdict = $v.Verdict; Limit = $v.Limit; Line = $v.Line; Net = $net; Excluded = ($gateEx + $buildEx)
    Waive = ($v.Verdict -ne 'FAIL' -and ($v.Verdict -ne 'PASS' -or [bool]$v.Line))
    GateExcluded = $gateEx; BuildExcluded = $buildEx; Slowest = $slow
    SlowText = (($slow | ForEach-Object { "{0} {1:N1} s" -f $_.name, $_.seconds }) -join ', ') }
}
