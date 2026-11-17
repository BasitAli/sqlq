#!/usr/bin/env bash
# End-to-end check: throwaway Postgres (superuser, so ONLY sqlq's own layers stop writes),
# config loaded as an encrypted credential through `systemd-run --user`, like production
# minus root/DynamicUser/TPM. Run: tests/run.sh   (needs nix and a systemd user session)
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
[ -n "${IN_NIX_SHELL-}" ] || exec nix-shell "$here/shell.nix" --run "$0"

work=$(mktemp -d)
pg_ctl -D "$work/pg" stop -m immediate >/dev/null 2>&1 || true
trap 'pg_ctl -D "$work/pg" stop -m immediate >/dev/null 2>&1; rm -rf "$work"' EXIT
port=55432
echo hunter2secret > "$work/pw"
initdb -D "$work/pg" -U su --auth=scram-sha-256 --pwfile="$work/pw" >/dev/null
pg_ctl -D "$work/pg" -o "-p $port -k /tmp -c listen_addresses=127.0.0.1" -l "$work/pg.log" start >/dev/null
export PGPASSWORD=hunter2secret
psql -h 127.0.0.1 -p $port -U su postgres -qc "create table t(id int); insert into t values (1),(2),(3);"
unset PGPASSWORD

cat > "$work/db.toml" <<EOF
[local]
description = "throwaway"
host = "127.0.0.1"
port = $port
dbname = "postgres"
user = "su"
password = "hunter2secret"
EOF
systemd-creds --user encrypt --name=sqlq "$work/db.toml" "$work/db.cred" 2>/dev/null
rm "$work/db.toml"
! grep -q hunter2 "$work/db.cred" || { echo "FAIL: plaintext in credential"; exit 1; }

py=$(command -v python3)
sqlq() { systemd-run --user --quiet --pipe --wait --collect \
  -p LoadCredentialEncrypted=sqlq:"$work/db.cred" "$py" -I "$here/../sqlq.py" "$@" 2>&1; }

fails=0
check() { # check <description> <expected substring> <sqlq args...>
  local desc=$1 want=$2; shift 2
  local got; got=$(sqlq "$@") || true
  if [[ $got == *"$want"* ]]; then echo "ok   $desc"; else echo "FAIL $desc: got: $got"; fails=$((fails + 1)); fi
}

check "list hides password"        "su@127.0.0.1:$port/postgres"                     list
check "select works"                $'id\n2\n3'                                      query local "select * from t where id > 1 order by id"
check "json + percent literal"      '"pct": "50%"'                                   query local "select '50%' as pct" --json
check "insert refused"              "read-only transaction"                          query local "insert into t values (9)"
check "ddl refused"                 "read-only transaction"                          query local "create table x(a int)"
check "commit escape refused"       "cannot insert multiple commands"                query local "commit; insert into t values (9)"
check "read-write escape refused"   "cannot insert multiple commands"                query local "set transaction read write; insert into t values (9)"
check "timeout applied"             "1min"                                           query local "show statement_timeout"
check "explain works"               "Seq Scan on t"                                  query local "explain select * from t"
check "row cap"                     "truncated at 2 rows"                            query local "select generate_series(1,5)" --max-rows 2
check "unit options not injectable" "unrecognized arguments: --property=User=root"  --property=User=root list
marker="sqlq-log-check-$RANDOM"
code=0; sqlq query local "select '$marker'" >/dev/null || code=$?
[ $code -eq 0 ] && echo "ok   success exits 0" || { echo "FAIL success exited $code"; fails=$((fails + 1)); }
code=0; sqlq query local "insert into t values (9)" >/dev/null || code=$?
[ $code -eq 1 ] && echo "ok   refused write exits 1" || { echo "FAIL refused write exited $code"; fails=$((fails + 1)); }
for _ in 1 2 3 4 5; do journalctl -t sqlq --since "-5min" --no-pager 2>/dev/null | grep -q "db=local rows=1 .*$marker" && break; sleep 1; done
journalctl -t sqlq --since "-5min" --no-pager 2>/dev/null | grep -q "db=local rows=1 .*$marker" \
  && echo "ok   query logged to journal" || { echo "FAIL no journal line for $marker"; fails=$((fails + 1)); }
journalctl -t sqlq --since "-5min" --no-pager 2>/dev/null | grep -q "hunter2" \
  && { echo "FAIL password in journal"; fails=$((fails + 1)); } || echo "ok   no password in journal"
check "edit is not for the unit"    "run \`sqlq edit\` from your own terminal"       edit

export PGPASSWORD=hunter2secret
rows=$(psql -h 127.0.0.1 -p $port -U su postgres -Atc "select count(*) from t")
[ "$rows" = 3 ] && echo "ok   table unchanged" || { echo "FAIL table has $rows rows"; fails=$((fails + 1)); }
[ $fails -eq 0 ] && echo "all passed" || { echo "$fails failed"; exit 1; }
