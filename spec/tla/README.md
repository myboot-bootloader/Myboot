# TLA+ specification

`BootTransaction.tla` models the boot transaction (report §3.11). Check it with:

```
tlc BootTransaction.tla -config Bounded.cfg
```

Intended to establish `TypeOK`, `NoDeadEnd` (safety) and `EventuallyResolved`
(liveness) on the bounded instance.

**Status (2026-10-24): not currently model-checkable.** SANY rejects the module:
`StartAttempt` (line 9) uses `Select` before it is defined ("Unknown operator: `Select'").
With that line moved below `Select`, TLC then stops at
`NoEntry == CHOOSE x : x \notin Entries`, an unbounded CHOOSE that needs a model value in
`Bounded.cfg`. Both defects predate the cross-boot work and are left for a separate,
TLC-verified change.

**Relation to the code.** `triesLeft` and `lastGood` are what
`transaction::reconcile` now persists across boots (marker v2 attempt counter,
`BootExhausted`, `LastGood`). Counting is "consecutive unconfirmed attempts of the same
entry", and only for OS families that have confirmed at least once. `EventuallyResolved`
relies on `WF_vars(DetectFailure)`. In reality that holds only as far as a failed boot
comes back to MyBoot: a returned LoadImage/StartImage, the UEFI watchdog before
ExitBootServices, `panic=N`, or a systemd hardware watchdog. A kernel that freezes before
userspace without panicking is outside it.
