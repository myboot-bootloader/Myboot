# Opens a terminal the way an ordinary person has one: a visible console owned by an
# account that is an administrator but not elevated, so Windows asks before elevating.
# Dot-source it from a test.

function New-TestAccount([string]$Name, [switch]$Administrator) {
    $password = ConvertTo-SecureString "Pa55-$([Guid]::NewGuid().ToString('N').Substring(0, 9))" -AsPlainText -Force
    New-LocalUser $Name -Password $password | Out-Null
    $group = if ($Administrator) { 'Administrators' } else { 'Users' }
    Add-LocalGroupMember $group -Member $Name
    New-Object Management.Automation.PSCredential $Name, $password
}

# Polls until $Condition returns something, and returns that.
function Wait-Until([scriptblock]$Condition, [string]$What, [int]$Seconds = 60) {
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($clock.Elapsed.TotalSeconds -lt $Seconds) {
        $result = & $Condition
        if ($result) { return $result }
        Start-Sleep -Milliseconds 250
    }
    throw "timed out after $Seconds s waiting for $What"
}

# Starts $Shell in a console window of its own and returns its process id.
function Open-OrdinaryWindow([pscredential]$Account, [string]$Shell, [string]$Arguments) {
    # Start-Process -Credential shares this console, so a hidden first process opens the window.
    $command = "(Start-Process '$Shell' -ArgumentList '$Arguments' -PassThru).Id | Set-Content '$TestFolder\window.pid'"
    Remove-Item "$TestFolder\window.pid" -ErrorAction SilentlyContinue
    Start-Process powershell.exe -Credential $Account -WorkingDirectory $TestFolder -WindowStyle Hidden `
        -ArgumentList "-NoProfile -Command `"$command`""
    $id = Wait-Until { Get-Content "$TestFolder\window.pid" -ErrorAction SilentlyContinue } 'the window to open'
    Wait-Until { (Read-Window $id) -match '>\s*$' } "a prompt in the $Shell window" | Out-Null
    return [int]$id
}

function Invoke-WindowHelper([int]$Id, [string]$Text) {
    $out = "$TestFolder\console-$([Guid]::NewGuid().ToString('N')).txt"
    $arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$PSScriptRoot\Use-ConsoleWindow.ps1`" -ProcessId $Id -OutFile `"$out`""
    if ($Text) {
        # Base64, because the pasted commands hold quotes of their own.
        $arguments += " -TypeBase64 $([Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($Text)))"
    }
    Start-Process powershell.exe -WindowStyle Hidden -Wait -ArgumentList $arguments
    $result = Get-Content $out -Raw
    Remove-Item $out
    return $result
}

function Read-Window([int]$Id) { Invoke-WindowHelper $Id }

function Send-Window([int]$Id, [string]$Text) {
    $result = Invoke-WindowHelper $Id "$Text`r"
    if ($result -ne 'typed') { throw "could not type into window ${Id}: $result" }
}

function Test-WindowOpen([int]$Id) { [bool](Get-Process -Id $Id -ErrorAction SilentlyContinue) }

# The administrator windows that install.ps1 opened.
function Get-InstallerWindow {
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.CommandLine -match 'install-myboot\.ps1' } | ForEach-Object { [int]$_.ProcessId }
}

# Waits for the administrator window to finish and returns what a person reads in it.
function Wait-InstallerWindow {
    $id = Wait-Until { Get-InstallerWindow | Select-Object -First 1 } 'the administrator window'
    $text = Wait-Until { $t = Read-Window $id; if ($t -match 'Press Enter to close this window') { $t } } 'the installer to finish'
    [pscustomobject]@{ Id = $id; Text = $text }
}

function Close-InstallerWindow([int]$Id) {
    Send-Window $Id ''
    Wait-Until { -not (Test-WindowOpen $Id) } 'the administrator window to close' 15 | Out-Null
}
