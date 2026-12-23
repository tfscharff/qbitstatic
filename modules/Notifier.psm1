#Requires -Version 5.1
<#
.SYNOPSIS
    Windows desktop notification (no external modules).
.DESCRIPTION
    Uses System.Windows.Forms.NotifyIcon, which works in Windows PowerShell 5.1 (the host
    the scheduled task runs under, via run-hidden.vbs) and in PowerShell 7, needs no console
    window, and needs no app registration. Windows 11 shows the balloon as a normal toast.
#>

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

Export-ModuleMember -Function Show-DesktopNotification
