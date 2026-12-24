#Requires -Version 5.1
#Requires -Modules Pester

# Phone alerts: the sending side in Notifier.psm1 and the commands in qbitstatic.ps1.
# The web call and every Credential Manager function are mocked: nothing here touches the
# network or the real Credential Manager. As in MonitorLoop.Tests.ps1, the script's functions
# are pulled out with the PowerShell parser; the script itself is never run.

Describe "Phone alerts" {
    BeforeAll {
        $modules = Join-Path $PSScriptRoot "..\modules"
        foreach ($name in 'Config', 'Logging', 'Credentials', 'PortDetector', 'QBittorrentApi', 'Notifier') {
            Import-Module (Join-Path $modules "$name.psm1") -Force
        }

        $scriptPath = (Resolve-Path (Join-Path $PSScriptRoot "..\qbitstatic.ps1")).Path
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($scriptPath, [ref]$null, [ref]$null)
        $names = @('Show-Status', 'Enable-PhoneAlerts', 'Disable-PhoneAlerts', 'Test-PhoneAlerts')
        $defs = $ast.FindAll({
                param($n)
                $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $names -contains $n.Name
            }, $true)
        $defs.Count | Should -Be 4
        foreach ($d in $defs) { . ([scriptblock]::Create($d.Extent.Text)) }

        $script:Topic = "qbitstatic-SecretTopic_0123456789abcdefghij"

        function New-TestCredential([string]$Password) {
            $secure = New-Object System.Security.SecureString
            foreach ($ch in $Password.ToCharArray()) { $secure.AppendChar($ch) }
            return [PSCredential]::new("ntfy", $secure)
        }
    }

    BeforeEach {
        Initialize-PhoneNotification -Enabled $true -Server "https://ntfy.example" -CredentialTarget "qbitstatic-ntfy"
        $Config = @{ PhoneEnabled = $true; PhoneServer = "https://ntfy.example" }

        $script:Logged = New-Object System.Collections.Generic.List[string]
        $script:Shown = New-Object System.Collections.Generic.List[string]
        Mock Write-Log -ModuleName Notifier { $script:Logged.Add("$Level $Message") }
        Mock Write-Host { $script:Shown.Add("$Object") }
        Mock Get-StoredCredential -ModuleName Notifier { New-TestCredential $script:Topic }
        Mock Save-Credential -ModuleName Notifier { $script:SavedTopic = $Credential.GetNetworkCredential().Password; $true }
        Mock Remove-StoredCredential -ModuleName Notifier { $true }
        Mock Invoke-RestMethod -ModuleName Notifier { }
    }

    Context "Send-PhoneNotification" {
        It "Posts the message to server/topic with title, priority and a 10 second timeout" {
            Send-PhoneNotification -Title "qbitstatic" -Message "hello" -Priority high | Should -BeTrue

            Should -Invoke Invoke-RestMethod -ModuleName Notifier -Times 1 -Exactly -ParameterFilter {
                "$Uri" -eq "https://ntfy.example/$script:Topic" -and $Method -eq "Post" -and
                [Text.Encoding]::UTF8.GetString($Body) -eq "hello" -and
                $Headers.Title -eq "qbitstatic" -and $Headers.Priority -eq "high" -and
                $TimeoutSec -eq 10 -and $UseBasicParsing
            }
        }

        It "Reads the topic from its own Credential Manager target" {
            Send-PhoneNotification -Title "t" -Message "m" | Out-Null

            Should -Invoke Get-StoredCredential -ModuleName Notifier -Times 1 -Exactly -ParameterFilter { $Target -eq "qbitstatic-ntfy" }
        }

        It "Sends and logs nothing when no topic is stored" {
            Mock Get-StoredCredential -ModuleName Notifier { $null }

            # $null, not $false: the monitor retries a failure but not "off".
            $null -eq (Send-PhoneNotification -Title "t" -Message "m") | Should -BeTrue

            Should -Invoke Invoke-RestMethod -ModuleName Notifier -Times 0 -Exactly
            $script:Logged.Count | Should -Be 0
        }

        It "Sends nothing and reads no credential when disabled in config" {
            Initialize-PhoneNotification -Enabled $false

            $null -eq (Send-PhoneNotification -Title "t" -Message "m") | Should -BeTrue

            Should -Invoke Get-StoredCredential -ModuleName Notifier -Times 0 -Exactly
            Should -Invoke Invoke-RestMethod -ModuleName Notifier -Times 0 -Exactly
        }

        It "Returns false and logs one WARN without the topic or address when the send fails" {
            Mock Invoke-RestMethod -ModuleName Notifier { throw "cannot POST https://ntfy.example/$script:Topic`r`ntopic $script:Topic" }

            { Send-PhoneNotification -Title "t" -Message "m" } | Should -Not -Throw
            $script:Logged.Clear()
            $sent = Send-PhoneNotification -Title "t" -Message "m"
            $null -eq $sent | Should -BeFalse
            $sent | Should -BeFalse

            $script:Logged.Count | Should -Be 1
            $script:Logged[0] | Should -BeLike "WARN Could not send phone alert: *"
            $script:Logged[0] | Should -Not -Match ([regex]::Escape($script:Topic))
            $script:Logged[0] | Should -Not -BeLike "*ntfy.example/*"
        }

        It "Keeps the topic out of the log after a successful send" {
            Send-PhoneNotification -Title "t" -Message "m" | Out-Null

            ($script:Logged -join "`n") | Should -Not -Match ([regex]::Escape($script:Topic))
        }

        It "Returns false when the credential cannot be read" {
            Mock Get-StoredCredential -ModuleName Notifier { throw "credential store broken" }

            Send-PhoneNotification -Title "t" -Message "m" | Should -BeFalse

            $script:Logged.Count | Should -Be 1
        }

        It "Does not throw when the log cannot be written either" {
            Mock Write-Log -ModuleName Notifier { throw "disk full" }
            Mock Invoke-RestMethod -ModuleName Notifier { throw "offline" }

            Send-PhoneNotification -Title "t" -Message "m" | Should -BeFalse
        }
    }

    Context "Topics" {
        It "Generates a prefixed topic with 32 random URL-safe characters that ntfy accepts" {
            $topic = New-PhoneTopic

            $topic | Should -MatchExactly '^qbitstatic-[A-Za-z0-9_-]{32}$'
            $topic.Length | Should -BeLessOrEqual 64
            New-PhoneTopic | Should -Not -Be $topic
        }

        It "Refuses a topic that is not valid for ntfy" {
            { Save-PhoneTopic -Topic "has/slash" } | Should -Throw
            { Save-PhoneTopic -Topic ("a" * 65) } | Should -Throw

            Should -Invoke Save-Credential -ModuleName Notifier -Times 0 -Exactly
        }
    }

    Context "Commands" {
        It "Setup stores a generated topic and prints it once" {
            Mock Get-StoredCredential -ModuleName Notifier { $null }

            Enable-PhoneAlerts | Should -BeTrue

            $script:SavedTopic | Should -Match '^qbitstatic-[A-Za-z0-9_-]{32}$'
            @($script:Shown | Where-Object { $_.Contains($script:SavedTopic) }).Count | Should -Be 1
            ($script:Shown -join "`n") | Should -Not -BeLike "*already stored*"
            $script:Logged.Count | Should -Be 0
            Should -Invoke Save-Credential -ModuleName Notifier -Times 1 -Exactly -ParameterFilter { $Target -eq "qbitstatic-ntfy" }
        }

        It "Setup says so before replacing a stored topic, and accepts a given one" {
            Enable-PhoneAlerts -Topic "my-own-topic" | Should -BeTrue

            $script:SavedTopic | Should -Be "my-own-topic"
            $script:Shown[0] | Should -BeLike "*already stored*Replacing*"
        }

        It "Setup reports an invalid topic and stores nothing" {
            Enable-PhoneAlerts -Topic "not valid!" | Should -BeFalse

            Should -Invoke Save-Credential -ModuleName Notifier -Times 0 -Exactly
        }

        It "Off removes the stored topic" {
            Disable-PhoneAlerts

            Should -Invoke Remove-StoredCredential -ModuleName Notifier -Times 1 -Exactly -ParameterFilter { $Target -eq "qbitstatic-ntfy" }
        }

        It "Test sends a body starting 'Test only:' and reports success" {
            Test-PhoneAlerts | Should -BeTrue

            Should -Invoke Invoke-RestMethod -ModuleName Notifier -Times 1 -Exactly -ParameterFilter {
                [Text.Encoding]::UTF8.GetString($Body).StartsWith("Test only:")
            }
            ($script:Shown -join "`n") | Should -BeLike "*Test alert sent*"
        }

        It "Test reports a failed send" {
            Mock Invoke-RestMethod -ModuleName Notifier { throw "offline" }
            Mock Get-LogPath { "C:\fake\qbitstatic.log" }

            Test-PhoneAlerts | Should -BeFalse

            ($script:Shown -join "`n") | Should -BeLike "*FAILED*C:\fake\qbitstatic.log*"
        }

        It "Test sends nothing when phone alerts are off" {
            Mock Get-StoredCredential -ModuleName Notifier { $null }

            Test-PhoneAlerts | Should -BeFalse

            Should -Invoke Invoke-RestMethod -ModuleName Notifier -Times 0 -Exactly
            ($script:Shown -join "`n") | Should -BeLike "*phone alerts are off*"
        }
    }

    Context "Windows PowerShell 5.1, which the scheduled task runs under" {
        It "Loads the module, makes a topic and finds the credential functions its caller imported" {
            # A real child process, imported the way qbitstatic.ps1 does it, with a stand-in
            # Credentials module. The topic it hands over is invalid as a URL on purpose and
            # the server is a closed local port, so nothing can leave this PC.
            $dir = Join-Path $TestDrive "ps51"
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            Set-Content (Join-Path $dir "Credentials.psm1") @'
function Get-StoredCredential {
    param([string]$Target)
    $secure = New-Object System.Security.SecureString
    foreach ($ch in "fake-topic".ToCharArray()) { $secure.AppendChar($ch) }
    return [PSCredential]::new("ntfy", $secure)
}
'@
            Set-Content (Join-Path $dir "run.ps1") @'
param($Notifier)
$ErrorActionPreference = "Stop"
Import-Module "$PSScriptRoot\Credentials.psm1" -Force
Import-Module $Notifier -Force
Initialize-PhoneNotification -Server "http://127.0.0.1:1"
"version=$($PSVersionTable.PSVersion.Major)"
"topic=$(New-PhoneTopic)"
"state=$(Get-PhoneAlertState)"
"sent=$(Send-PhoneNotification -Title 't' -Message 'm')"
'@
            $notifier = (Resolve-Path (Join-Path $PSScriptRoot "..\modules\Notifier.psm1")).Path

            $out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dir "run.ps1") -Notifier $notifier

            $out | Should -Contain "version=5"
            @($out -match '^topic=qbitstatic-[A-Za-z0-9_-]{32}$').Count | Should -Be 1
            $out | Should -Contain "state=On"
            $out | Should -Contain "sent=False"
        }
    }

    Context "-Status" {
        BeforeEach {
            Mock Get-VpnPort { 50000 }
            Mock Get-DetectionInfo { $null }
            Mock Get-StoredCredential { $null }
            Mock Get-ScheduledTask { $null }
            Mock Get-LogPath { "C:\fake\qbitstatic.log" }
        }

        It "Says On, without the topic" {
            Show-Status

            $script:Shown | Should -Contain "Phone Alerts:    On"
            ($script:Shown -join "`n") | Should -Not -Match ([regex]::Escape($script:Topic))
        }

        It "Says Off when no topic is stored" {
            Mock Get-StoredCredential -ModuleName Notifier { $null }

            Show-Status

            $script:Shown | Should -Contain "Phone Alerts:    Off (set up with -PhoneSetup)"
        }

        It "Says Off when disabled in config" {
            Initialize-PhoneNotification -Enabled $false

            Show-Status

            $script:Shown | Should -Contain "Phone Alerts:    Off (disabled in config.json)"
        }
    }
}
