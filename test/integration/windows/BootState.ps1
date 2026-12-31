# Reads what an install changed: the EFI System Partition, the boot store and the
# firmware's own boot variables. Only reads. Dot-source it from a test.

Add-Type -Namespace MyBootTest -Name Firmware -MemberDefinition @'
[StructLayout(LayoutKind.Sequential, Pack=4)] struct Privileges { public uint Count; public long Luid; public uint Attributes; }
[DllImport("advapi32.dll", SetLastError=true)] static extern bool OpenProcessToken(IntPtr process, uint access, out IntPtr token);
[DllImport("advapi32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern bool LookupPrivilegeValue(string host, string name, out long luid);
[DllImport("advapi32.dll", SetLastError=true)] static extern bool AdjustTokenPrivileges(IntPtr token, bool disable, ref Privileges state, uint length, IntPtr previous, IntPtr needed);
[DllImport("kernel32.dll")] static extern IntPtr GetCurrentProcess();
[DllImport("kernel32.dll", CharSet=CharSet.Unicode, SetLastError=true)] static extern uint GetFirmwareEnvironmentVariableW(string name, string vendor, byte[] value, uint size);
public static byte[] Read(string name) {
    IntPtr token; long luid;
    OpenProcessToken(GetCurrentProcess(), 0x28, out token);
    LookupPrivilegeValue(null, "SeSystemEnvironmentPrivilege", out luid);
    var state = new Privileges { Count = 1, Luid = luid, Attributes = 2 };
    AdjustTokenPrivileges(token, false, ref state, 0, IntPtr.Zero, IntPtr.Zero);
    var buffer = new byte[4096];
    uint read = GetFirmwareEnvironmentVariableW(name, "{8be4df61-93ca-11d2-aa0d-00e098032b8c}", buffer, (uint)buffer.Length);
    if (read == 0) throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error(), "firmware variable " + name);
    Array.Resize(ref buffer, (int)read);
    return buffer;
}
'@

function Get-SystemEsp {
    Get-Partition | Where-Object { $_.GptType -eq '{c12a7328-f81f-11d2-ba4b-00a0c93ec93b}' -and $_.IsSystem }
}

# \\?\Volume{...}\ paths read an ESP that has no drive letter.
function Get-EspVolume($Partition = (Get-SystemEsp)) { $Partition.AccessPaths | Where-Object { $_ -like '\\?\*' } | Select-Object -First 1 }

function Get-FileSha256([string]$Path) {
    $sha = [Security.Cryptography.SHA256]::Create()
    [BitConverter]::ToString($sha.ComputeHash([IO.File]::ReadAllBytes($Path))).Replace('-', '')
}

# "path hash" for every ESP file MyBoot must not touch. Two things that Windows itself writes
# are left out: the boot store (BCD and its logs), whose content Get-BootStore compares, and
# "System Volume Information", which Windows keeps on any volume that gets a drive letter.
function Get-OtherEspFiles {
    $root = Get-EspVolume
    [IO.Directory]::GetFiles($root, '*', 'AllDirectories') | ForEach-Object { $_.Substring($root.Length) } |
        Where-Object { $_ -notmatch '^(EFI\\MyBoot|System Volume Information)\\' -and $_ -notmatch '\\BCD(\.LOG\d?)?$' } | Sort-Object |
        ForEach-Object { "$_ $(Get-FileSha256 "$root$_")" }
}

function Get-BootStore { (bcdedit /enum all) -join "`n" }

function Get-MyBootStoreEntry {
    ((bcdedit /enum firmware) -join "`n") -split "`n`n" | Where-Object { $_ -match '\\EFI\\MyBoot\\BOOTX64\.EFI' }
}

function Get-StoreOrder {
    $manager = ((bcdedit /enum firmware) -join "`n") -split "`n`n" | Where-Object { $_ -match '\{fwbootmgr\}' }
    [regex]::Matches($manager, '\{[^}]+\}') | ForEach-Object { $_.Value } | Where-Object { $_ -ne '{fwbootmgr}' }
}

# The UEFI BootOrder, each entry decoded from its Boot#### variable (UEFI spec 3.1.3).
function Get-FirmwareBootOrder {
    $order = [MyBootTest.Firmware]::Read('BootOrder')
    for ($i = 0; $i -lt $order.Length; $i += 2) {
        $name = 'Boot{0:X4}' -f [BitConverter]::ToUInt16($order, $i)
        $raw = [MyBootTest.Firmware]::Read($name)
        $end = 6
        while ([BitConverter]::ToUInt16($raw, $end) -ne 0) { $end += 2 }
        $entry = [ordered]@{
            Name = $name; Active = [bool]($raw[0] -band 1)
            Description = [Text.Encoding]::Unicode.GetString($raw, 6, $end - 6); PartitionGuid = $null; File = $null
        }
        $at = $end + 2; $stop = $at + [BitConverter]::ToUInt16($raw, 4)
        while ($at -lt $stop) {
            $length = [BitConverter]::ToUInt16($raw, $at + 2)
            if ($raw[$at] -eq 4 -and $raw[$at + 1] -eq 1) { $entry.PartitionGuid = [Guid][byte[]]$raw[($at + 24)..($at + 39)] }
            if ($raw[$at] -eq 4 -and $raw[$at + 1] -eq 4) { $entry.File = [Text.Encoding]::Unicode.GetString($raw, $at + 4, $length - 4).TrimEnd([char]0) }
            $at += $length
        }
        [pscustomobject]$entry
    }
}
