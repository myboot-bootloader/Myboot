# NixOS module: the OS side of MyBoot's transactional boot (confirm + liveness).
# Exported by the flake as `nixosModules.myboot`. `self` is the MyBoot flake.
self:
{ config, lib, pkgs, ... }:
let
  cfg = config.services.myboot;
in
{
  options.services.myboot = {
    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.myboot-host;
      defaultText = lib.literalExpression "myboot.packages.\${system}.myboot-host";
      description = "The MyBoot host CLI providing `myboot bless`.";
    };

    bless.enable = lib.mkEnableOption ''
      confirming ("blessing") each boot that came through MyBoot once
      boot-complete.target is reached. Without a confirmation MyBoot counts the
      boot as failed and, after max_tries, stops choosing that entry
    '';

    bless.checkNoFailures = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Require systemd-boot-check-no-failures.service for boot-complete.target,
        so a boot in which any unit failed is not confirmed. NixOS does not enable
        that upstream unit by default.
      '';
    };

    panicRebootSecs = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 10;
      description = ''
        Add `panic=N` to the kernel command line, so a kernel panic reboots into
        MyBoot (which then counts the failed attempt) instead of hanging. 0 leaves
        the kernel default.
      '';
    };
  };

  config = lib.mkIf cfg.bless.enable (lib.mkMerge [
    {
      environment.systemPackages = [ cfg.package ];
      systemd.services.myboot-bless = {
        description = "Mark the current MyBoot boot as good";
        # No default dependencies (as systemd-bless-boot.service): otherwise
        # multi-user.target is ordered after this unit, and boot-complete.target
        # (after multi-user.target via the no-failures check) closes a cycle.
        requires = [ "boot-complete.target" ];
        after = [ "local-fs.target" "boot-complete.target" ];
        conflicts = [ "shutdown.target" ];
        before = [ "shutdown.target" ];
        wantedBy = [ "multi-user.target" ];
        unitConfig = {
          DefaultDependencies = false;
          ConditionPathIsDirectory = "/sys/firmware/efi/efivars";
        };
        # chattr: efivarfs creates MyBoot's variables immutable.
        path = [ pkgs.e2fsprogs ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${cfg.package}/bin/myboot bless";
        };
      };
    }
    (lib.mkIf cfg.bless.checkNoFailures {
      systemd.additionalUpstreamSystemUnits = [ "systemd-boot-check-no-failures.service" ];
      systemd.services.systemd-boot-check-no-failures.requiredBy = [ "boot-complete.target" ];
    })
    (lib.mkIf (cfg.panicRebootSecs > 0) {
      boot.kernelParams = [ "panic=${toString cfg.panicRebootSecs}" ];
    })
  ]);
}
