# Integration scenarios (report §5.5)

Boot Windows/Linux, discover NixOS generations, generation rollback, boot-order drift repair.

`windows/` tests `install.ps1` end to end on disposable Windows machines (the
`windows-installer` workflow). It types the documented commands into ordinary, not
elevated terminal windows and reads the result back from the EFI System Partition, the
boot store and the firmware's own boot variables. It never boots MyBoot.
