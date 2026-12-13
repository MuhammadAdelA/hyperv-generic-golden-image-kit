[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory = $true)][string]$VmName,
    [Parameter(Mandatory = $true)][string]$Hostname,
    [Parameter(Mandatory = $true)][string]$IpAddress,
    [Parameter(Mandatory = $true)][string]$AdminUser,
    [Parameter(Mandatory = $true)][string]$SshPublicKeyPath,
    [string]$HostsPath = "$env:SystemRoot\System32\drivers\etc\hosts",
    [string]$SshConfigPath = "$env:USERPROFILE\.ssh\config"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Save-AccessFile {
    param([string]$Path, [string]$Content)
    $existing = if (Test-Path -LiteralPath $Path) { [IO.File]::ReadAllText($Path) } else { '' }
    if ($existing -eq $Content) { return }
    $parent = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    if (Test-Path -LiteralPath $Path) {
        $backup = "$Path.hyperv-backup-$([guid]::NewGuid().ToString('N'))"
        Copy-Item -LiteralPath $Path -Destination $backup -ErrorAction Stop
        Write-Verbose "Backup: $backup"
    }
    [IO.File]::WriteAllText($Path, $Content, [Text.UTF8Encoding]::new($false))
}

foreach ($name in @($VmName, $Hostname)) {
    if ($name -notmatch '^[a-zA-Z0-9][a-zA-Z0-9._-]*$') { throw "Invalid access hostname: $name" }
}
if ($AdminUser -notmatch '^[a-zA-Z_][a-zA-Z0-9_-]*$') { throw 'Invalid SSH user' }
$ip = $null
if (-not [Net.IPAddress]::TryParse($IpAddress, [ref]$ip) -or $ip.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) { throw 'An IPv4 address is required' }
$keyPath = [IO.Path]::GetFullPath([Environment]::ExpandEnvironmentVariables($SshPublicKeyPath))
if ($keyPath -notmatch '\.pub$') { throw 'SSH public key path must end in .pub' }
$privateKey = $keyPath -replace '\.pub$', ''
if (-not (Test-Path -LiteralPath $privateKey -PathType Leaf)) {
    Write-Warning "Private key not found at $privateKey; SSH config was skipped."
}
$aliases = @(@($VmName, $Hostname) | Select-Object -Unique)
$begin = "# BEGIN HyperVGoldenImage $VmName"
$end = "# END HyperVGoldenImage $VmName"
$blockPattern = '(?ms)^' + [regex]::Escape($begin) + '\r?\n.*?^' + [regex]::Escape($end) + '(?:\r?\n|$)'

foreach ($target in @('Hosts', 'SSH')) {
    if ($target -eq 'SSH' -and -not (Test-Path -LiteralPath $privateKey -PathType Leaf)) { continue }
    $path = if ($target -eq 'Hosts') { $HostsPath } else { $SshConfigPath }
    try {
        $text = if (Test-Path -LiteralPath $path) { [IO.File]::ReadAllText($path) } else { '' }
        $remaining = [regex]::Replace($text, $blockPattern, '')
        if ($remaining.Contains($begin) -or $remaining.Contains($end)) { throw 'Incomplete managed block; repair it manually first' }
        if ($target -eq 'Hosts') {
            $present = @()
            foreach ($line in ($remaining -split '\r?\n')) {
                $fields = @(($line -replace '#.*$', '').Trim() -split '\s+' | Where-Object { $_ })
                if ($fields.Count -lt 2) { continue }
                foreach ($alias in $aliases) {
                    if ($alias -in $fields[1..($fields.Count - 1)]) {
                        if ($fields[0] -ne $IpAddress) { throw "Existing hosts entry for $alias points to $($fields[0]); preserved" }
                        $present += $alias
                    }
                }
            }
            $missing = @($aliases | Where-Object { $_ -notin $present })
            $content = $remaining
            if ($missing.Count -gt 0) {
                if ($content -and -not $content.EndsWith("`n")) { $content += "`r`n" }
                $content += "$begin`r`n$IpAddress`t$($missing -join ' ')`r`n$end`r`n"
            }
        }
        else {
            foreach ($line in ($remaining -split '\r?\n')) {
                if ($line -match '^\s*Host\s+(.+)$') {
                    $patterns = @($matches[1] -split '\s+')
                    foreach ($alias in $aliases) {
                        if ($alias -in $patterns) { throw "Existing SSH Host entry for $alias; preserved" }
                    }
                }
            }
            $identity = $privateKey.Replace('\', '/')
            if ($identity -match '[\r\n"]') { throw 'Unsupported SSH identity path' }
            # Specific settings must precede wildcard defaults (OpenSSH uses the first value).
            $content = "$begin`r`nHost $($aliases -join ' ')`r`n    HostName $IpAddress`r`n    User $AdminUser`r`n    IdentityFile `"$identity`"`r`n    IdentitiesOnly yes`r`nHost *`r`n$end`r`n$remaining"
        }
        if ($content -ne $text -and $PSCmdlet.ShouldProcess($path, "Update $target access for $VmName")) {
            Save-AccessFile -Path $path -Content $content
        }
        Write-Host "$target access checked: $path"
    }
    catch { Write-Warning "$target access setup skipped: $($_.Exception.Message)" }
}
