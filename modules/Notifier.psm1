#Requires -Version 5.1
<#
.SYNOPSIS
    Windows desktop notification and phone alert (no external modules).
.DESCRIPTION
    The desktop notification uses System.Windows.Forms.NotifyIcon, which works in Windows
    PowerShell 5.1 (the host the scheduled task runs under, via run-hidden.vbs) and in
    PowerShell 7, needs no console window, and needs no app registration. Windows 11 shows
    the balloon as a normal toast.

    The phone alert is an HTTP POST to ntfy (https://ntfy.sh): <server>/<topic>. The topic is
    the only secret, so it is kept in Windows Credential Manager (through Credentials.psm1,
    which the caller imports) and is never written to config.json or the log.
#>

$script:PhoneEnabled = $true
$script:PhoneServer = "https://ntfy.sh"
$script:PhoneTarget = "qbitstatic-ntfy"
# ntfy accepts 1 to 64 of these characters as a topic name.
$script:TopicPattern = '^[A-Za-z0-9_-]{1,64}$'

function Show-DesktopNotification {
    <#
    .SYNOPSIS
        Show one desktop notification in the signed-in session. Throws if it cannot.
    #>
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$Text,
        [int]$DisplaySeconds = 8
    )

    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    $icon = New-Object System.Windows.Forms.NotifyIcon
    try {
        $icon.Icon = [System.Drawing.SystemIcons]::Warning
        $icon.BalloonTipIcon = [System.Windows.Forms.ToolTipIcon]::Warning
        $icon.BalloonTipTitle = $Title
        $icon.BalloonTipText = $Text
        $icon.Visible = $true
        $icon.ShowBalloonTip($DisplaySeconds * 1000)
        # The icon must stay alive while the balloon shows.
        Start-Sleep -Seconds $DisplaySeconds
    }
    finally {
        $icon.Visible = $false
        $icon.Dispose()
    }
}

function Initialize-PhoneNotification {
    <#
    .SYNOPSIS
        Set the phone alert settings. None of them is secret.
    #>
    param(
        [bool]$Enabled = $true,
        [string]$Server,
        [string]$CredentialTarget
    )

    $script:PhoneEnabled = $Enabled
    $script:PhoneServer = if ($Server) { $Server.TrimEnd('/') } else { "https://ntfy.sh" }
    $script:PhoneTarget = if ($CredentialTarget) { $CredentialTarget } else { "qbitstatic-ntfy" }
}

function Get-PhoneTopic {
    # The stored topic, or $null. Not exported: nothing outside this module needs to read it.
    $stored = Get-StoredCredential -Target $script:PhoneTarget
    if (-not $stored) { return $null }
    return $stored.GetNetworkCredential().Password
}

function Write-PhoneLog {
    param([string]$Message, [string]$Level = "INFO")
    # A log that cannot be written must not turn an alert into an error in the monitor.
    try { Write-Log $Message -Level $Level } catch { }
}

function New-PhoneTopic {
    <#
    .SYNOPSIS
        Make a random ntfy topic: "qbitstatic-" plus 32 URL-safe characters.
    #>
    $chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_'
    $bytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) }
    finally { $rng.Dispose() }

    # 256 is a multiple of the 64 characters, so every character is equally likely.
    return "qbitstatic-" + (-join ($bytes | ForEach-Object { $chars[$_ % 64] }))
}

function Save-PhoneTopic {
    <#
    .SYNOPSIS
        Store the topic in Windows Credential Manager. Throws if it is not a valid topic.
    #>
    param([Parameter(Mandatory)][string]$Topic)

    if ($Topic -notmatch $script:TopicPattern) {
        throw "A topic is 1 to 64 letters, digits, '-' or '_'."
    }
    $secure = New-Object System.Security.SecureString
    foreach ($ch in $Topic.ToCharArray()) { $secure.AppendChar($ch) }
    $secure.MakeReadOnly()
    Save-Credential -Credential ([PSCredential]::new("ntfy", $secure)) -Target $script:PhoneTarget | Out-Null
}

function Remove-PhoneTopic {
    <#
    .SYNOPSIS
        Remove the stored topic. Returns $false if there was none.
    #>
    return Remove-StoredCredential -Target $script:PhoneTarget
}

function Get-PhoneAlertState {
    <#
    .SYNOPSIS
        'On', 'Off' (no topic stored) or 'Disabled' (turned off in config.json).
    #>
    if (-not $script:PhoneEnabled) { return 'Disabled' }
    try {
        if (Get-PhoneTopic) { return 'On' }
    }
    catch {
        Write-PhoneLog "Could not read the phone alert setting: $($_.Exception.Message)" -Level WARN
    }
    return 'Off'
}

function Send-PhoneNotification {
    <#
    .SYNOPSIS
        Send one alert to the phone through ntfy. Never throws.
    .OUTPUTS
        $true if the server accepted it. $false if the send failed (one WARN line). $null if
        phone alerts are off: nothing was sent or logged, and there is nothing to retry.
    #>
    param(
        [Parameter(Mandatory)][string]$Title,
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet("default", "high")]
        [string]$Priority = "default"
    )

    if (-not $script:PhoneEnabled) { return $null }

    $topic = $null
    $uri = $null
    try {
        $topic = Get-PhoneTopic
        if (-not $topic) { return $null }
        $uri = "$script:PhoneServer/$topic"

        # Windows PowerShell 5.1 does not always offer TLS 1.2 by default.
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

        Invoke-RestMethod -Uri $uri -Method Post -Body ([Text.Encoding]::UTF8.GetBytes($Message)) `
            -ContentType "text/plain; charset=utf-8" -Headers @{ Title = $Title; Priority = $Priority } `
            -UseBasicParsing -TimeoutSec 10 -ErrorAction Stop | Out-Null
        Write-PhoneLog "Phone alert sent"
        return $true
    }
    catch {
        # An error text can quote the address, and the address holds the secret topic.
        $reason = "$($_.Exception.Message)" -replace '[\r\n]+', ' '
        if ($uri) { $reason = $reason -replace [regex]::Escape($uri), '<address>' }
        if ($topic) { $reason = $reason -replace [regex]::Escape($topic), '<topic>' }
        Write-PhoneLog "Could not send phone alert: $reason" -Level WARN
        return $false
    }
}

Export-ModuleMember -Function Show-DesktopNotification, Initialize-PhoneNotification, New-PhoneTopic, Save-PhoneTopic, Remove-PhoneTopic, Get-PhoneAlertState, Send-PhoneNotification
