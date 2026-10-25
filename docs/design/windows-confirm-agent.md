# Windows confirm agent (design only — UNPROVEN, not implemented)

Status: deferred. Two things block it.
1. **CLAUDE.md §0.7 decision needed.** The Windows firmware-variable APIs are
   `unsafe extern "system"` calls, whether declared by hand or through `windows-sys`, and
   §0.7 allows `unsafe` only in `crates/platform`, `crates/arch` and
   `crates/engine/src/direct_boot.rs`.
2. **No installed Windows to test on.** Tests W-1..W-3 below need one.

Until then Windows entries are safe by construction. `transaction::reconcile` only counts
an OS family after a confirmed marker for that family has been seen (`BlessSeen`), and
nothing confirms Windows today. So a Windows entry is never counted or exhausted. MyBoot
needs no change when an agent arrives: its first successful bless adds `windows@<volume>`
to `BlessSeen`, and counting starts from the next boot.

## Design

- `myboot.exe bless`: a Windows build of host-cli. The firmware-variable backend is split
  by target (`fwvars/linux.rs` = today's efivarfs code, `fwvars/windows.rs`).
- Windows backend:
  - `OpenProcessToken` → `LookupPrivilegeValueW(SE_SYSTEM_ENVIRONMENT_NAME)` →
    `AdjustTokenPrivileges`. The privilege is held by Administrators and SYSTEM;
    `AdjustTokenPrivileges` enables it. No undocumented calls.
  - Then `GetFirmwareEnvironmentVariableExW` / `SetFirmwareEnvironmentVariableExW` with
    GUID `{6f4e0b2a-1c3d-4e5f-9a8b-0c1d2e3f4a5b}` and attributes `0x7`.
  - Same protocol as Linux: verify the volatile `BootSession` against `BootAttempt`, flip
    only the flag, and leave an already-confirmed marker alone.
- Legacy BIOS: Microsoft's documented probe. `ERROR_INVALID_FUNCTION` from a dummy call
  means no UEFI, so exit without action.
- Trigger: a SYSTEM scheduled task, registered by `install.ps1`:
  ```powershell
  $action    = New-ScheduledTaskAction -Execute "$env:ProgramFiles\MyBoot\myboot.exe" -Argument 'bless'
  $trigger   = New-ScheduledTaskTrigger -AtLogOn
  $trigger.Delay = 'PT2M'
  $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
  Register-ScheduledTask -TaskName 'MyBoot Bless' -Action $action -Trigger $trigger -Principal $principal -Force
  ```
- Rejected:
  - `RtlAdjustPrivilege`: undocumented and unnecessary.
  - Disabling Fast Startup: MyBoot's state is in NVRAM, not on the ESP.

## Tests needed before Windows is counted

| # | Check |
|---|---|
| W-1 | `myboot.exe bless` confirms a MyBoot-armed boot on an installed Windows |
| W-2 | the volatile `BootSession` is readable from Windows after `bootmgfw.efi` chainloads |
| W-3 | a Fast-Startup boot still fires the logon task |
