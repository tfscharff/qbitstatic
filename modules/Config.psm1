#Requires -Version 5.1
<#
.SYNOPSIS
    Configuration management for qbitstatic.
#>

$script:Config = $null
$script:ConfigPath = $null

function Get-QbitstaticConfig {
    <#
    .SYNOPSIS
        Loads and returns the configuration.
    .PARAMETER Path
        Path to config.json. Defaults to script directory.
    .PARAMETER Force
        Force reload from disk.
    #>
    param(
        [string]$Path,
        [switch]$Force
    )

    if ($script:Config -and -not $Force) {
        return $script:Config
    }

    if (-not $Path) {
        $Path = Join-Path (Split-Path $PSScriptRoot -Parent) "config.json"
    }

    if (-not (Test-Path $Path)) {
        throw "Configuration file not found: $Path"
    }

    $script:ConfigPath = $Path
    $raw = Get-Content $Path -Raw | ConvertFrom-Json

    # Expand environment variables in paths
    $script:Config = @{
        QbtExePath = [Environment]::ExpandEnvironmentVariables($raw.qbittorrent.exePath)
        QbtWebUrl = $raw.qbittorrent.webUrl
        CredentialTarget = $raw.qbittorrent.credentialTarget
        VpnLogPath = [Environment]::ExpandEnvironmentVariables($raw.protonvpn.logPath)
        PortPattern = $raw.protonvpn.portPattern
        PollInterval = $raw.monitoring.pollIntervalSeconds
        MaxRetries = $raw.monitoring.maxRetries
        RetryDelay = $raw.monitoring.retryDelaySeconds
        LogDir = [Environment]::ExpandEnvironmentVariables($raw.logging.directory)
        LogFile = $raw.logging.fileName
        LogMaxSizeMB = $raw.logging.maxSizeMB
        LogCheckInterval = $raw.logging.checkInterval
        # Optional section: an older config.json without it keeps working with these defaults.
        NotifyEnabled = $true
        NotifyAfterMinutes = 5
        # Phone alerts also need a stored topic, so "enabled" alone sends nothing.
        PhoneEnabled = $true
        PhoneServer = "https://ntfy.sh"
    }
    if ($raw.notifications) {
        if ($null -ne $raw.notifications.enabled) { $script:Config.NotifyEnabled = [bool]$raw.notifications.enabled }
        if ($null -ne $raw.notifications.minutesBeforeAlert) { $script:Config.NotifyAfterMinutes = [double]$raw.notifications.minutesBeforeAlert }
        if ($raw.notifications.phone) {
            if ($null -ne $raw.notifications.phone.enabled) { $script:Config.PhoneEnabled = [bool]$raw.notifications.phone.enabled }
            if ($raw.notifications.phone.server) { $script:Config.PhoneServer = [string]$raw.notifications.phone.server }
        }
    }

    return $script:Config
}

function Get-ConfigPath {
    return $script:ConfigPath
}

Export-ModuleMember -Function Get-QbitstaticConfig, Get-ConfigPath
