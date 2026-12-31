#Requires -Version 5.1
<#
MyBoot one-line installer for Windows.

Paste into Windows PowerShell, PowerShell 7 or Command Prompt:

    powershell -c "irm https://raw.githubusercontent.com/myboot-bootloader/Myboot/main/install.ps1 | iex"

Remove MyBoot again:

    powershell -c "& ([scriptblock]::Create((irm https://raw.githubusercontent.com/myboot-bootloader/Myboot/main/install.ps1))) -Uninstall"

Downloads the latest released myboot.efi from GitHub, verifies its SHA-256,
installs it to <ESP>\EFI\MyBoot\BOOTX64.EFI, writes a default config (only if
none exists), and registers a UEFI firmware boot entry via bcdedit. It NEVER
formats a disk or removes another OS's loader -- it only writes \EFI\MyBoot and
adds one firmware boot entry. This is the Windows counterpart to install.sh
(same env-var knobs, same "coexist, never destroy" contract).

How it runs:
  * The launcher (bottom of this file) runs in the window the command was pasted
    into. It never calls `exit`, which would close that window.
  * The installer ($installer) always runs in its own Windows PowerShell process:
    a new administrator window behind a UAC prompt, or the same window when that
    is already elevated. An administrator window opened for it stays open until
    Enter is pressed, so its result can be read.
  * bcdedit output is read LOCALE-INDEPENDENTLY: by GUID, loader path and
    partition, never by translated text. The boot store itself is the only record
    of our entry, so re-runs find it and do not add a second one.

Options via environment variables (same names as install.sh):
    MYBOOT_REPO            override the source repo (default below)
    MYBOOT_TAG             install a specific release (default: latest)
    MYBOOT_ESP             override ESP auto-detection, e.g. "S:"
    MYBOOT_NO_REGISTER=1   skip the bcdedit entry (just place the files)
    MYBOOT_MAKE_DEFAULT=1  put MyBoot first in the firmware display order
    MYBOOT_UNINSTALL=1     same as -Uninstall
#>

[CmdletBinding()]
param([switch]$Uninstall)

# A child scope, so nothing below leaks into the window the command was pasted into.
& {
    param([bool]$Uninstall)

    Set-StrictMode -Version Latest
    $ErrorActionPreference = 'Stop'

    # ==========================================================================
    # The installer. Runs elevated, from a file the launcher writes. The launcher
    # puts $holdWindow (keep the window open at the end) in front of this text.
    # ==========================================================================
    $installer = {
        Set-StrictMode -Version Latest
        $ErrorActionPreference = 'Stop'
        $ProgressPreference = 'SilentlyContinue'   # the 5.1 progress bar hides messages and slows downloads
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

        $repo        = if ($env:MYBOOT_REPO) { $env:MYBOOT_REPO } else { 'myboot-bootloader/Myboot' }
        $tag         = if ($env:MYBOOT_TAG)  { $env:MYBOOT_TAG }  else { 'latest' }
        $label       = 'MyBoot'
        $subDir      = 'EFI\MyBoot'
        $loaderPath  = "\$subDir\BOOTX64.EFI"
        $espTypeGuid = '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}'   # UEFI spec: EFI System Partition
        $guidPattern = '\{[0-9a-fA-F]{8}-([0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}\}'

        function Say  ($m) { Write-Host "[myboot] $m" -ForegroundColor Cyan }
        function Ok   ($m) { Write-Host "[ ok ]   $m" -ForegroundColor Green }
        function Warn ($m) { Write-Host "[warn]   $m" -ForegroundColor Yellow }
        function Fail ($m) { Write-Host "[fail]   $m" -ForegroundColor Red }

        # --- preflight --------------------------------------------------------
        function Assert-Supported {
            if ($PSVersionTable.PSVersion -lt [version]'5.1') {
                throw "Windows PowerShell 5.1 is needed, this is $($PSVersionTable.PSVersion)."
            }
            # The machine-wide value, because an emulated process sees AMD64 on ARM.
            $cpu = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment').PROCESSOR_ARCHITECTURE
            if ($cpu -ne 'AMD64') { throw "MyBoot is built for 64-bit Intel/AMD PCs; this one is $cpu." }

            # Get-ComputerInfo wraps the Win32 GetFirmwareType() API (Windows 8+), which works on a
            # full Windows install. The PEFirmwareType registry value is documented only for WinPE
            # and is absent on normal Windows, so it must not be used here.
            $firmwareType = (Get-ComputerInfo -Property BiosFirmwareType).BiosFirmwareType
            if ($firmwareType -ne 'Uefi') {
                throw "not a UEFI system (BiosFirmwareType=$firmwareType); MyBoot is UEFI-only."
            }
        }

        function Test-SecureBoot {
            # Confirm-SecureBootUEFI throws on firmware that has no Secure Boot at all.
            try { [bool](Confirm-SecureBootUEFI) } catch { $false }
        }

        # --- EFI System Partition ----------------------------------------------
        function Find-EspPartition {
            $all = @(Get-Partition -ErrorAction SilentlyContinue | Where-Object { $_.GptType -eq $espTypeGuid })
            # Other disks can have an ESP too; IsSystem marks the one this Windows started from.
            $system = @($all | Where-Object { $_.IsSystem })
            if ($system.Count -eq 1) { return $system[0] }
            if ($all.Count -eq 1)    { return $all[0] }
            throw "found $($all.Count) EFI System Partitions and cannot tell which one to use; set `$env:MYBOOT_ESP = 'X:' and re-run."
        }

        function Get-FreeDriveLetter {
            # DriveInfo also lists drives without a disk in them (card readers, DVD drives),
            # which Test-Path reports as missing although their letter is taken.
            $used = @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name })
            foreach ($letter in [char[]](68..90)) { if ("${letter}:\" -notin $used) { return $letter } }
            throw 'no free drive letter to mount the EFI System Partition.'
        }

        # Returns the root to install to, and what to unmount afterwards (or $null).
        function Open-Esp {
            if ($env:MYBOOT_ESP) {
                $root = $env:MYBOOT_ESP.TrimEnd('\')
                if (-not (Test-Path -LiteralPath "$root\" -PathType Container)) { throw "MYBOOT_ESP '$root' does not exist." }
                return @{ Root = $root; Mount = $null }
            }
            $partition = Find-EspPartition
            $lettered  = $partition.AccessPaths | Where-Object { $_ -match '^[A-Za-z]:\\$' } | Select-Object -First 1
            if ($lettered) { return @{ Root = $lettered.TrimEnd('\'); Mount = $null } }

            $mount = @{
                DiskNumber      = $partition.DiskNumber
                PartitionNumber = $partition.PartitionNumber
                AccessPath      = "$(Get-FreeDriveLetter):\"
            }
            Add-PartitionAccessPath @mount
            $root = $mount.AccessPath.TrimEnd('\')
            Say "mounted the ESP at $root (will unmount when done)"
            return @{ Root = $root; Mount = $mount }
        }

        function Close-Esp ($esp) {
            if (-not $esp.Mount) { return }
            $mount = $esp.Mount
            try   { Remove-PartitionAccessPath @mount; Say 'unmounted the temporary ESP drive letter' }
            catch { Warn "could not unmount $($esp.Root); it goes away at the next restart. $($_.Exception.Message)" }
        }

        # --- release download ---------------------------------------------------
        # Release download links, not the GitHub API: the API allows an address only
        # 60 requests an hour, shared by everyone behind the same network.
        function Save-ReleaseFile ($name) {
            $base = if ($tag -eq 'latest') { "https://github.com/$repo/releases/latest/download" }
                    else                   { "https://github.com/$repo/releases/download/$tag" }
            $file = Join-Path $workFolder $name
            try   { Invoke-WebRequest -Uri "$base/$name" -OutFile $file -UseBasicParsing }
            catch { throw "could not download $base/$name. $($_.Exception.Message)" }
            return $file
        }

        function Save-VerifiedLoader {
            Say "downloading myboot.efi from $repo ($tag)"
            $loader   = Save-ReleaseFile 'myboot.efi'
            $checksum = Save-ReleaseFile 'myboot.efi.sha256'
            $expect = ((Get-Content -LiteralPath $checksum -Raw).Trim() -split '\s+')[0]
            $actual = (Get-FileHash -Algorithm SHA256 -LiteralPath $loader).Hash
            if ($expect -ne $actual) { throw "checksum mismatch (expected $expect, got $actual)." }
            Ok 'checksum verified'
            return $loader
        }

        # --- files on the ESP ----------------------------------------------------
        function Install-Files ($root, $loader) {
            $dest = "$root\$subDir"
            New-Item -ItemType Directory -Path $dest -Force | Out-Null
            $target = "$root$loaderPath"
            Copy-Item -LiteralPath $loader -Destination $target -Force
            if ((Get-FileHash -LiteralPath $target).Hash -ne (Get-FileHash -LiteralPath $loader).Hash) {
                throw "the copy at $target does not match the download."
            }

            $cfgPath = "$dest\config.toml"
            if (Test-Path -LiteralPath $cfgPath) {
                Say 'config exists, left unchanged'
            } else {
                $cfg = @'
# MyBoot configuration (created by install.ps1; safe to edit).
default = "auto"
timeout = 5
policy = "last-good-then-default"

[transaction]
confirm = true
max_tries = 3

[recovery]
rollback = "last-good"
'@
                [IO.File]::WriteAllText($cfgPath, $cfg, (New-Object Text.ASCIIEncoding))
                Say "created $cfgPath"
            }
            Ok "MyBoot placed at $dest (other loaders untouched)"
        }

        function Remove-Files ($root) {
            $dest = "$root\$subDir"
            if (-not (Test-Path -LiteralPath $dest)) { return $false }
            Remove-Item -LiteralPath $dest -Recurse -Force
            Ok "removed $dest"
            return $true
        }

        # --- firmware boot entry ---------------------------------------------------
        function Invoke-Bcdedit ([string[]]$arguments) {
            $output = & "$env:SystemRoot\System32\bcdedit.exe" @arguments | Out-String
            if ($LASTEXITCODE -ne 0) { throw "bcdedit $($arguments -join ' ') failed. $($output.Trim())" }
            return $output
        }

        # One object per firmware entry: its identifier line and its whole text. bcdedit prints
        # each entry as a title, a line of dashes, the identifier line and then the settings.
        function Get-FirmwareEntry {
            $sections = (Invoke-Bcdedit '/enum', 'firmware') -split '(?m)^-{3,}\s*$' | Select-Object -Skip 1
            foreach ($section in $sections) {
                $text = $section.Trim()
                [pscustomobject]@{ Identifier = ($text -split "`n")[0]; Text = $text }
            }
        }

        # GUIDs of the entries that start the loader on this ESP.
        function Get-MyBootGuid ($root) {
            foreach ($entry in Get-FirmwareEntry) {
                $ours = $entry.Text -match "\s$([regex]::Escape($loaderPath))(\s|$)" -and
                        $entry.Text -match "\spartition=$([regex]::Escape($root))(\s|$)"
                if ($ours -and $entry.Identifier -match $guidPattern) { $Matches[0] }
            }
        }

        function Test-InFirmwareOrder ($guid) {
            $manager = Get-FirmwareEntry | Where-Object { $_.Identifier -match '\{fwbootmgr\}' }
            return [bool]($manager -and $manager.Text -match [regex]::Escape($guid))
        }

        function New-MyBootEntry ($root) {
            $copied = Invoke-Bcdedit '/copy', '{bootmgr}', '/d', $label
            if ($copied -notmatch $guidPattern) { throw "bcdedit did not report the new entry's GUID. $($copied.Trim())" }
            $guid = $Matches[0]
            try {
                Invoke-Bcdedit '/set', $guid, 'device', "partition=$root" | Out-Null
                Invoke-Bcdedit '/set', $guid, 'path', $loaderPath | Out-Null
            } catch {
                # Half set up, it would be a second "Windows Boot Manager" called MyBoot.
                Invoke-Bcdedit '/delete', $guid, '/f' | Out-Null
                throw
            }
            return $guid
        }

        function Register-MyBoot ($root) {
            $guid = Get-MyBootGuid $root | Select-Object -First 1
            if ($guid) { Say 'firmware boot entry exists, reusing it' } else { $guid = New-MyBootEntry $root }

            # An entry already in the order keeps the place its owner gave it.
            if ($env:MYBOOT_MAKE_DEFAULT -eq '1') {
                Invoke-Bcdedit '/set', '{fwbootmgr}', 'displayorder', $guid, '/addfirst' | Out-Null
            } elseif (-not (Test-InFirmwareOrder $guid)) {
                Invoke-Bcdedit '/set', '{fwbootmgr}', 'displayorder', $guid, '/addlast' | Out-Null
            }

            if ($guid -notin @(Get-MyBootGuid $root) -or -not (Test-InFirmwareOrder $guid)) {
                throw "the firmware did not keep the '$label' boot entry ($guid)."
            }
            Ok "registered the '$label' firmware boot entry ($guid)"
        }

        function Unregister-MyBoot ($root) {
            $removed = $false
            foreach ($guid in @(Get-MyBootGuid $root)) {
                Invoke-Bcdedit '/delete', $guid, '/f' | Out-Null
                Ok "removed the firmware boot entry $guid"
                $removed = $true
            }
            return $removed
        }

        function Show-ManualRegistration ($root) {
            Say 'skipped the firmware boot entry (MYBOOT_NO_REGISTER=1). To add it yourself:'
            Say "  bcdedit /copy '{bootmgr}' /d $label"
            Say "  bcdedit /set '<new-guid>' device partition=$root"
            Say "  bcdedit /set '<new-guid>' path $loaderPath"
            Say "  bcdedit /set '{fwbootmgr}' displayorder '<new-guid>' /addlast"
        }

        # --- the two jobs ------------------------------------------------------------
        function Install-MyBoot {
            $register = $env:MYBOOT_NO_REGISTER -ne '1'
            $loader = Save-VerifiedLoader
            $esp = Open-Esp
            try {
                if ($register -and $esp.Root -notmatch '^[A-Za-z]:$') {
                    throw "MYBOOT_ESP must be a drive letter such as S: to add the boot entry (or set MYBOOT_NO_REGISTER=1)."
                }
                Say "using ESP: $($esp.Root)"
                Install-Files $esp.Root $loader
                if ($register) { Register-MyBoot $esp.Root } else { Show-ManualRegistration $esp.Root }
            } finally { Close-Esp $esp }

            if (Test-SecureBoot) {
                Warn 'Secure Boot is ON. MyBoot is not signed yet, so your PC will refuse to start it.'
                Warn 'Turn Secure Boot off in the firmware settings before you pick MyBoot.'
            }
            Ok "Done. Restart and pick '$label' from the firmware boot menu (F12/F9/F2/Esc, varies by maker)."
            Say 'Your existing bootloader is untouched -- keep it as a fallback until MyBoot is proven.'
        }

        function Uninstall-MyBoot {
            $esp = Open-Esp
            try {
                Say "using ESP: $($esp.Root)"
                $entryRemoved = Unregister-MyBoot $esp.Root
                $filesRemoved = Remove-Files $esp.Root
            } finally { Close-Esp $esp }
            if ($entryRemoved -or $filesRemoved) { Ok 'MyBoot uninstalled. Your other loaders were never touched.' }
            else { Say 'MyBoot is not installed here; nothing to remove.' }
        }

        # --- run ------------------------------------------------------------------------
        $workFolder = $PSScriptRoot
        $exitCode = 1
        try {
            Assert-Supported
            if ($env:MYBOOT_UNINSTALL -eq '1') { Uninstall-MyBoot } else { Install-MyBoot }
            $exitCode = 0
        } catch {
            Fail $_.Exception.Message
            Fail 'MyBoot stopped here. Your existing bootloader was not changed.'
        } finally {
            # Only the files this run created, then the folder if nothing else is in it.
            foreach ($file in 'myboot.efi', 'myboot.efi.sha256', 'install-myboot.ps1') {
                Remove-Item -LiteralPath (Join-Path $workFolder $file) -Force -ErrorAction SilentlyContinue
            }
            try { [IO.Directory]::Delete($workFolder) } catch { Warn "left the temporary folder $workFolder behind." }
        }
        if ($holdWindow) { Read-Host 'Press Enter to close this window' | Out-Null }
        exit $exitCode
    }

    # ==========================================================================
    # The launcher. Runs in the window the command was pasted into.
    # ==========================================================================
    $identity = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    $isAdmin  = $identity.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

    # An elevated process does not inherit this window's variables, so the options go
    # into the file as assignments.
    $settings = @{}
    foreach ($name in 'MYBOOT_REPO', 'MYBOOT_TAG', 'MYBOOT_ESP', 'MYBOOT_NO_REGISTER', 'MYBOOT_MAKE_DEFAULT', 'MYBOOT_UNINSTALL') {
        $settings[$name] = [Environment]::GetEnvironmentVariable($name)
    }
    if ($Uninstall) { $settings['MYBOOT_UNINSTALL'] = '1' }
    $lines = @(foreach ($name in $settings.Keys) {
        "`$env:$name = '$([Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent($settings[$name]))'"
    })
    $lines += "`$holdWindow = `$$(-not $isAdmin)"
    $lines += $installer.ToString()

    $folder = Join-Path ([IO.Path]::GetTempPath()) "myboot-$([Guid]::NewGuid().ToString('N'))"
    $file   = Join-Path $folder 'install-myboot.ps1'
    New-Item -ItemType Directory -Path $folder | Out-Null
    # With a BOM: Windows PowerShell reads a file without one in the old ANSI code page.
    [IO.File]::WriteAllText($file, ($lines -join "`r`n"), (New-Object Text.UTF8Encoding($true)))

    # Windows PowerShell by full path. A 32-bit process reaches the 64-bit one (which has
    # bcdedit) through Sysnative.
    $system = if ([Environment]::Is64BitOperatingSystem -and -not [Environment]::Is64BitProcess) { 'Sysnative' } else { 'System32' }
    $powershell = "$env:SystemRoot\$system\WindowsPowerShell\v1.0\powershell.exe"

    if ($isAdmin) {
        & $powershell -NoProfile -ExecutionPolicy Bypass -File $file
        if ($LASTEXITCODE -ne 0) { throw 'MyBoot did not finish; the reason is in the [fail] line above.' }
        return
    }

    Write-Host '[myboot] MyBoot needs administrator rights. Choose Yes when Windows asks;' -ForegroundColor Cyan
    Write-Host '[myboot] it then continues in a new administrator PowerShell window.' -ForegroundColor Cyan
    try {
        Start-Process $powershell -Verb RunAs -ArgumentList "-NoProfile -ExecutionPolicy Bypass -File `"$file`""
    } catch {
        [IO.File]::Delete($file)
        [IO.Directory]::Delete($folder)
        throw "Administrator rights were not given, so nothing was changed. Run the command again and choose Yes. ($($_.Exception.Message))"
    }
} $Uninstall.IsPresent
