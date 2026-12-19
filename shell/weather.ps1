# Dot-source AFTER Invoke-Expression (&starship init powershell).
# Target: PowerShell 7.6 on Windows.

# Decode both native tools as UTF-8 regardless of the console code page.
function Invoke-StarshipHelper {
    param([string]$Executable, [string]$Arguments)
    $start = [Diagnostics.ProcessStartInfo]::new($Executable, $Arguments)
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = [Text.UTF8Encoding]::new($false)
    $process = [Diagnostics.Process]::new()
    $process.StartInfo = $start
    try {
        if (-not $process.Start()) { return }
        if (-not $process.WaitForExit(500)) {
            $process.Kill()
            return
        }
        if ($process.ExitCode -eq 0) {
            return $process.StandardOutput.ReadToEnd().TrimEnd("`r", "`n")
        }
    } finally {
        $process.Dispose()
    }
}

# Resolve the Nerd Font symbol once, even when weather is unavailable.
$starshipCommand = Get-Command starship -CommandType Application -ErrorAction Ignore
if ($starshipCommand) {
    $env:STARSHIP_OS_ICON = Invoke-StarshipHelper $starshipCommand.Source 'module os'
}

# Read only the activated environment. Missing or unreadable metadata is gray.
function Update-StarshipPythonEnv {
    $env:STARSHIP_PY_UV = $null
    $env:STARSHIP_PY_OTHER = $null
    if (-not $env:VIRTUAL_ENV) { return }

    $config = [IO.Path]::Combine($env:VIRTUAL_ENV, 'pyvenv.cfg')
    if ([IO.File]::Exists($config) -and
        (Select-String -LiteralPath $config -Pattern '^\s*uv\s*=\s*[0-9]' -CaseSensitive -Quiet -ErrorAction Ignore)) {
        $env:STARSHIP_PY_UV = '1'
    } else {
        $env:STARSHIP_PY_OTHER = '1'
    }
}

# Clear legacy values when reloading a session after upgrading.
foreach ($name in @('BLUE', 'GREEN', 'YELLOW', 'PINK')) {
    Remove-Item -LiteralPath "Env:STARSHIP_WEATHER_$name" -ErrorAction Ignore
}

function Get-StarshipWeatherInputs {
    param([string]$Root, [string]$Key)
    $cache = $env:STARSHIP_WEATHER_CACHE_DIR
    if (-not $cache) { $cache = Join-Path $env:LOCALAPPDATA 'starship\weather' }
    $localConfig = Join-Path $Root 'weather.local.json'
    $inputs = @(
        $Root
        $cache
        $env:STARSHIP_WEATHER
        $env:STARSHIP_WEATHER_LATITUDE
        $env:STARSHIP_WEATHER_LONGITUDE
        [IO.File]::ReadAllText((Join-Path $Root 'weather.json'))
        if ([IO.File]::Exists($localConfig)) { [IO.File]::ReadAllText($localConfig) }
        if ($Key -ne 'rest') { [IO.File]::ReadAllText((Join-Path $cache "$Key.json")) }
    )
    return $inputs -join "`0"
}

function Set-StarshipWeatherPayload {
    param([string]$Payload, [string]$Root, [long]$Now)
    $parts = $Payload -split "`t"
    if ($parts.Count -notin 2, 4 -or $parts[0] -cnotmatch '^#[0-9a-fA-F]{6}$' -or
        $parts[1] -cnotmatch '^[0-9a-fA-F]{4,6}$') { return }
    $point = [Convert]::ToInt32($parts[1], 16)
    if (-not (($point -ge 0xe000 -and $point -le 0xf8ff) -or
              ($point -ge 0xf0000 -and $point -le 0xffffd) -or
              ($point -ge 0x100000 -and $point -le 0x10fffd))) { return }
    $glyph = [char]::ConvertFromUtf32($point)
    $red = [Convert]::ToInt32($parts[0].Substring(1, 2), 16)
    $green = [Convert]::ToInt32($parts[0].Substring(3, 2), 16)
    $blue = [Convert]::ToInt32($parts[0].Substring(5, 2), 16)
    $env:STARSHIP_WEATHER = "`e[1;38;2;$red;$green;${blue}m$glyph`e[0m"
    if ($parts.Count -eq 4 -and $parts[2] -cmatch '^[1-9][0-9]{0,10}$' -and
            $parts[3] -cmatch '^(rest|[0-9a-f]{16})$') {
        $script:StarshipWeatherMemo = @{
            From = $Now
            Until = [long]$parts[2]
            Key = $parts[3]
            Inputs = Get-StarshipWeatherInputs $Root $parts[3]
        }
    }
}

$script:StarshipWeatherMemo = $null
if (-not (Get-Variable StarshipWeatherLastPoll -Scope Script -ErrorAction Ignore)) {
    $script:StarshipWeatherLastPoll = $null
}
if (-not (Get-Variable StarshipWeatherHookInstalled -Scope Script -ErrorAction Ignore)) {
    $script:StarshipWeatherHookInstalled = $false
}

function Update-StarshipWeather {
    # A missing optional tool must not replace the user's latest $Error entry:
    # Starship uses that entry to classify a failed PowerShell command.
    $uvCommand = Get-Command uv -CommandType Application -ErrorAction Ignore
    if (-not $uvCommand) {
        $script:StarshipWeatherMemo = $null
        Remove-Item -LiteralPath Env:STARSHIP_WEATHER -ErrorAction Ignore
        return
    }
    $now = [DateTimeOffset]::UtcNow
    if ($script:StarshipWeatherLastPoll -and
        $now -ge $script:StarshipWeatherLastPoll -and
        ($now - $script:StarshipWeatherLastPoll).TotalSeconds -lt 5) { return }
    $script:StarshipWeatherLastPoll = $now
    $configPath = $env:STARSHIP_CONFIG
    if (-not $configPath) { $configPath = Join-Path $HOME '.config\starship\starship.toml' }
    $root = Split-Path $configPath -Parent
    $weatherScript = Join-Path $root 'scripts\weather.py'
    $seconds = $now.ToUnixTimeSeconds()
    $memo = $script:StarshipWeatherMemo
    $previousWeatherError = if ($global:Error.Count) { $global:Error[0] } else { $null }
    try {
        if ($memo -and $env:STARSHIP_WEATHER -and $seconds -ge $memo.From -and
            $seconds -lt $memo.Until -and [IO.File]::Exists($weatherScript) -and
            $memo.Inputs.Equals((Get-StarshipWeatherInputs $root $memo.Key))) {
            return
        }
    } catch {
        # A removed or unreadable cache file should fall through to Python.
        while ($global:Error.Count -and $global:Error[0] -ne $previousWeatherError) {
            $global:Error.RemoveAt(0)
        }
    }
    $script:StarshipWeatherMemo = $null
    Remove-Item -LiteralPath Env:STARSHIP_WEATHER -ErrorAction Ignore
    if (-not [IO.File]::Exists($weatherScript)) { return }

    $arguments = 'run --no-project --no-config --no-python-downloads --offline --python ">=3.10" "' + $weatherScript + '" prompt --with-expiry'
    try {
        $payload = Invoke-StarshipHelper $uvCommand.Source $arguments
        if ($payload) { Set-StarshipWeatherPayload $payload $root $seconds }
    } catch {
        # Method invocation can add wrapped and underlying records. Discard
        # only errors added by this weather call, keeping the user's latest.
        while ($global:Error.Count -and $global:Error[0] -ne $previousWeatherError) {
            $global:Error.RemoveAt(0)
        }
    }
}

if (-not $script:StarshipWeatherHookInstalled) {
    $previous = Get-Command Invoke-Starship-PreCommand -CommandType Function -ErrorAction Ignore
    $script:StarshipWeatherPreviousPreCommand = if ($previous) { $previous.ScriptBlock } else { $null }
    $script:StarshipWeatherHookInstalled = $true
}

function global:Invoke-Starship-PreCommand {
    $savedExitCode = $global:LASTEXITCODE
    try {
        if ($script:StarshipWeatherPreviousPreCommand) {
            & $script:StarshipWeatherPreviousPreCommand
        }
        Update-StarshipPythonEnv
        Update-StarshipWeather
    } catch {
        # Keep the prompt usable if uv or a local configuration is unavailable.
    } finally {
        $global:LASTEXITCODE = $savedExitCode
    }
}
