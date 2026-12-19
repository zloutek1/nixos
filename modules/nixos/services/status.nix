# A status page: Gatus, behind Caddy on the tailnet. It shows what the guest
# runs and whether it works, from what the modules already declare:
# - every unit of every group (homelab.groupUnits), as running or not;
# - every homelab.checks probe, the same ones homelab-check runs;
# - the Mac's rest-server, the one Mac piece the guest can see.
#
# Units and probes are Gatus "external endpoints": a root timer runs them every
# 2 minutes and pushes the results. An endpoint with no push for 10 minutes
# turns red, so a dead pusher shows too. If the page doesn't load at all, the
# VM (or Caddy) is down: use homelab-check on the Mac.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.homelab.services.status;
  port = 8080;
  api = "http://127.0.0.1:${toString port}";
  state = "/var/lib/homelab-status";

  # Gatus' key for an endpoint (config/key/key.go in Gatus 5.36).
  sanitize =
    s:
    lib.replaceStrings
      [
        "/"
        "_"
        "."
        ","
        " "
        "#"
        "+"
        "&"
      ]
      [
        "-"
        "-"
        "-"
        "-"
        "-"
        "-"
        "-"
        "-"
      ]
      (lib.toLower (lib.trim s));
  key = group: name: "${sanitize group}_${sanitize name}";

  probes = config.homelab.checkScripts;

  pushed =
    lib.concatLists (
      lib.mapAttrsToList (
        group: units:
        map (unit: {
          inherit group;
          name = unit;
          kind = "unit";
          run = unit;
        }) units
      ) config.homelab.groupUnits
    )
    ++ lib.mapAttrsToList (name: script: {
      group = "checks";
      inherit name;
      kind = "probe";
      run = script;
    }) probes;

  push = pkgs.writeShellApplication {
    name = "homelab-status-push";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.systemd
    ];
    text = ''
      token=$(cat ${state}/token)
      send() {
        curl -fsS -o /dev/null -m 10 -X POST -G \
          -H "Authorization: Bearer $token" \
          --data-urlencode "success=$2" --data-urlencode "error=$3" \
          "${api}/api/v1/endpoints/$1/external" ||
          echo "push failed for $1" >&2
      }
      unit() {
        local s
        s=$(systemctl is-active "$2" || true)
        if [ "$s" = active ]; then send "$1" true ""; else send "$1" false "$s"; fi
      }
      probe() {
        local out
        if out=$(timeout 60 "$2" 2>&1); then
          send "$1" true ""
        else
          send "$1" false "$(printf '%s' "$out" | tail -c 500)"
        fi
      }
      ${lib.concatMapStrings (
        p: "${p.kind} ${lib.escapeShellArg (key p.group p.name)} ${lib.escapeShellArg p.run}\n"
      ) pushed}
    '';
  };
in
{
  options.homelab.services.status = {
    enable = lib.mkEnableOption "the Gatus status page";
    domain = lib.mkOption {
      type = lib.types.str;
      example = "status.example.com";
      description = "The HTTPS name the status page is served at, through Caddy.";
    };
  };

  config = lib.mkIf cfg.enable {
    services.gatus = {
      enable = true;
      environmentFile = "${state}/gatus.env";
      settings = {
        web = {
          address = "127.0.0.1";
          inherit port;
        };
        storage = {
          type = "sqlite";
          path = "/var/lib/gatus/data.db";
        };
        ui = {
          title = "homelab";
          header = "homelab";
        };
        external-endpoints = map (p: {
          inherit (p) name group;
          # Expanded by Gatus from gatus.env.
          token = "\${HOMELAB_STATUS_TOKEN}";
          heartbeat.interval = "10m";
        }) pushed;
        endpoints = [
          {
            name = "rest-server (backup repo)";
            group = "mac-mini";
            url = "http://host.lima.internal:8000/";
            interval = "2m";
            # It asks every client for a password.
            conditions = [ "[STATUS] == 401" ];
          }
        ];
      };
    };

    # Started means listening, so the first push after a boot isn't lost.
    systemd.services.gatus.serviceConfig.ExecStartPost = pkgs.writeShellScript "gatus-wait" ''
      for _ in $(seq 60); do
        ${pkgs.curl}/bin/curl -fsS -o /dev/null ${api}/health && exit 0
        sleep 1
      done
      exit 1
    '';

    # The push token never leaves the guest, so it is made here once instead
    # of living in sops.
    systemd.services.homelab-status-token = {
      description = "Create the Gatus push token";
      wantedBy = [ "multi-user.target" ];
      before = [ "gatus.service" ];
      requiredBy = [ "gatus.service" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
      };
      script = ''
        install -d -m 700 ${state}
        if [ ! -s ${state}/token ]; then
          (umask 077; head -c 32 /dev/urandom | ${pkgs.coreutils}/bin/base64 | tr -dc 'A-Za-z0-9' > ${state}/token)
        fi
        (umask 077; echo "HOMELAB_STATUS_TOKEN=$(cat ${state}/token)" > ${state}/gatus.env)
      '';
    };

    systemd.services.homelab-status-push = {
      description = "Push unit and probe results to Gatus";
      after = [ "gatus.service" ];
      requires = [ "gatus.service" ];
      # Probes may call system commands such as restic-homelab, as they do
      # under homelab-guest-check.
      path = [ "/run/current-system/sw" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = lib.getExe push;
      };
    };
    systemd.timers.homelab-status-push = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnBootSec = "1m";
        OnUnitActiveSec = "2m";
      };
    };

    homelab.services.caddy.hosts.${cfg.domain} = "127.0.0.1:${toString port}";
    homelab.checks.gatus = "${pkgs.curl}/bin/curl -fsS -o /dev/null ${api}/health";
  };
}
