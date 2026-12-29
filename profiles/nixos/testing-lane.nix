{ config
, lib
, pkgs
, ...
}:
# Single declarative policy for the non-prod/testing lane.  Hypervisors import
# this through nixos-shell-vm-inventory.nix; prod shapes keep every
# non-prod/test workload off the boot path unless it is one of the explicit SAT
# exemptions (the -new router VMs).  On-demand starts go through the existing
# nixos-shell-vm-manager service units, not a second lifecycle system.
let
  cfg = config.local.testingLane;

  allowedVms = lib.unique (cfg.nonProdInstances ++ [ cfg.lowPriorityVmName ]);

  testingLaneCli = pkgs.writeShellApplication {
    name = "testing-lane";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.gnugrep
      pkgs.systemd
    ];
    text = ''
            set -euo pipefail
            systemctl_bin="''${SYSTEMCTL_BIN:-${pkgs.systemd}/bin/systemctl}"
            allowed=( ${lib.concatStringsSep " " (map lib.escapeShellArg allowedVms)} )

            usage() {
              cat >&2 <<'USAGE'
      usage: testing-lane start <vm>... | stop <vm>... | status [<vm>...]

      Starts/stops only non-prod/test nixos-shell VMs on demand through the existing
      nixos-shell-vm-manager units. Prod and P0-worker VMs are refused.
      USAGE
            }

            is_allowed() {
              local target="$1" name
              for name in "''${allowed[@]}"; do
                [[ "$target" == "$name" ]] && return 0
              done
              return 1
            }

            cmd="''${1:-status}"
            shift || true
            case "$cmd" in
              start | stop)
                [ "$#" -gt 0 ] || { usage; exit 2; }
                for vm in "$@"; do
                  if ! is_allowed "$vm"; then
                    echo "testing-lane: refusing to $cmd non-test workload '$vm'" >&2
                    exit 2
                  fi
                  "$systemctl_bin" "$cmd" "$vm-vm.service"
                done
                ;;
              status)
                if [ "$#" -eq 0 ]; then
                  for vm in "''${allowed[@]}"; do
                    printf '%s: ' "$vm"
                    "$systemctl_bin" is-active "$vm-vm.service" || true
                  done
                else
                  for vm in "$@"; do
                    is_allowed "$vm" || {
                      echo "testing-lane: refusing to inspect non-test workload '$vm'" >&2
                      exit 2
                    }
                    "$systemctl_bin" status --no-pager "$vm-vm.service" || true
                  done
                fi
                ;;
              *)
                usage
                exit 2
                ;;
            esac
    '';
  };
in
{
  options.local.testingLane = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Declare the dedicated low-priority non-P0/P1 testing VM on this
        hypervisor.  The policy and on-demand CLI exist on every importing host
        even when this is false; no test VM is ever added to startOnBoot by
        this option.
      '';
    };

    nonProdInstances = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        # preprod/testing clusters are not required by prod
        "s-k3s-sigma"
        "s-k3s-tau"
        "s-k3s-sigma-testing"
        "s-k3s-tau-testing"
        "s-k3s-cobalt"
        # legacy lab/test helper VMs
        "s-router-clab"
        "s-router-nixos"
        "s-router-test-clients"
        "s-test"
        "s-test-l-esp"
        # SAT/test router candidates; exempt from the boot filter below
        "s-router-neon-new"
        "s-router-cobalt-new"
      ];
      description = ''
        VM instances that are non-prod or test-only.  They are never started on
        boot unless listed in alwaysOnTestExemptInstances, and are started on
        demand with `testing-lane start <name>`.
      '';
    };

    alwaysOnTestExemptInstances = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "s-router-neon-new"
        "s-router-cobalt-new"
      ];
      description = ''
        The only test/SAT VMs allowed to remain always-on (the -new router
        candidates).  All other nonProdInstances are forced off the boot path.
      '';
    };

    lowPriorityVmName = lib.mkOption {
      type = lib.types.str;
      default = "s-testing-lowprio";
      description = "Name of the dedicated low-priority non-P0/P1 testing VM.";
    };

    testingBranch = lib.mkOption {
      type = lib.types.str;
      default = "testing";
      description = "Non-main branch that carries the testing push street.";
    };

    testingQueuePath = lib.mkOption {
      type = lib.types.str;
      default = "agent-queue/testing-queue.json";
      description = "P2+ issue queue carried on the testing branch.";
    };

    cli = lib.mkOption {
      type = lib.types.package;
      readOnly = true;
      default = testingLaneCli;
      description = "On-demand testing-lane VM start/stop/status helper.";
    };
  };

  config = {
    assertions = [
      {
        assertion = lib.all (name: builtins.elem name cfg.nonProdInstances) cfg.alwaysOnTestExemptInstances;
        message = "local.testingLane.alwaysOnTestExemptInstances must be a subset of nonProdInstances";
      }
      {
        assertion = cfg.lowPriorityVmName != "s-agents";
        message = "local.testingLane.lowPriorityVmName must not be the serial P0 worker";
      }
      {
        assertion = cfg.testingBranch != "main" && cfg.testingBranch != "refs/heads/main";
        message = "local.testingLane.testingBranch must be a non-main branch";
      }
    ];

    environment.systemPackages = [ cfg.cli ];
  };
}
