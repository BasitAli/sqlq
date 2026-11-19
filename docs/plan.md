# sqlq: IAM auth, then governed writes

Status 2026-11-18: **phase 0 in use** (first live query on a test database 2026-11-17) (read-only, static passwords in a TPM-encrypted
`systemd-creds` file; see `README.md`). Everything below is plan.

Principle for every phase: **the identity that can write must never be reachable by the agent.**
Agents may hold read-only credentials (the DB role enforces read-only); write credentials live
only inside whatever executes an *approved* change.

## Phase 0.5 (next): sessions with shared state, via a socket service

Agents need state across calls: `SET` parameters, a consistent snapshot, BEGIN/COMMIT. Once
state persists, "one statement per call" no longer stops an escape (switch read-only off in
call 1, write in call 2), so **the service owns the transaction, never the agent.**

### Interface
```
sqlq session open <db> [--repeatable-read]   → prints session id (bound to the caller's uid)
sqlq query --session <id> "<sql>"            → runs on that session's connection
sqlq session list | close <id>
sqlq query <db> "<sql>"                      → unchanged; one-shot, on a warm pooled connection
```

### Semantics
- A session is **always inside a read-only transaction the service opened**
  (`BEGIN [ISOLATION LEVEL REPEATABLE READ] READ ONLY; SELECT 1`, the SELECT so the snapshot is
  taken). Each agent statement runs in a savepoint: success = `RELEASE`, error = `ROLLBACK TO`,
  so a typo never kills the session and `SET` behaves as expected.
- Agent `COMMIT` keeps its `SET`s and starts a new transaction (new snapshot); `ROLLBACK` reverts
  them; `BEGIN` is a warning-only no-op. **Invariant: after every call, if the connection is no
  longer in a transaction, the service re-opens a read-only one before replying.** (Verified
  2026-11-19 on Postgres 18: after `COMMIT` the connection is in autocommit, so without re-arming
  `SET default_transaction_read_only = off` + `INSERT` in later calls would write.)
- Verified refused inside the service's read-only transaction: `SET TRANSACTION READ WRITE`,
  `set_config('transaction_read_only','off',true)`, `SET LOCAL transaction_read_only = off`,
  `BEGIN/START TRANSACTION READ WRITE` ("cannot set transaction read-write mode inside a
  read-only transaction"); `SET SESSION CHARACTERISTICS ... READ WRITE` /
  `default_transaction_read_only = off` do not override an explicit `BEGIN READ ONLY`;
  `CREATE TEMP TABLE` refused.
- Still one statement per call (pipeline mode), `statement_timeout` per statement.
- Limits: idle 10 min → close (`idle_in_transaction_session_timeout` to match), max 1 h, a few
  sessions per caller. Long snapshots hold back vacuum, and on a replica can be cancelled by
  replication conflicts; RDS Proxy pins the connection for the session's life (fine).

### Architecture (replaces sudo + systemd-run)
- `sqlq.socket` on `/run/sqlq/sqlq.sock`, mode 0660, group `sqlq` (= `programs.sqlq.users`).
- `sqlq.service`: socket-activated, `DynamicUser`, `LoadCredentialEncrypted` as today; holds
  sessions + a small pool; exits when idle. `sqlq edit` restarts it after saving.
- Caller from `SO_PEERCRED` (kernel-provided uid), logged as today; sessions bound to that uid.
- `sqlq` CLI becomes a stdlib-only client: one JSON request line, one JSON reply. No sudo, so it
  also works inside Claude Code's Bash sandbox (if the socket is allowed).
- Optional later: MCP server as a second thin client (tools: list, open/close session, query);
  holds no secrets.
- Tests: extend `tests/run.sh` with the escape matrix above across calls, including
  `COMMIT` then `SET default_transaction_read_only = off` then `INSERT`.

## Phase 1: RDS IAM auth for reads (removes static passwords)

Pilot one **test** database end to end, then roll out.

1. **DB role** (migration in the owning service repo):
   ```sql
   CREATE ROLE agent_ro LOGIN;
   GRANT rds_iam TO agent_ro;
   GRANT SELECT ON ALL TABLES IN SCHEMA <schema> TO agent_ro;   -- not pg_read_all_data: PII
   ALTER DEFAULT PRIVILEGES IN SCHEMA <schema> GRANT SELECT ON TABLES TO agent_ro;
   ALTER ROLE agent_ro SET default_transaction_read_only = on;
   ALTER ROLE agent_ro SET statement_timeout = '60s';
   ```
   Role-level settings are applied server-side, so they work through RDS Proxy (connection
   `options` do not).
2. **Cluster** (Terraform): `iam_database_authentication_enabled = true`. Connect agents to the
   cluster **reader endpoint**, not the proxy: replica load only, and the proxies here use
   `auth_scheme = "SECRETS"` / `iam_auth = "DISABLED"`. Check: is the reader endpoint reachable over VPN (SGs)?
3. **IAM**: `rds-db:connect` on `arn:aws:rds-db:<region>:<acct>:dbuser:<cluster-resource-id>/agent_ro`,
   on a dedicated `agent-db-readonly` role assumable from the engineer role (revocable separately).
   Token signing is local, so CloudTrail sees nothing; audit is Postgres `log_connections`.
4. **sqlq**: per-db `iam = true` → `boto3 generate_db_auth_token` via the default credential chain
   (aws-vault), `sslmode=require`. No secret left in config, so the sudo / systemd-creds layer can
   go for IAM databases, and sqlq can move to its own repo for the team as a uv tool.

## Phase 2: governed writes, tiered by risk

Goal: agents stay autonomous; the human sees everything and gets a say **before** anything
dangerous. Agents **propose**; a broker outside the agent's reach **classifies, executes, records**.
The broker alone holds `agent_rw` credentials (locally: a second systemd credential loaded only
into broker units; later: IAM `rds-db:connect` held only by the broker's role).

### Tiers

| Tier | Example | What happens |
|---|---|---|
| read | any `SELECT` | autonomous (phase 0) |
| auto | test env, allowlisted table, has `WHERE`, rows ≤ N | runs; desktop notification + feed entry |
| approve | prod, rows > N, `DELETE`, table not allowlisted | agent gets `needs approval: <id>` and waits; human runs `sqlq approve <id>` |
| deny | `DROP`, `TRUNCATE`, `ALTER`, auth/permission tables, no `WHERE` | refused |

Classification uses `EXPLAIN (FORMAT JSON)` (statement type, target relations), never regex on SQL.
Rules live in a TOML file next to the credential (root-owned); a policy engine (Cedar/OPA) only
if this becomes a team service.

### Safety nets (apply to every write, auto or approved)
1. **Row-count guard**: proposal must state `--expect-rows N`; broker runs in a transaction and
   rolls back unless rowcount == N. Catches a wrong `WHERE` before it commits.
2. **Undo snapshot**: before running, broker saves the target rows
   (`SELECT ... FOR UPDATE` with the same `WHERE`, stored as JSON with the proposal);
   `sqlq undo <id>` restores them. Watching after the fact is only safe if it is reversible.
   Limits: `INSERT` undo = delete by returned keys; triggers/cascades are not captured, so
   tables with cascading FKs or side-effect triggers go to the approve tier.
3. **Activity feed**: append-only log (proposal, tier, decision, approver, rowcount, undo id) +
   `notify-send` per write. `application_name = sqlq:<id>` so DB logs join to the feed.
4. Every write: one statement, `statement_timeout`, `lock_timeout`, SQL hash re-checked at execute.

### Approval
- `sqlq approve <id>` / `sqlq deny <id>` in the human's terminal; needs the sudo **password**,
  which agents do not have. Shows db, SQL, plan, expected rows, reason/ticket before asking.
- Notifications only *announce* pending approvals (desktop; phone optional). They never approve.
- Not Claude Code permission rules: the agent writes the command text and can phrase around a
  pattern. The broker decides.

### Rollout: shadow mode first
1. **Shadow**: every write needs approval; the feed also records which tier the rules *would*
   have picked.
2. After a few weeks, promote to `auto` only the categories that were approved every time.
3. Revisit N and the allowlist from the feed, not from guesses.

### Interface sketch
```
sqlq write <db> "<sql>" --expect-rows N --reason "IOT-1234: ..."   # agent
  → ran (id 42, undo available) | needs approval: 42 | denied: <rule>
sqlq status <id>                                                   # agent polls
sqlq approve|deny <id>   sqlq undo <id>   sqlq feed                 # human
```

## Open questions
1. Which test database to pilot.
2. Who owns the RDS Terraform and the SSO permission sets (phases 1.2 / 1.3).
3. Schemas/tables agents may read; PII exclusions.
4. Write tiers: initial allowlisted tables and the row threshold N per env.
5. Prod writes at all in v1, or test only until shadow mode has history?
6. Team version later: approver rules (any engineer vs service owner), policy engine.
