# sqlq

Read-only SQL for coding agents against named Postgres databases, with credentials the agent
cannot read.

```bash
sqlq list                                # configured databases: name, user@host/db, description
sqlq query <db> "select ... limit 50"    # CSV; --json for objects; --max-rows N (default 1000)
sqlq query <db> - < query.sql            # SQL from stdin
sqlq edit                                # humans only: add/change databases (sudo password)
```

## Install (NixOS)

```nix
# flake.nix
inputs.sqlq.url = "git+ssh://git@github.com/BasitAli/sqlq";

# a NixOS module
imports = [ inputs.sqlq.nixosModules.default ];
programs.sqlq = { enable = true; users = [ "alice" ]; };
```

Then `sqlq edit`. It opens a commented example; one TOML table per database, and every key
other than `description` goes to libpq as-is (`sslmode`, `connect_timeout`, ...):

```toml
[app-test]
description = "Application DB (test, read-only)"
host = "xxx.proxy-xxx.us-east-1.rds.amazonaws.com"
port = 5432
dbname = "app"
user = "agent_ro"
password = "..."
sslmode = "require"
```

Keep a copy of the plaintext in a password manager: the saved file only decrypts on this machine.

## How the password stays hidden

Anything an agent can run as your user, it can also `cat`, so a config file, env var, keyring
entry or MCP server env holding the password would be readable. A Linux keyring has no per-app
access control (same-UID processes can impersonate each other), and SSM is no better when agents
share your AWS profile. Only a different UID hides it.

- `/etc/sqlq/databases.cred` is `systemd-creds` ciphertext sealed with **TPM2 + host key**
  (`/var/lib/systemd/credential.secret`). A copy is useless on any other machine.
- `sqlq` runs `sudo -n` on one script, allowed by a NOPASSWD rule pinned to its store path.
  That script `systemd-run`s the tool as a throwaway `DynamicUser` unit with
  `LoadCredentialEncrypted`: PID 1 decrypts into that unit's private in-memory credentials dir.
- `systemd-run` stops parsing options at the command, so caller args only reach sqlq's argparse
  (tested: `--property=User=root` is rejected by sqlq, not applied). The unit starts with a clean
  environment, so the caller cannot steer libpq or Python.
- `sqlq edit` has no NOPASSWD rule: it needs the user's sudo password and a terminal. It decrypts
  into `/dev/shm`, opens `$EDITOR`, re-encrypts, deletes the plaintext.

**Never run the tool from a working copy with credentials.** The NOPASSWD rule must point at a
Nix store path; an agent can edit a checkout. Changes reach the machine only through
`nix flake update sqlq` + rebuild, which needs the sudo password.

## How read-only is enforced

1. **A read-only DB user.** The real guarantee; everything below is defence in depth.
2. Every query runs in `BEGIN READ ONLY` and is never committed (the connection is closed).
3. **One statement per call.** psycopg sends parameterless queries over the simple protocol,
   which accepts `COMMIT; DELETE ...` and escapes (2). `conn.pipeline()` forces the extended
   protocol, and the server rejects multiple statements ("cannot insert multiple commands into a
   prepared statement"). `SET TRANSACTION READ WRITE` alone succeeds (SET takes no snapshot), but
   nothing can run after it in the same call.
4. `SET LOCAL statement_timeout = '60s'`. Not connection `options`: RDS Proxy rejects those
   ("RDS Proxy currently does not support command-line options").

Not stopped by a read-only transaction, so the DB user must lack them: `dblink_exec` /
`postgres_fdw` (writes in another session), `pg_terminate_backend`, `pg_read_file`, `lo_export`.

## Logs

One journal line per query, tagged `sqlq`:

```bash
journalctl -t sqlq -n 50                 # recent queries
journalctl -t sqlq -f                    # follow live
journalctl -t sqlq --since today -g error
```

```
sqlq[4242]: caller=alice db=app-test rows=12 ms=48 sql=select ... limit 50
sqlq[4250]: caller=alice db=app-test error='cannot execute INSERT in a read-only transaction' ms=9 sql=insert ...
```

`caller` comes from `SUDO_USER`, which sudo sets, so the agent cannot forge it. The log holds
the SQL text (never credentials), so literals in a `WHERE` (an email, say) end up in the journal,
readable by `wheel` / `systemd-journal`. The DB side sees `application_name = sqlq`.

## Gotchas

- **A credential that fails to load is silent.** systemd never starts the unit and `systemd-run`
  exits 243 (`EXIT_CREDENTIALS`) with no output, even for `--help`. `sqlq-run` checks the file
  exists first and translates 243 into a message; `sqlq edit` starts empty if decrypt fails.
- **TPM-bound.** Reinstall, TPM clear or a lost `credential.secret` means re-entering the config.
  `systemd-creds` warns that `credential.secret` is not on encrypted media when the disk has no
  LUKS: harmless on its own (the TPM is still needed), but whoever holds the whole machine may
  be able to decrypt.
- **Claude Code's Bash sandbox breaks it.** bubblewrap sets `no_new_privs`, so the setuid `sudo`
  fails. Add `sqlq` to `sandbox.excludedCommands`.
- The client-side cursor buffers the whole result before `--max-rows` trims it; the statement
  timeout bounds that.

## Development

`tests/run.sh` starts a throwaway Postgres (as superuser, so only sqlq's own layers stop writes)
and runs sqlq through `systemd-run --user` with an encrypted credential: everything except root,
`DynamicUser` and the TPM key. Needs nix and a systemd user session.

Plans (RDS IAM auth, tiered writes with approval): `docs/plan.md`.
