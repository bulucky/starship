#Requires -Version 7.2
# pwsh -NoProfile -File .\scripts\verify-py-env-win11.ps1
[CmdletBinding()]
param(
    [ValidateRange(3, 100)][int]$Samples = 20,
    [Parameter(DontShow)][switch]$Isolated
)

# Keep activation, prompt hooks and environment variables out of the caller.
if (-not $Isolated) {
    & (Join-Path $PSHOME 'pwsh.exe') -NoLogo -NoProfile -NonInteractive -File $PSCommandPath -Isolated -Samples $Samples
    if ($LASTEXITCODE) { throw "Verification failed (exit $LASTEXITCODE)" }
    return
}

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$root = Split-Path $PSScriptRoot -Parent
$work = Join-Path ([IO.Path]::GetTempPath()) ("starship-py-" + [guid]::NewGuid())
$glyph = [char]0xe73c
$green = "`e[1;38;2;166;218;149m$glyph"
$gray = "`e[38;2;165;173;203m$glyph"

function Test-PythonIcon([string]$Label, [string]$Expected, [switch]$ShowPrompt) {
    $script:StarshipWeatherLastPoll = [DateTimeOffset]::UtcNow
    $errorsBefore = $global:Error.Count
    $global:LASTEXITCODE = 42
    Invoke-Starship-PreCommand
    if ($global:LASTEXITCODE -ne 42) { throw "$Label changed the previous exit code" }
    if ($global:Error.Count -ne $errorsBefore) { throw "$Label changed the error history" }
    $text = (& starship prompt '--terminal-width=120' '--status=42') -join "`n"
    if ($LASTEXITCODE -or -not $text) { throw "$Label failed to render" }
    $count = [regex]::Matches($text, [string]$glyph).Count
    if ($count -ne [int][bool]$Expected -or ($Expected -and -not $text.Contains($Expected))) {
        throw "$Label returned the wrong icon count or ANSI color. Prompt: $text"
    }
    Write-Host "PASS  $Label"
    if ($ShowPrompt) { Write-Host $text }
}

function Measure-PythonIcon([string]$State) {
    # Compare a prompt without the two indicators with the actual detector + prompt.
    $baseline = [Collections.Generic.List[double]]::new()
    $current = [Collections.Generic.List[double]]::new()
    foreach ($i in 0..$Samples) {
        foreach ($variant in 0, 1) {
            $env:STARSHIP_CONFIG = $configs[$variant]
            $watch = [Diagnostics.Stopwatch]::StartNew()
            if ($variant) { Update-StarshipPythonEnv }
            $null = & starship prompt '--terminal-width=120'
            $watch.Stop()
            if ($LASTEXITCODE) { throw "Benchmark failed during $State" }
            if ($i -eq 0) { continue }
            if ($variant) { $current.Add($watch.Elapsed.TotalMilliseconds) }
            else { $baseline.Add($watch.Elapsed.TotalMilliseconds) }
        }
    }
    $baseline.Sort()
    $current.Sort()
    $lo = ($Samples - 1) -shr 1
    $hi = $Samples -shr 1
    [pscustomobject]@{
        State = $State
        BeforeMs = [math]::Round(($baseline[$lo] + $baseline[$hi]) / 2, 3)
        AfterMs = [math]::Round(($current[$lo] + $current[$hi]) / 2, 3)
    }
}

$null = Get-Command -Name @('starship', 'uv') -CommandType Application
$null = New-Item -ItemType Directory -Path $work
try {
    $env:STARSHIP_SHELL = 'pwsh'
    $env:STARSHIP_CACHE = Join-Path $work 'logs'
    $env:UV_CACHE_DIR = Join-Path $work 'uv-cache'
    $env:VIRTUAL_ENV = $null
    $env:VIRTUAL_ENV_DISABLE_PROMPT = '1'
    $env:STARSHIP_WEATHER = $null
    $env:STARSHIP_PY_UV = $env:STARSHIP_PY_OTHER = 'stale'
    $env:GIT_OPTIONAL_LOCKS = '0'

    # Only copy TOML. No weather worker or user profile is run in this test.
    $configs = @((Join-Path $work 'baseline.toml'), (Join-Path $work 'starship.toml'))
    $toml = [IO.File]::ReadAllText((Join-Path $root 'starship.toml'))
    [IO.File]::WriteAllText($configs[0], $toml.Replace('${env_var.py_uv}${env_var.py_other}', ''))
    [IO.File]::WriteAllText($configs[1], $toml)
    $env:STARSHIP_CONFIG = $configs[1]
    . (Join-Path $root 'shell/weather.ps1')

    # Use the same installed interpreter for both creators. No downloads or pip.
    $uvEnv = Join-Path $work 'uv env'
    $standard = Join-Path $work 'standard env'
    & uv venv '--no-project' '--no-config' '--offline' '--no-python-downloads' '--python' '>=3.10' $uvEnv
    if ($LASTEXITCODE) { throw 'uv requires a locally installed Python >= 3.10' }
    & (Join-Path $uvEnv 'Scripts/python.exe') -I -m venv '--without-pip' $standard
    if ($LASTEXITCODE) { throw 'python -m venv failed' }

    Test-PythonIcon 'Inactive, inherited markers cleared' '' -ShowPrompt
    $results = @(Measure-PythonIcon 'Inactive')
    . (Join-Path $uvEnv 'Scripts/activate.ps1')
    Test-PythonIcon 'uv activation: green' $green -ShowPrompt
    $results += Measure-PythonIcon 'uv'
    deactivate
    Test-PythonIcon 'uv deactivation' ''
    . (Join-Path $standard 'Scripts/Activate.ps1')
    Test-PythonIcon 'Standard venv activation: gray' $gray -ShowPrompt
    $results += Measure-PythonIcon 'venv'
    deactivate
    Test-PythonIcon 'Standard venv deactivation' ''

    $env:VIRTUAL_ENV = $work
    Test-PythonIcon 'Missing metadata: gray' $gray
    $cfg = Join-Path $work 'pyvenv.cfg'
    [IO.File]::WriteAllText($cfg, "home = C:\Python`r`nuv = 0.13.8")
    Test-PythonIcon 'Same path, uv marker added: green' $green
    [IO.File]::WriteAllLines($cfg, @('prompt = uv', '# uv = 0.13.8'))
    Test-PythonIcon 'Same path, marker removed: gray' $gray
    $env:VIRTUAL_ENV = $null
    Test-PythonIcon 'Inactive again' ''
    Write-Host "Median of $Samples runs in milliseconds (Starship only vs. detector + Starship)"
    $results | Format-Table -AutoSize
} finally {
    [IO.Directory]::Delete($work, $true)
}
