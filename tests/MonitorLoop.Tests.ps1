#Requires -Version 5.1
#Requires -Modules Pester

# Tests for the decision logic in qbitstatic.ps1 (Ensure-QBittorrentSession,
# Sync-QBittorrentInterface, Start-PortMonitor).
#
# qbitstatic.ps1 loads config, modules and runs its entry point when executed, so it is
# never run here. Instead the three function definitions are pulled out of the script with
# the PowerShell parser (no code from the script runs) and defined in the test scope. Every
# module function they call is mocked: no qBittorrent API, network, Credential Manager,
# process, scheduler or log-file access happens.
#
# Start-PortMonitor loops forever. Start-Sleep for the poll interval is mocked to throw a
# sentinel, which ends the loop after the chosen number of polls.

Describe "Monitor loop (qbitstatic.ps1)" {
    BeforeAll {
        $modules = Join-Path $PSScriptRoot "..\modules"
        Import-Module (Join-Path $modules "Logging.psm1") -Force
        Import-Module (Join-Path $modules "Credentials.psm1") -Force
        Import-Module (Join-Path $modules "PortDetector.psm1") -Force
        Import-Module (Join-Path $modules "QBittorrentApi.psm1") -Force
        Import-Module (Join-Path $modules "Notifier.psm1") -Force

        $scriptPath = (Resolve-Path (Join-Path $PSScriptRoot "..\qbitstatic.ps1")).Path
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$null, [ref]$null)
        $names = @('Ensure-QBittorrentSession', 'Sync-QBittorrentInterface', 'Start-PortMonitor')
        $defs = $ast.FindAll({
                param($n)
                $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $names -contains $n.Name
            }, $true)
        $defs.Count | Should -Be 3
        foreach ($d in $defs) { . ([scriptblock]::Create($d.Extent.Text)) }

        # The script-level $Config the functions read
        $Config = @{
            PollInterval = 30
            VpnLogPath   = "C:\fake\Proton\client-logs.txt"
            PortPattern  = "Port pair (\d+)->"
        }

        $script:Cred = [PSCredential]::new("user", (New-Object System.Security.SecureString))

        # The version the start-up line must carry: read from the script's own assignment
        $script:ScriptVersion = ([regex]::Match((Get-Content -Path $scriptPath -Raw), "QbitstaticVersion = '([^']+)'")).Groups[1].Value
        $script:QbitstaticVersion = $script:ScriptVersion
    }

    BeforeEach {
        # Safe defaults: connected, no interface binding, VPN and qBittorrent ports in sync.
        Mock Write-Log { }
        Mock Register-EngineEvent { $script:ExitAction = $Action }
        Mock Get-StoredCredential { $script:Cred }
        Mock Test-QBittorrentConnection { $true }
        Mock Connect-QBittorrent { $true }
        Mock Disconnect-QBittorrent { }
        Mock Get-QBittorrentInterface { $null }
        Mock Get-AdapterGuidByName { $null }
        Mock Set-QBittorrentInterface { $true }
        Mock Restart-QBittorrent { $true }
        Mock Get-VpnPort { 50000 }
        Mock Get-DetectionInfo { $null }
        Mock Get-QBittorrentPort { 50000 }
        Mock Set-QBittorrentPort { $true }
        Mock Show-DesktopNotification { }
        Mock Send-PhoneNotification { $true }
        $Config.NotifyEnabled = $true
        $Config.NotifyAfterMinutes = 0

        # Poll-interval sleeps end the loop on the Nth one; other sleeps are no-ops.
        $script:PollsBeforeStop = 1
        $script:PollSleeps = 0
        Mock Start-Sleep { }
        Mock Start-Sleep -ParameterFilter { $Seconds -eq 30 } {
            $script:PollSleeps++
            if ($script:PollSleeps -ge $script:PollsBeforeStop) { throw "StopLoop" }
        }
    }

    Context "Ensure-QBittorrentSession" {
        It "Reuses a live session without logging in again" {
            Ensure-QBittorrentSession -Credential $script:Cred | Should -BeTrue
            Should -Invoke Connect-QBittorrent -Times 0 -Exactly
        }

        It "Logs in when the session is not valid and returns the login result" {
            Mock Test-QBittorrentConnection { $false }
            Mock Connect-QBittorrent { $false }

            Ensure-QBittorrentSession -Credential $script:Cred | Should -BeFalse
            Should -Invoke Connect-QBittorrent -Times 1 -Exactly
        }
    }

    Context "Start-PortMonitor start-up line" {
        It "Logs the real version from QbitstaticVersion, not a fixed label" {
            $script:ScriptVersion | Should -Not -BeNullOrEmpty
            { Start-PortMonitor } | Should -Throw "StopLoop"
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -eq "qbitstatic v$($script:ScriptVersion) starting..." }
        }
    }

    Context "Sync-QBittorrentInterface" {
        It "Does nothing when the interface cannot be read" {
            Sync-QBittorrentInterface | Should -BeFalse
            Should -Invoke Get-AdapterGuidByName -Times 0 -Exactly
        }

        It "Does nothing when qBittorrent is not bound to a named interface" {
            Mock Get-QBittorrentInterface { @{ Guid = ""; Name = "" } }

            Sync-QBittorrentInterface | Should -BeFalse
            Should -Invoke Get-AdapterGuidByName -Times 0 -Exactly
        }

        It "Does nothing when the adapter is not Up (VPN disconnected)" {
            Mock Get-QBittorrentInterface { @{ Guid = "{OLD}"; Name = "ProtonVPN" } }
            Mock Get-AdapterGuidByName { $null }

            Sync-QBittorrentInterface | Should -BeFalse
            Should -Invoke Set-QBittorrentInterface -Times 0 -Exactly
        }

        It "Does nothing when the GUIDs match" {
            Mock Get-QBittorrentInterface { @{ Guid = "{SAME}"; Name = "ProtonVPN" } }
            Mock Get-AdapterGuidByName { "{SAME}" }

            Sync-QBittorrentInterface | Should -BeFalse
            Should -Invoke Set-QBittorrentInterface -Times 0 -Exactly
            Should -Invoke Restart-QBittorrent -Times 0 -Exactly
        }

        It "Sets the new GUID, restarts qBittorrent and drops the session on drift" {
            Mock Get-QBittorrentInterface { @{ Guid = "{OLD}"; Name = "ProtonVPN" } }
            Mock Get-AdapterGuidByName { "{NEW}" } -ParameterFilter { $Name -eq "ProtonVPN" }

            Sync-QBittorrentInterface | Should -BeTrue

            Should -Invoke Set-QBittorrentInterface -Times 1 -Exactly -ParameterFilter { $Guid -eq "{NEW}" -and $Name -eq "ProtonVPN" }
            Should -Invoke Restart-QBittorrent -Times 1 -Exactly
            Should -Invoke Disconnect-QBittorrent -Times 1 -Exactly
        }

        It "Logs an error and does not restart when setting the GUID fails" {
            Mock Get-QBittorrentInterface { @{ Guid = "{OLD}"; Name = "ProtonVPN" } }
            Mock Get-AdapterGuidByName { "{NEW}" }
            Mock Set-QBittorrentInterface { $false }

            Sync-QBittorrentInterface | Should -BeFalse

            Should -Invoke Restart-QBittorrent -Times 0 -Exactly
            Should -Invoke Write-Log -ParameterFilter { $Level -eq "ERROR" -and $Message -like "*Failed to update interface GUID*" }
        }
    }

    Context "Start-PortMonitor, one poll" {
        It "Registers a PowerShell.Exiting handler that logs a WARN line" {
            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Register-EngineEvent -Times 1 -Exactly -ParameterFilter { $SourceIdentifier -eq "PowerShell.Exiting" }
            & $script:ExitAction
            Should -Invoke Write-Log -ParameterFilter { $Level -eq "WARN" -and $Message -like "*PowerShell.Exiting*" }
        }

        It "Leaves qBittorrent alone and logs a heartbeat when the ports match" {
            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Set-QBittorrentPort -Times 0 -Exactly
            Should -Invoke Restart-QBittorrent -Times 0 -Exactly
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -like "Heartbeat: VPN port=50000, qBittorrent port=50000*" }
        }

        It "Sets the VPN port, restarts qBittorrent and drops the session on a mismatch" {
            Mock Get-QBittorrentPort { 40000 }

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Set-QBittorrentPort -Times 1 -Exactly -ParameterFilter { $Port -eq 50000 }
            Should -Invoke Restart-QBittorrent -Times 1 -Exactly
            Should -Invoke Disconnect-QBittorrent -Times 1 -Exactly
        }

        It "Logs an error and does not restart when setting the port fails" {
            Mock Get-QBittorrentPort { 40000 }
            Mock Set-QBittorrentPort { $false }

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Restart-QBittorrent -Times 0 -Exactly
            Should -Invoke Write-Log -ParameterFilter { $Level -eq "ERROR" -and $Message -eq "Failed to update port" }
        }

        It "CURRENT BEHAVIOUR (suspected bug): logs an 'in sync' heartbeat when qBittorrent's port could not be read" {
            # Get-QBittorrentPort returns $null when the preferences request fails. The loop
            # then skips the update (correct) but falls through to the heartbeat branch and
            # reports the ports as in sync, with an empty qBittorrent port.
            Mock Get-QBittorrentPort { $null }

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Set-QBittorrentPort -Times 0 -Exactly
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -eq "Heartbeat: VPN port=50000, qBittorrent port= (in sync)" }
        }

        It "Logs an error and touches nothing when qBittorrent cannot be reached" {
            Mock Test-QBittorrentConnection { $false }
            Mock Connect-QBittorrent { $false }

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Get-QBittorrentInterface -Times 0 -Exactly
            Should -Invoke Get-QBittorrentPort -Times 0 -Exactly
            Should -Invoke Set-QBittorrentPort -Times 0 -Exactly
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Level -eq "ERROR" -and $Message -eq "Failed to connect to qBittorrent" }
        }

        It "Skips port sync for that poll after fixing interface drift" {
            Mock Get-QBittorrentInterface { @{ Guid = "{OLD}"; Name = "ProtonVPN" } }
            Mock Get-AdapterGuidByName { "{NEW}" }

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Set-QBittorrentInterface -Times 1 -Exactly
            Should -Invoke Get-VpnPort -Times 0 -Exactly
            Should -Invoke Set-QBittorrentPort -Times 0 -Exactly
        }

        It "Warns that the log file was not found when no port is detected and the log is missing" {
            Mock Get-VpnPort { $null }
            Mock Get-DetectionInfo { @{ Exists = $false } }

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Level -eq "WARN" -and $Message -like "No VPN port: log file not found*C:\fake\Proton\client-logs.txt*" }
            Should -Invoke Get-QBittorrentPort -Times 0 -Exactly
        }

        It "Warns about a possible format change when the log has no matching line" {
            Mock Get-VpnPort { $null }
            Mock Get-DetectionInfo { @{ Exists = $true; HadPortLine = $false; LogPath = "C:\fake\Proton\client-logs.txt"; SizeBytes = 2048; LastWrite = (Get-Date) } }

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Level -eq "WARN" -and $Message -like "*(2KB*has no match for pattern*format may have changed*" }
        }

        It "Warns about an out-of-range value when a port line matched" {
            Mock Get-VpnPort { $null }
            Mock Get-DetectionInfo { @{ Exists = $true; HadPortLine = $true; LogPath = "C:\fake\Proton\client-logs.txt" } }

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Level -eq "WARN" -and $Message -like "*value was out of range*" }
        }

        It "Counts an unexpected error and keeps polling instead of exiting" {
            Mock Get-VpnPort { throw "disk error" }

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Level -eq "ERROR" -and $Message -like "Error: *disk error*" }
            Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Message -like "Too many consecutive errors*" }
        }
    }

    Context "Start-PortMonitor, desktop notification" {
        BeforeEach {
            $script:PollsBeforeStop = 4
            # Per-poll VPN port: $null means forwarding is down (Proton status Error).
            $script:Seq = @($null, $null, 50000, $null)
            $script:SeqCall = 0
            Mock Get-VpnPort { $script:Seq[$script:SeqCall++] }
            Mock Get-DetectionInfo { @{ Exists = $true; HadPortLine = $false; ForwardingState = 'Error'; ForwardingSince = '2026-12-21 22:38:51'; LogPath = "C:\fake\client-logs.txt" } }
        }

        It "Does not notify before the threshold" {
            $Config.NotifyAfterMinutes = 5

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Show-DesktopNotification -Times 0 -Exactly
        }

        It "Notifies once when the threshold passes, with the title and text, and not again in the same incident" {
            $script:PollsBeforeStop = 2

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Show-DesktopNotification -Times 1 -Exactly -ParameterFilter {
                $Title -eq "qbitstatic: VPN port forwarding is down" -and
                $Text -eq "No forwarded port since 2026-12-21 22:38:51 UTC. qBittorrent is not reachable from outside. Reconnecting Proton VPN usually clears it."
            }
        }

        It "Notifies again after a recovery followed by a new failure" {
            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Show-DesktopNotification -Times 2 -Exactly
        }

        It "Does not notify when disabled in config" {
            $Config.NotifyEnabled = $false

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Show-DesktopNotification -Times 0 -Exactly
        }

        It "Does not notify when the log has no forwarding status (missing log or changed format)" {
            Mock Get-DetectionInfo { @{ Exists = $true; HadPortLine = $false; LogPath = "C:\fake\client-logs.txt" } }

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Show-DesktopNotification -Times 0 -Exactly
        }

        It "Logs one WARN and keeps polling when the notifier throws" {
            Mock Show-DesktopNotification { throw "no desktop" }

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Get-VpnPort -Times 4 -Exactly
            Should -Invoke Write-Log -Times 2 -Exactly -ParameterFilter { $Level -eq "WARN" -and $Message -like "Could not show desktop notification*no desktop*" }
            Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Message -like "Too many consecutive errors*" }
        }
    }

    Context "Start-PortMonitor, phone alert" {
        BeforeEach {
            $script:PollsBeforeStop = 4
            $script:Seq = @($null, $null, $null, $null)
            $script:SeqCall = 0
            Mock Get-VpnPort { $script:Seq[$script:SeqCall++] }
            Mock Get-DetectionInfo { @{ Exists = $true; HadPortLine = $false; ForwardingState = 'Error'; ForwardingSince = '2026-12-21 22:38:51'; LogPath = "C:\fake\client-logs.txt" } }
        }

        It "Sends one high-priority alert per incident, with no private detail" {
            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Send-PhoneNotification -Times 1 -Exactly
            Should -Invoke Send-PhoneNotification -Times 1 -Exactly -ParameterFilter {
                $Title -eq "qbitstatic" -and $Priority -eq "high" -and
                $Message -eq "Proton VPN port forwarding has been down for 0 minutes. qBittorrent is not connectable."
            }
        }

        It "Sends one recovered message after a sent alert" {
            $script:Seq = @($null, 50000, 50000, 50000)

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Send-PhoneNotification -Times 2 -Exactly
            Should -Invoke Send-PhoneNotification -Times 1 -Exactly -ParameterFilter { $Message -eq "Port forwarding is working again." }
        }

        It "Alerts again for a second incident after a recovery" {
            $script:Seq = @($null, 50000, $null, 50000)

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Send-PhoneNotification -Times 2 -Exactly -ParameterFilter { $Message -like "*has been down for*" }
            Should -Invoke Send-PhoneNotification -Times 2 -Exactly -ParameterFilter { $Message -eq "Port forwarding is working again." }
        }

        It "Sends nothing for an incident that ends before the threshold" {
            $Config.NotifyAfterMinutes = 5
            $script:Seq = @($null, $null, 50000, 50000)

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Send-PhoneNotification -Times 0 -Exactly
        }

        It "Sends no recovered message when the alert was not sent" {
            Mock Send-PhoneNotification { $false }
            $script:Seq = @($null, 50000, 50000, 50000)

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Send-PhoneNotification -Times 1 -Exactly
            Should -Invoke Send-PhoneNotification -Times 0 -Exactly -ParameterFilter { $Message -like "*working again*" }
        }

        Context "retrying, one poll a minute" {
            BeforeEach {
                # A clock that moves one minute with every poll.
                $script:Now = [DateTime]'2026-12-21T12:00:00'
                Mock Get-Date { $script:Now }
                Mock Start-Sleep -ParameterFilter { $Seconds -eq 30 } {
                    $script:Now = $script:Now.AddMinutes(1)
                    $script:PollSleeps++
                    if ($script:PollSleeps -ge $script:PollsBeforeStop) { throw "StopLoop" }
                }
                $script:Seq = @($null) * 20
                $script:Attempts = 0
                Mock Send-PhoneNotification { $script:Attempts++; $false }
            }

            It "Does not retry a failed alert before 5 minutes have passed" {
                $script:PollsBeforeStop = 5   # polls at minutes 0 to 4

                { Start-PortMonitor } | Should -Throw "*StopLoop*"

                Should -Invoke Send-PhoneNotification -Times 1 -Exactly
            }

            It "Retries after 5 minutes with the current minute count, without repeating the desktop notification" {
                $script:PollsBeforeStop = 11   # polls at minutes 0 to 10

                { Start-PortMonitor } | Should -Throw "*StopLoop*"

                Should -Invoke Send-PhoneNotification -Times 3 -Exactly
                Should -Invoke Send-PhoneNotification -Times 1 -Exactly -ParameterFilter { $Message -like "*down for 5 minutes.*" }
                Should -Invoke Send-PhoneNotification -Times 1 -Exactly -ParameterFilter { $Message -like "*down for 10 minutes.*" }
                Should -Invoke Show-DesktopNotification -Times 1 -Exactly
            }

            It "Stops retrying once an alert is sent, then owes the recovered message" {
                Mock Send-PhoneNotification { $script:Attempts++; $script:Attempts -ge 2 }
                $script:PollsBeforeStop = 17
                $script:Seq = @($null) * 16 + @(50000)

                { Start-PortMonitor } | Should -Throw "*StopLoop*"

                Should -Invoke Send-PhoneNotification -Times 3 -Exactly
                Should -Invoke Send-PhoneNotification -Times 2 -Exactly -ParameterFilter { $Message -like "*has been down for*" }
                Should -Invoke Send-PhoneNotification -Times 1 -Exactly -ParameterFilter { $Message -eq "Port forwarding is working again." }
            }

            It "Sends nothing more when forwarding recovers before any send succeeded" {
                $script:PollsBeforeStop = 14
                $script:Seq = @($null) * 7 + @(50000) * 7

                { Start-PortMonitor } | Should -Throw "*StopLoop*"

                Should -Invoke Send-PhoneNotification -Times 2 -Exactly
                Should -Invoke Send-PhoneNotification -Times 0 -Exactly -ParameterFilter { $Message -like "*working again*" }
            }

            It "Does not retry when phone alerts are off" {
                Mock Send-PhoneNotification { $null }
                $script:PollsBeforeStop = 16

                { Start-PortMonitor } | Should -Throw "*StopLoop*"

                Should -Invoke Send-PhoneNotification -Times 1 -Exactly
                Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Message -like "*phone*" }
            }
        }

        It "Still sends the phone alert when the desktop notification throws" {
            Mock Show-DesktopNotification { throw "no desktop" }

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Send-PhoneNotification -Times 1 -Exactly
        }

        It "Still sends the phone alert when the desktop notification is disabled" {
            $Config.NotifyEnabled = $false

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Show-DesktopNotification -Times 0 -Exactly
            Should -Invoke Send-PhoneNotification -Times 1 -Exactly
        }
    }

    Context "Start-PortMonitor, two polls" {
        BeforeEach {
            $script:PollsBeforeStop = 2
        }

        It "Logs the detected port and the heartbeat only once while nothing changes" {
            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Get-VpnPort -Times 2 -Exactly
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -eq "VPN port detected: 50000" }
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Message -like "Heartbeat:*" }
        }

        It "Corrects qBittorrent's port on a later poll even when the VPN port did not change" {
            $script:QbtPorts = @(50000, 40000)
            $script:QbtPortCall = 0
            Mock Get-QBittorrentPort { $script:QbtPorts[$script:QbtPortCall++] }

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Set-QBittorrentPort -Times 1 -Exactly -ParameterFilter { $Port -eq 50000 }
            Should -Invoke Restart-QBittorrent -Times 1 -Exactly
        }

        It "Warns with the forwarding state and time when Proton's newest status is Error" {
            Mock Get-VpnPort { $null }
            Mock Get-DetectionInfo { @{ Exists = $true; HadPortLine = $false; ForwardingState = 'Error'; ForwardingSince = '2026-12-21 22:38:51'; LogPath = "C:\fake\client-logs.txt" } }

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Level -eq "WARN" -and $Message -eq "Proton VPN port forwarding is in state 'Error' since 2026-12-21 22:38:51 (UTC, from Proton's log); there is no forwarded port, so qBittorrent is not reachable from outside. Reconnecting the VPN usually clears it." }
            Should -Invoke Write-Log -Times 0 -Exactly -ParameterFilter { $Message -like "*format may have changed*" }
        }

        It "Throttles the no-port warning to one per heartbeat interval" {
            Mock Get-VpnPort { $null }
            Mock Get-DetectionInfo { @{ Exists = $false } }

            { Start-PortMonitor } | Should -Throw "*StopLoop*"

            Should -Invoke Get-VpnPort -Times 2 -Exactly
            Should -Invoke Write-Log -Times 1 -Exactly -ParameterFilter { $Level -eq "WARN" -and $Message -like "No VPN port*" }
        }
    }
}
