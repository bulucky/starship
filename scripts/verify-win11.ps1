#Requires -Version 7.2
# Run with pwsh -NoProfile -File .\scripts\verify-win11.ps1 from this checkout.
[CmdletBinding()]
param(
    [ValidateRange(3, 100)][int]$Samples = 20,
    [string]$Baseline = '5f042a9',
    [Parameter(DontShow)][string]$CaseDir
)
Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Get-Median([double[]]$Values) {
    $sorted = @($Values | Sort-Object)
    $middle = $sorted.Count -shr 1
    if ($sorted.Count % 2) { return $sorted[$middle] }
    return ($sorted[$middle - 1] + $sorted[$middle]) / 2
}

if ($CaseDir) {
    # This branch always runs in a disposable, profile-free pwsh process.
    if ((Split-Path (Split-Path $CaseDir -Parent) -Leaf) -notlike 'starship-verify-*' -or
        (Test-Path -LiteralPath (Join-Path $CaseDir 'weather.local.json'))) {
        throw 'Expected an isolated verification directory'
    }
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
    $optimized = (Split-Path $CaseDir -Leaf) -eq 'after'
    $env:STARSHIP_CONFIG = Join-Path $CaseDir 'starship.toml'
    $env:STARSHIP_CACHE = Join-Path $CaseDir 'starship-cache'
    $env:STARSHIP_WEATHER_CACHE_DIR = Join-Path $CaseDir 'weather-cache'
    $env:STARSHIP_SHELL = 'pwsh'
    $env:PYTHONDONTWRITEBYTECODE = '1'
    $env:UV_OFFLINE = '1'
    $env:UV_CACHE_DIR = Join-Path $CaseDir 'uv-cache'
    $env:STARSHIP_WEATHER_LATITUDE = $env:STARSHIP_WEATHER_LONGITUDE = $null
    $env:STARSHIP_WEATHER = $env:STARSHIP_OS_ICON = $null

    # Test the real script with synthetic data. Make the benchmark independent
    # of local time, the user's location and whether it is currently rest time.
    $fixture = @'
import sys, time
from pathlib import Path
from unittest.mock import patch
root = Path(sys.argv[1])
sys.path.insert(0, str(root / "scripts"))
import weather as w

cfg = w.settings()
paths = w.paths(cfg)
t = w.datetime(2026, 6, 1, 12, tzinfo=cfg["appearance"]["timezone"]).timestamp()
data = {"fetched_at": t, "current": {"weather_code": 0, "is_day": 1, "temperature_2m": 22}}
w.write_json(paths["data"], data)
with patch.object(w, "spawn_worker") as spawn:
    assert w.prompt(cfg, paths, t) == w.display(cfg, data, t)
    if root.name == "after":
        payload = w.prompt(cfg, paths, t, include_expiry=True).split("\t")
        assert payload[:2] == ["#eed49f", "f522"] and int(payload[2]) == t + 141
        assert payload[3] == paths["data"].stem
    assert not spawn.called
    assert w.prompt(cfg, paths, t + 900)
    spawn.assert_called_once()
    w.release_lock(paths["lock"])
    assert w.prompt(cfg, paths, t + 1199)
    spawn.assert_called_once()
    assert w.prompt(cfg, paths, t + 1200)
    assert spawn.call_count == 2
    w.release_lock(paths["lock"])
    assert not w.prompt(cfg, paths, t + 7201)
    w.release_lock(paths["lock"])
    calls = spawn.call_count
    assert w.prompt(cfg, paths, t + 14 * 3600).endswith("\tf04b2")
    assert spawn.call_count == calls
now = time.time()
local = w.datetime.fromtimestamp(now, cfg["appearance"]["timezone"])
stops = [{"time": f"{(local.hour + h) % 24:02d}:00", "color": "#8aadf4"} for h in (-1, 2)]
w.write_json(root / "weather.local.json", {"appearance": {"color_stops": stops}})
data["fetched_at"] = now - 30
w.write_json(paths["data"], data)
w.write_json(paths["attempt"], {"at": now})
'@
    $fixture | & uv run --no-project --no-config --no-python-downloads --offline --python '>=3.10' python - $CaseDir
    if ($LASTEXITCODE) { throw 'Offline refresh/expiry check failed' }

    . (Join-Path $CaseDir 'shell/weather.ps1')
    $global:LASTEXITCODE = 42
    Invoke-Starship-PreCommand
    if ($global:LASTEXITCODE -ne 42) { throw 'Last exit code changed' }
    $expected = "`e[1;38;2;138;173;244m$([char]0xf522)`e[0m"
    if ($env:STARSHIP_WEATHER -cne $expected) { throw 'Weather color or glyph mismatch' }
    if ($optimized) {
        if (-not $env:STARSHIP_OS_ICON -or $env:STARSHIP_OS_ICON -cne (& starship module os)) {
            throw 'OS symbol mismatch'
        }
        $memo = $script:StarshipWeatherMemo
        $script:StarshipWeatherLastPoll = $null
        Update-StarshipWeather
        if (-not $memo -or -not [object]::ReferenceEquals($memo, $script:StarshipWeatherMemo)) {
            throw 'Next eligible poll failed to reuse the cached result'
        }
        $localConfig = Join-Path $CaseDir 'weather.local.json'
        $original = [IO.File]::ReadAllText($localConfig)
        [IO.File]::WriteAllText($localConfig, $original.Replace('#8aadf4', '#eed49f'))
        $script:StarshipWeatherLastPoll = $null
        Update-StarshipWeather
        if ($env:STARSHIP_WEATHER -cne $expected.Replace('138;173;244', '238;212;159')) {
            throw 'Local configuration failed to invalidate the cache'
        }
        [IO.File]::WriteAllText($localConfig, $original)
        $script:StarshipWeatherLastPoll = $null
        Update-StarshipWeather
        $dataPath = Join-Path $env:STARSHIP_WEATHER_CACHE_DIR ($script:StarshipWeatherMemo.Key + '.json')
        $data = [IO.File]::ReadAllText($dataPath)
        [IO.File]::WriteAllText($dataPath, ($data -replace '"weather_code": 0', '"weather_code": 3'))
        $script:StarshipWeatherLastPoll = $null
        Update-StarshipWeather
        if ($env:STARSHIP_WEATHER -cne $expected.Replace([char]0xf522, [char]0xf0c2)) {
            throw 'Updated weather data did not replace the cached glyph'
        }
        [IO.File]::WriteAllText($dataPath, $data)
        $script:StarshipWeatherLastPoll = $null
        Update-StarshipWeather
    }
    $result = [ordered]@{ Case = (Split-Path $CaseDir -Leaf) }
    foreach ($kind in 'Quick', 'Poll', 'Recompute') {
        $times = foreach ($i in 0..$Samples) {
            if ($kind -ne 'Quick') { $script:StarshipWeatherLastPoll = $null }
            if ($optimized -and $kind -eq 'Recompute') { $script:StarshipWeatherMemo.Until = 0 }
            $watch = [Diagnostics.Stopwatch]::StartNew()
            Invoke-Starship-PreCommand
            $lines = & starship prompt '--terminal-width=100' '--status=1'
            $watch.Stop()
            if ($LASTEXITCODE -or $env:STARSHIP_WEATHER -cne $expected) { throw "Failed during $kind" }
            if ($i -gt 0) { $watch.Elapsed.TotalMilliseconds }
        }
        $result[$kind + 'Ms'] = [Math]::Round((Get-Median $times), 2)
    }
    # Normalize only the clock. Keep all spacing, ANSI styles and line breaks.
    $result['Prompt'] = ($lines -join "`n") -replace '\d{2}:\d{2}', 'HH:MM'
    if (-not $result['Prompt'].Contains([char]0xf522)) { throw 'Weather missing from prompt' }
    $result | ConvertTo-Json -Compress -EscapeHandling EscapeNonAscii
    exit 0
}

$root = Split-Path $PSScriptRoot -Parent
$work = Join-Path ([IO.Path]::GetTempPath()) ("starship-verify-" + [guid]::NewGuid())
$files = 'starship.toml', 'weather.json', 'shell/weather.ps1', 'scripts/weather.py'
$pwsh = (Get-Process -Id $PID).Path
foreach ($tool in 'uv', 'starship') { $null = Get-Command $tool -CommandType Application }
$null = New-Item -ItemType Directory -Path $work
try {
    $after = Join-Path $work 'after'
    foreach ($name in $files) {
        $dest = Join-Path $after $name
        $null = [IO.Directory]::CreateDirectory((Split-Path $dest -Parent))
        [IO.File]::Copy((Join-Path $root $name), $dest)
    }
    $cases = @('after')
    if ((Get-Command git -ErrorAction Ignore) -and (Test-Path (Join-Path $root '.git'))) {
        $zip = Join-Path $work 'before.zip'
        & git -C $root archive '--format=zip' "--output=$zip" $Baseline '--' @files
        if ($LASTEXITCODE -eq 0) {
            Expand-Archive -LiteralPath $zip -DestinationPath (Join-Path $work 'before')
            $cases = 'before', 'after'
        }
    }
    if ($cases.Count -eq 1) { Write-Warning "Baseline $Baseline unavailable. Checking current files only." }
    $results = foreach ($case in $cases) {
        $json = & $pwsh -NoProfile -NoLogo -NonInteractive -File $PSCommandPath -CaseDir (Join-Path $work $case) -Samples $Samples
        if ($LASTEXITCODE) { throw "Verification failed for $case" }
        $json | ConvertFrom-Json
    }
    if ($cases.Count -eq 2 -and -not $results[0].Prompt.Equals($results[1].Prompt)) {
        throw 'Prompt output differs from baseline'
    }
    Write-Host "PASS ($Samples samples per case, median milliseconds, hook + Starship prompt)"
    $results | Format-Table -Property @('Case', 'QuickMs', 'PollMs', 'RecomputeMs') -AutoSize
} finally {
    [IO.Directory]::Delete($work, $true)
}
