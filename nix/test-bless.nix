# NixOS VM test for nixosModules.myboot (run: nix build .#checks.x86_64-linux.nixos-bless).
# Boots NixOS on OVMF so the kernel exposes a real efivarfs, then drives
# `myboot bless` against variables created inside the VM's own NVRAM.
{ self, pkgs }:
pkgs.testers.runNixOSTest {
  name = "myboot-bless";
  nodes.machine = { ... }: {
    imports = [ self.nixosModules.myboot ];
    virtualisation.useEFIBoot = true;
    services.myboot.bless.enable = true;
  };
  testScript = ''
    G = "6f4e0b2a-1c3d-4e5f-9a8b-0c1d2e3f4a5b"
    V = "/sys/firmware/efi/efivars"
    E = "nixos:gen23@vol0c550065d826754e"

    def put(name, attrs, payload):
        # efivarfs file = 4-byte little-endian attribute word + payload.
        # %b expands the \t separators in the payload.
        machine.succeed(f"printf '\\x{attrs:02x}\\x00\\x00\\x00%b' '{payload}' > {V}/{name}-{G}")

    def payload(name):
        return machine.succeed(f"tail -c +5 {V}/{name}-{G}")

    machine.wait_for_unit("multi-user.target")
    # No ordering cycle (systemd breaks one by deleting a job and logging it).
    machine.fail("journalctl -b | grep -q 'ordering cycle'")

    with subtest("bless runs after boot-complete.target, gated by the no-failures check"):
        machine.wait_until_succeeds("systemctl show -p ActiveState --value boot-complete.target | grep -qx active")
        machine.succeed("systemctl show -p Requires --value boot-complete.target | grep -q systemd-boot-check-no-failures.service")
        machine.succeed("systemctl is-active systemd-boot-check-no-failures.service")
        machine.wait_until_succeeds("journalctl -u myboot-bless | grep -q 'no pending boot marker found'", timeout=60)
        machine.fail("systemctl is-failed myboot-bless")  # nothing to bless is not a failure

    with subtest("no BootSession: refuse, exit 0, marker untouched"):
        put("BootAttempt", 7, f"0\\t{E}\\t2\\t00000000000000ab")
        print(machine.succeed(f"lsattr {V}/BootAttempt-{G}"))
        machine.succeed(f"lsattr {V}/BootAttempt-{G} | cut -c1-20 | grep -q i")  # efivarfs made it immutable
        machine.succeed("systemctl restart myboot-bless")
        machine.succeed("journalctl -u myboot-bless | grep -q 'did not come through MyBoot'")
        assert payload("BootAttempt") == f"0\t{E}\t2\t00000000000000ab"

    with subtest("the OS cannot create the volatile BootSession (only pre-OS code can)"):
        # UEFI: after ExitBootServices only NV+RT variables can be set, so a
        # booted OS cannot forge the session that proves a boot came via MyBoot.
        status, out = machine.execute(
            f"( printf '\\x06\\x00\\x00\\x00%b' '{E}\\t00000000000000ab' > {V}/BootSession-{G} ) 2>&1"
        )
        print(out)
        assert status != 0, "creating a volatile variable from the OS must fail"

    with subtest("a plain write to the immutable marker fails (why bless runs chattr -i)"):
        status, out = machine.execute(
            f"( printf '\\x07\\x00\\x00\\x00%b' '1\\t{E}' > {V}/BootAttempt-{G} ) 2>&1"
        )
        print(out)
        assert status != 0, "efivarfs must refuse writes to an immutable variable"
        assert payload("BootAttempt") == f"0\t{E}\t2\t00000000000000ab"

    with subtest("--force blesses through the immutable efivarfs file, keeping attempt/session"):
        machine.succeed(f"lsattr {V}/BootAttempt-{G} | cut -c1-20 | grep -q i")
        machine.succeed(f"myboot bless --force | grep -q 'blessed: {E}'")
        assert payload("BootAttempt") == f"1\t{E}\t2\t00000000000000ab", payload("BootAttempt")

    with subtest("reset-tries deletes the immutable BootExhausted variable"):
        put("BootExhausted", 7, E)
        machine.succeed("myboot reset-tries | grep -q 'cleared exhausted entries'")
        machine.fail(f"test -e {V}/BootExhausted-{G}")

    with subtest("panic=N is on the kernel command line"):
        machine.succeed("grep -q 'panic=10' /proc/cmdline")
  '';
}
