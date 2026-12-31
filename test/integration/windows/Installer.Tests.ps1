<#
End-to-end tests of install.ps1 on a disposable Windows machine: they add and remove real
boot entries, accounts and virtual disks, so they refuse to run outside CI.

The command under test is the documented one, read from README.md, with only its address
pointed at the commit being tested (MYBOOT_TEST_URL).
#>
BeforeDiscovery {
    $shells = @(
        @{ Name = 'Windows PowerShell'; Shell = 'powershell.exe'; Arguments = '-NoLogo -NoProfile' }
        @{ Name = 'PowerShell 7'; Shell = 'pwsh.exe'; Arguments = '-NoLogo -NoProfile' }
        @{ Name = 'Command Prompt'; Shell = 'cmd.exe'; Arguments = '/d' }
    )
}

BeforeAll {
    if ($env:CI -ne 'true') { throw 'These tests change boot entries; they only run on a disposable CI machine.' }
    $TestFolder = 'C:\myboot-test'
    New-Item -ItemType Directory $TestFolder -Force | Out-Null
    icacls $TestFolder /grant '*S-1-1-0:(OI)(CI)F' | Out-Null
    . "$PSScriptRoot\OrdinaryWindow.ps1"
    . "$PSScriptRoot\BootState.ps1"

    $published = 'https://raw.githubusercontent.com/myboot-bootloader/Myboot/main/install.ps1'
    $root = Resolve-Path "$PSScriptRoot\..\..\.."
    $documented = Get-Content "$root\README.md" | Where-Object { $_ -match 'install\.ps1' -and $_ -match '^powershell ' }
    $install = $documented.Replace($published, $env:MYBOOT_TEST_URL)
    $uninstall = (Get-Content "$root\INSTALL_GUIDE.md" | Where-Object { $_ -match '^powershell .*-Uninstall' }).Replace($published, $env:MYBOOT_TEST_URL)
    $release = Invoke-WebRequest 'https://github.com/myboot-bootloader/Myboot/releases/latest/download/myboot.efi.sha256' -UseBasicParsing
    $releaseHash = ([Text.Encoding]::ASCII.GetString($release.Content) -split '\s+')[0]

    function Assert-Installed {
        $volume = Get-EspVolume
        Get-FileSha256 "${volume}EFI\MyBoot\BOOTX64.EFI" | Should -Be $releaseHash
        [IO.File]::Exists("${volume}EFI\MyBoot\config.toml") | Should -BeTrue
        @(Get-MyBootStoreEntry).Count | Should -Be 1
        $entry = @(Get-FirmwareBootOrder | Where-Object { $_.Description -eq 'MyBoot' })
        $entry.Count | Should -Be 1
        $entry.Active | Should -BeTrue
        $entry.File | Should -Be '\EFI\MyBoot\BOOTX64.EFI'
        $entry.PartitionGuid | Should -Be ([Guid](Get-SystemEsp).Guid)
    }
    function Assert-NotInstalled {
        [IO.Directory]::Exists("$(Get-EspVolume)EFI\MyBoot") | Should -BeFalse
        @(Get-MyBootStoreEntry).Count | Should -Be 0
        @(Get-FirmwareBootOrder | Where-Object { $_.Description -eq 'MyBoot' }).Count | Should -Be 0
    }
    function Assert-NothingLeftOpen {
        (Get-SystemEsp).AccessPaths | Where-Object { $_ -match '^[A-Z]:\\$' } | Should -BeNullOrEmpty
        Get-ChildItem 'C:\Users\*\AppData\Local\Temp\myboot-*' -Force -ErrorAction SilentlyContinue | Should -BeNullOrEmpty
    }
    # In an elevated process of its own, output captured, as in an administrator terminal.
    function Invoke-Elevated([string]$Command, [string]$Prefix = '') {
        Set-Content "$TestFolder\run.cmd" "@$Prefix`r`n@$Command < nul" -Encoding ascii
        $output = cmd.exe /d /c "$TestFolder\run.cmd 2>&1" | Out-String
        [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
    }

    $otherFiles = Get-OtherEspFiles
    $bootStore = Get-BootStore
}

Describe 'in an ordinary, not elevated window' -Tag Window {
    BeforeAll { $person = New-TestAccount 'person' -Administrator }

    Context '<Name>' -ForEach $shells {
        BeforeAll { $window = Open-OrdinaryWindow $person $Shell $Arguments }
        AfterAll { Stop-Process -Id $window -Force -ErrorAction SilentlyContinue }

        It 'installs from the pasted command in an administrator window that stays open' {
            Send-Window $window $install
            $admin = Wait-InstallerWindow
            $admin.Text | Should -Match '\[ ok \]\s+Done\.'
            Assert-Installed
            Assert-NothingLeftOpen
            Test-WindowOpen $window | Should -BeTrue
            Close-InstallerWindow $admin.Id
            Test-WindowOpen $window | Should -BeTrue
        }

        It 'shows why it failed, and the window stays open' {
            $set = if ($Shell -eq 'cmd.exe') { 'set MYBOOT_TAG=v0.0.0-missing' } else { '$env:MYBOOT_TAG = "v0.0.0-missing"' }
            $clear = if ($Shell -eq 'cmd.exe') { 'set MYBOOT_TAG=' } else { '$env:MYBOOT_TAG = ""' }
            Send-Window $window $set
            Send-Window $window $install
            $admin = Wait-InstallerWindow
            $admin.Text | Should -Match '\[fail\]\s+could not download'
            Assert-Installed
            Close-InstallerWindow $admin.Id
            Send-Window $window $clear
        }

        It 'uninstalls from the documented command and leaves everything else as it was' {
            Send-Window $window $uninstall
            $admin = Wait-InstallerWindow
            $admin.Text | Should -Match 'MyBoot uninstalled'
            Close-InstallerWindow $admin.Id
            Assert-NotInstalled
            Assert-NothingLeftOpen
            (Compare-Object $otherFiles (Get-OtherEspFiles) | Out-String -Width 250) | Should -BeNullOrEmpty
            (Compare-Object ($bootStore -split "`n") ((Get-BootStore) -split "`n") | Out-String -Width 250) | Should -BeNullOrEmpty
            Test-WindowOpen $window | Should -BeTrue
        }
    }

    It 'still works, without closing the window, from the older "irm | iex" command' {
        $window = Open-OrdinaryWindow $person 'powershell.exe' '-NoLogo -NoProfile'
        Send-Window $window "irm $env:MYBOOT_TEST_URL | iex"
        $admin = Wait-InstallerWindow
        $admin.Text | Should -Match '\[ ok \]\s+Done\.'
        Close-InstallerWindow $admin.Id
        Assert-Installed
        Test-WindowOpen $window | Should -BeTrue
        Send-Window $window $uninstall
        Close-InstallerWindow (Wait-InstallerWindow).Id
        Assert-NotInstalled
        Stop-Process -Id $window -Force
    }

    It 'waits for the Windows permission prompt, and changes nothing when it is dismissed' {
        # The CI image elevates without asking; 5 is the Windows default, which asks.
        $policy = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
        $before = (Get-ItemProperty $policy).ConsentPromptBehaviorAdmin
        Set-ItemProperty $policy ConsentPromptBehaviorAdmin 5
        try {
            $window = Open-OrdinaryWindow $person 'powershell.exe' '-NoLogo -NoProfile'
            Send-Window $window $install
            $prompt = Wait-Until { Get-Process consent -ErrorAction SilentlyContinue } 'the permission prompt' 30
            Get-InstallerWindow | Should -BeNullOrEmpty
            Stop-Process -Id $prompt.Id -Force
            Wait-Until { (Read-Window $window) -match 'Administrator rights were not given' } 'the message' 30 | Should -BeTrue
            Assert-NotInstalled
            Assert-NothingLeftOpen
            Stop-Process -Id $window -Force
        } finally { Set-ItemProperty $policy ConsentPromptBehaviorAdmin $before }
    }

    It 'says so when administrator rights are refused, and changes nothing' {
        # ConsentPromptBehaviorUser=0 makes Windows itself refuse every request from this account.
        $policy = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
        $before = (Get-ItemProperty $policy).ConsentPromptBehaviorUser
        Set-ItemProperty $policy ConsentPromptBehaviorUser 0
        try {
            $window = Open-OrdinaryWindow (New-TestAccount 'guest1') 'powershell.exe' '-NoLogo -NoProfile'
            Send-Window $window "irm $env:MYBOOT_TEST_URL | iex"
            Wait-Until { (Read-Window $window) -match 'Administrator rights were not given' } 'the message' 30 | Should -BeTrue
            Test-WindowOpen $window | Should -BeTrue
            Assert-NotInstalled
            Assert-NothingLeftOpen
            Stop-Process -Id $window -Force
        } finally { Set-ItemProperty $policy ConsentPromptBehaviorUser $before }
    }
}

Describe 'in an administrator terminal' -Tag Admin {
    AfterEach { Invoke-Elevated $uninstall | Out-Null }

    It 'installs in the same window and reports success' {
        $run = Invoke-Elevated $install
        $run.Output | Should -Match '\[ ok \]\s+Done\.'
        $run.ExitCode | Should -Be 0
        Assert-Installed
        Assert-NothingLeftOpen
    }

    It 'reports a failed download and changes nothing' {
        $run = Invoke-Elevated $install 'set MYBOOT_TAG=v0.0.0-missing'
        $run.Output | Should -Match '\[fail\]\s+could not download'
        $run.ExitCode | Should -Not -Be 0
        Assert-NotInstalled
        Assert-NothingLeftOpen
    }

    It 'run again, keeps the config, the single entry and its place in the order' {
        Invoke-Elevated $install 'set MYBOOT_MAKE_DEFAULT=1' | Out-Null
        $config = "$(Get-EspVolume)EFI\MyBoot\config.toml"
        [IO.File]::AppendAllText($config, "`n# mine`n")
        $order = Get-StoreOrder
        $order[0] | Should -Not -Be '{bootmgr}'
        (Invoke-Elevated $install).ExitCode | Should -Be 0
        [IO.File]::ReadAllText($config) | Should -Match '# mine'
        Get-StoreOrder | Should -Be $order
        Assert-Installed
    }

    It 'takes over an install made by the earlier script, and removes it' {
        $earlier = $install.Replace($env:MYBOOT_TEST_URL, 'https://raw.githubusercontent.com/myboot-bootloader/Myboot/228f2e0/install.ps1')
        Invoke-Elevated $earlier | Out-Null
        Assert-Installed
        (Invoke-Elevated $install).ExitCode | Should -Be 0
        Assert-Installed
        (Invoke-Elevated $uninstall).Output | Should -Match 'MyBoot uninstalled'
        Assert-NotInstalled
    }

    It 'places only the files with MYBOOT_NO_REGISTER in a folder' {
        New-Item -ItemType Directory "$TestFolder\it's an esp" -Force | Out-Null
        $run = Invoke-Elevated $install "set MYBOOT_NO_REGISTER=1`r`n@set MYBOOT_ESP=$TestFolder\it's an esp"
        $run.ExitCode | Should -Be 0
        Get-FileSha256 "$TestFolder\it's an esp\EFI\MyBoot\BOOTX64.EFI" | Should -Be $releaseHash
        Assert-NotInstalled
    }

    It 'says there is nothing to remove when MyBoot is not installed' {
        $run = Invoke-Elevated $uninstall
        $run.Output | Should -Match 'nothing to remove'
        $run.ExitCode | Should -Be 0
        (Compare-Object ($bootStore -split "`n") ((Get-BootStore) -split "`n") | Out-String -Width 250) | Should -BeNullOrEmpty
    }
}

Describe 'with other disks attached' -Tag Disks {
    BeforeAll {
        function Invoke-DiskPart([string[]]$Lines) {
            Set-Content "$TestFolder\diskpart.txt" $Lines -Encoding ascii
            $output = diskpart /s "$TestFolder\diskpart.txt"
            if ($LASTEXITCODE -ne 0) { throw ($output -join "`n") }
        }
        $disk = "$TestFolder\disk.vhd"
    }
    AfterEach {
        Invoke-DiskPart "select vdisk file=$disk", 'detach vdisk'
        Remove-Item $disk
        Invoke-Elevated $uninstall | Out-Null
    }

    It 'skips a drive letter that belongs to an unreadable drive' {
        $free = [char[]](68..90) | Where-Object { "${_}:\" -notin [IO.DriveInfo]::GetDrives().Name } | Select-Object -First 1
        Invoke-DiskPart "create vdisk file=$disk maximum=64 type=expandable", "select vdisk file=$disk", 'attach vdisk',
            'create partition primary', "assign letter=$free"
        Test-Path "${free}:\" | Should -BeFalse
        (Invoke-Elevated $install).ExitCode | Should -Be 0
        Assert-Installed
    }

    It 'installs to the ESP Windows started from, not to another disk''s' {
        Invoke-DiskPart "create vdisk file=$disk maximum=200 type=expandable", "select vdisk file=$disk", 'attach vdisk',
            'convert gpt', 'create partition efi size=100', 'format quick fs=fat32'
        $other = Get-Partition | Where-Object { $_.GptType -eq '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' -and -not $_.IsSystem }
        $other | Should -Not -BeNullOrEmpty
        (Invoke-Elevated $install).ExitCode | Should -Be 0
        Assert-Installed
        [IO.Directory]::Exists("$(Get-EspVolume $other)EFI\MyBoot") | Should -BeFalse
    }
}

Describe 'on a PC with an ARM processor' -Tag Arm {
    It 'refuses, because the loader is built for Intel and AMD' {
        $run = Invoke-Elevated $install
        $run.Output | Should -Match '\[fail\]\s+MyBoot is built for 64-bit Intel/AMD PCs; this one is ARM64'
        $run.ExitCode | Should -Not -Be 0
        Assert-NotInstalled
        (Compare-Object ($bootStore -split "`n") ((Get-BootStore) -split "`n") | Out-String -Width 250) | Should -BeNullOrEmpty
    }
}
