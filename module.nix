{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.programs.sqlq;
  sqlq = pkgs.callPackage ./package.nix { };
  cred = "/etc/sqlq/databases.cred";
  systemd = config.systemd.package;

  # Root half, reached only through the sudo rule below. Each query runs as a throwaway
  # DynamicUser unit; PID 1 decrypts the config (TPM2 + host key) into that unit's private
  # in-memory credentials dir, so the plaintext never touches disk and no long-lived user
  # can read it. systemd-run stops parsing options at the command, so "$@" only ever
  # reaches sqlq's argv; the unit starts with a clean environment.
  run = pkgs.writeShellScript "sqlq-run" ''
    if [ ! -e ${cred} ]; then
      echo "sqlq: no databases configured yet; ask the user to run 'sqlq edit'" >&2
      exit 1
    fi
    rc=0
    # SUDO_USER is set by sudo itself, so the caller cannot forge it.
    ${systemd}/bin/systemd-run --quiet --pipe --wait --collect \
      --description=sqlq --setenv=SQLQ_CALLER="''${SUDO_USER:-?}" \
      -p DynamicUser=yes -p ProtectHome=yes -p PrivateDevices=yes \
      -p LoadCredentialEncrypted=sqlq:${cred} \
      ${sqlq}/bin/sqlq "$@" || rc=$?
    # 243 = EXIT_CREDENTIALS: the unit never started, so sqlq printed nothing itself
    if [ "$rc" -eq 243 ]; then
      echo "sqlq: could not decrypt ${cred} (TPM or host key changed?); ask the user to re-run 'sqlq edit'" >&2
    fi
    exit "$rc"
  '';

  # `sqlq edit`: for humans, to add/change databases. Needs the sudo password (no NOPASSWD
  # rule), so an agent cannot use it. The plaintext exists only in /dev/shm while editing.
  edit = pkgs.writeShellScript "sqlq-edit" ''
    set -euo pipefail
    [ "$EUID" -eq 0 ] || exec /run/wrappers/bin/sudo EDITOR="''${EDITOR:-nano}" "$0" "$@"
    tmp=$(mktemp -p /dev/shm sqlq.XXXXXX.toml)
    trap 'rm -f "$tmp"' EXIT
    [ ! -e ${cred} ] || ${systemd}/bin/systemd-creds decrypt --name=sqlq ${cred} "$tmp" \
      || echo "sqlq: cannot decrypt the existing config (TPM or host key changed?); starting empty" >&2
    [ -s "$tmp" ] || cat > "$tmp" <<'TOML'
    # One table per database. [name] is what agents pass to `sqlq query <name>`;
    # description shows in `sqlq list`; every other key goes to libpq as-is.
    # Use a read-only DB user. Uncomment and fill in:
    #
    # [app-test]
    # description = "Application DB (test, read-only)"
    # host = "xxx.proxy-xxx.us-east-1.rds.amazonaws.com"
    # port = 5432
    # dbname = "app"
    # user = "agent_ro"
    # password = "..."
    # sslmode = "require"
    TOML
    "$EDITOR" "$tmp"
    ${systemd}/bin/systemd-creds encrypt --with-key=tpm2+host --name=sqlq "$tmp" ${cred}
    echo "sqlq: saved ${cred}"
  '';

  # What everyone runs. `edit` takes the password-protected path; everything else is a query.
  wrapper = pkgs.writeShellScriptBin "sqlq" ''
    if [ "''${1-}" = edit ]; then exec ${edit}; fi
    exec /run/wrappers/bin/sudo -n ${run} "$@"
  '';
in
{
  options.programs.sqlq = {
    enable = lib.mkEnableOption "sqlq, read-only SQL for agents";
    users = lib.mkOption {
      type = with lib.types; listOf str;
      default = [ ];
      example = [ "alice" ];
      description = "Users who may run queries (NOPASSWD sudo rule for the query script only).";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.tmpfiles.rules = [ "d /etc/sqlq 0700 root root -" ];

    # Only this exact store path, any arguments.
    security.sudo.extraRules = [
      {
        inherit (cfg) users;
        runAs = "root";
        commands = [
          {
            command = "${run}";
            options = [ "NOPASSWD" ];
          }
        ];
      }
    ];

    environment.systemPackages = [ wrapper ];
  };
}
