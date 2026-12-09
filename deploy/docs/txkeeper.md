# Live customers' backup (txkeeper)

When real customers move real money on a development server, their records
must outlive the server's resets, wipes and the server itself. The accounts
an operator marks as live in the back office (KulOffice's `live_accounts`)
are copied, every minute, into a database of their own, append-only, and
that database is copied off the server every night, encrypted.

| Service | What it does |
|---|---|
| `txkeeper-db` | Its own Postgres 17, on the external volume `TXKEEPER_VOLUME` (default `kulpay-txkeeper-data`). No port |
| `txkeeper-setup` | One-shot, at every start: the store's table, trigger and writer role; the read-only role on kuloffice's and the Gateway's databases |
| `txkeeper` | `kuloffice-txkeeper run`, a second binary in the KulOffice image: a cycle every minute, `/healthz`, one JSON log line per cycle |
| `txkeeper-offsite` | Nightly `pg_dump`, encrypted with `age`, kept in `TXKEEPER_BACKUP_DIR` on the host and sent by `scp` to `TXKEEPER_OFFSITE_TARGET` |

All four are in the compose profile `txkeeper`.

## What is copied

For every account in `live_accounts` with `unmarked_at` empty, the rows of
KulOffice's database that belong to it (`internal/txkeeper/spec.go` in the
kuloffice repository is the exact list and conditions):

- who: the `live_accounts` rows themselves (every row, so marks and unmarks
  are kept), the account, its products;
- transactions it owns or takes part in, their participants, effects,
  effect requirements and compensations; its instruction operations; holds;
- money in: top-ups, incoming transfers (bank cash deposits), funded
  transfers, agent cash-ins;
- transfers: claim sends, transfer returns, business transfers, scheduled
  payments and their occurrences;
- payments received: collection accounts, their entries, movements, ledger,
  allocations, holds, disputes, pending refunds and clearing orders; sales,
  page charges, merchant refunds and refund lines; scanned payments; payment
  acceptance records; checkout authorizations, effects and refunds;
  collecting settlements;
- bills and invoices: Gateway bills, their payments and refunds; native
  bills and their payments;
- purchases: supply orders, supply checkout orders, business supply orders;
- fees: assessments, collections, service invoices and their lines, external
  evidence, Gateway fee instructions, product fee assessments, rebates;
- the platform ledger's journals and lines of those transactions;
- budgets, vaquinhas and Orientu requests, contributions, commitments,
  releases and payouts that touch the account.

From the Gateway's database (same Postgres, read-only too), the records those
rows point at: `payment_payments`, `payment_refunds`,
`payment_incoming_transfers`, `bill_invoices`, `bill_payments`,
`bill_payment_refunds`. BLNK's ledger is not copied (its balances are rebuilt
from the transactions).

Each source row is stored as a version in `row_versions`: source database,
table, the row's primary key (`a|b` when it has two columns), a SHA-256 of
its content, the full row as JSONB, its `updated_at` and when it was copied.
The same content is never stored twice in a row; a changed row adds a
version. `latest_versions` is each row as it is now.

An account is copied while it is marked. Unmarking stops new copies and
removes nothing. Marking it again copies its whole history at the next cycle.

## How a cycle reads

- Every minute: the rows changed since the newest change already stored for
  that table, less 10 minutes of overlap (repeats are dropped by their hash).
  Tables without `updated_at` are read whole (they are small per account).
- An account marked since the last cycle: its rows of any age, at once.
- Every hour (`TXKEEPER_FULL_EVERY`), and at every start: everything of every
  live account, to catch what the cursor missed.
- Nothing is kept in memory that a restart needs: the cursor is the stored
  data itself. One keeper at a time (a lock in its database).
- A table KulOffice does not have (yet) is skipped and named in the log; a
  table that fails is named, the others are copied. A KulOffice release that
  adds a column gives every copied row of that table one new version.

## Why it survives

**Append-only, enforced by its database.** The keeper writes as
`txkeeper_writer`, which has `INSERT` and `SELECT` on `row_versions` and
nothing else (no `UPDATE`, `DELETE`, `TRUNCATE`, no sequence reset, not the
table's owner, so it cannot drop or alter it or switch off its triggers).
Triggers refuse `UPDATE`, `DELETE` and `TRUNCATE` to every role, the owner
included. Only the keeper database's superuser (`TXKEEPER_DB_ROOT_PASSWORD`)
could drop the trigger or the table; the nightly encrypted copy off the server
covers that and the loss of the server.

**Read-only on the source.** It reads as `txkeeper_reader`: `CONNECT`, `USAGE`
and `SELECT` only, sessions read-only by default and per connection. It
cannot change KulOffice or the Gateway.

**No reset or wipe path reaches it:**

| Path | What happens to the copy |
|---|---|
| `make clean` (`down -v`) | The volume is external: `down -v` never removes it. The keeper's containers stop; `make start` brings them back |
| `make stop` / `make start` / `make update` | Stopped and started with the stack once the volume exists |
| A kuloffice, Keycloak or Gateway reset (a new patch or minor tag) | `bin/kulpay` drops and remakes `kuloffice`/`gateway` inside the shared `db`; the keeper's database is another container and volume. The reader's grants are given again right after the database is remade |
| `make restore DB=…`, a rollback across a reset | Same: the shared database is replaced, the reader's grants given again |
| `make reset-blnk` | Removes only BLNK's database and its Redis/Typesense volumes |
| The root `make clean` (the laptop stack) | Another compose project; never on the server |
| `docker system prune` (runners) | Inside the runners' own Docker; and prune never removes volumes without `--volumes` |
| The server lost | The nightly encrypted copies at `TXKEEPER_OFFSITE_TARGET` |

The only ways to lose it on the server are removing the docker volume by
hand, or deleting `TXKEEPER_BACKUP_DIR`. Neither is in any script.

## Starting it

On the server, after a KulOffice release whose image has
`kuloffice-txkeeper` (built from the kuloffice commit that added it):

```bash
cd ~/kuloffice-demo/deploy
# in .env: TXKEEPER_AGE_RECIPIENT, TXKEEPER_OFFSITE_TARGET, TXKEEPER_OFFSITE_SSH_KEY (see below)
make txkeeper-start      # passwords into .env if empty, the volume, the backup directory, the services
make txkeeper-status     # last cycle, versions per table, local copies
make txkeeper-backup     # one off-server copy now, to check the target
make txkeeper-logs       # follow it
```

`make txkeeper-start` again after a KulOffice release moves the keeper to the
new image (or set `TXKEEPER_TAG` to pin one).

## The off-server copy

1. On a machine you trust (never the server), make an age key pair:
   `age-keygen -o txkeeper-offsite.key`. Keep that file offline, in two
   places. Its public half (`age1…`) goes in `TXKEEPER_AGE_RECIPIENT`
   (several, space-separated, if more than one person may restore).
2. On the off-site machine, a user that may only write to one directory.
   On the server, an ssh key pair for it (`ssh-keygen -t ed25519 -f
   /etc/kulpay/txkeeper_offsite -N ''`, mode 600), the public half in that
   user's `authorized_keys`. `TXKEEPER_OFFSITE_SSH_KEY` is the private key's
   path on the server; `TXKEEPER_OFFSITE_TARGET` is `user@host:/directory`;
   `TXKEEPER_OFFSITE_PORT` its ssh port. The first connection records the
   host key in `TXKEEPER_BACKUP_DIR/.known_hosts`.
3. `make txkeeper-start`, then `make txkeeper-backup` and check the file
   arrived.

Every night at `TXKEEPER_BACKUP_AT` (UTC): `txkeeper-YYYYMMDD-HHMMSS.dump.age`
and its `.sha256`; the last `TXKEEPER_BACKUP_KEEP` stay in
`TXKEEPER_BACKUP_DIR` (default `/srv/kulpay/txkeeper-backups`, mode 700); the
off-site copies are never pruned from the server. Without a public key the
dump stays unencrypted on the server and is never sent; without a target it
stays on the server. Both are logged as errors every night
(`make txkeeper-logs`). The service installs `age` and `openssh-client` from
Alpine's mirror when it needs them.

## Restoring

Anywhere with Docker (a laptop is fine) and the age private key:

```bash
# 1. decrypt and check
sha256sum -c txkeeper-20261210-023000.dump.age.sha256
age -d -i txkeeper-offsite.key -o txkeeper.dump txkeeper-20261210-023000.dump.age

# 2. a throwaway Postgres 17 with it
docker run -d --name txkeeper-restore -e POSTGRES_PASSWORD=restore postgres:17-alpine
docker cp txkeeper.dump txkeeper-restore:/tmp/
docker exec txkeeper-restore createdb -U postgres txkeeper
docker exec txkeeper-restore pg_restore -U postgres -d txkeeper --no-owner /tmp/txkeeper.dump
docker exec -it txkeeper-restore psql -U postgres txkeeper
```

On the server the live copy is reachable directly:
`docker compose --env-file .env exec txkeeper-db psql -U postgres txkeeper`.

Then, in `psql`:

```sql
-- what is there
SELECT source_db, source_table, count(DISTINCT source_id) AS source_rows, count(*) AS versions
FROM row_versions GROUP BY 1, 2 ORDER BY 1, 2;

-- one account's transactions as they are now, and every change they went through
SELECT row_data FROM latest_versions
WHERE source_table = 'transactions' AND row_data->>'owner_account_id' = 'acc_…';
SELECT copied_at, row_data->>'status' FROM row_versions
WHERE source_table = 'transactions' AND source_id = '…' ORDER BY id;

-- a table out as CSV, one JSON row per line
\copy (SELECT row_data FROM latest_versions WHERE source_db = 'kuloffice' AND source_table = 'transactions') TO 'transactions.csv' CSV
```

To put rows back into a KulOffice database whose table has the same columns,
`jsonb_populate_record` turns a version into a row of that table (run as
`kuloffice`, with the keeper's rows loaded into a scratch table there first,
or through `dblink`):

```sql
INSERT INTO transactions
SELECT (jsonb_populate_record(NULL::transactions, row_data)).*
FROM txkeeper_rows WHERE source_table = 'transactions'
ON CONFLICT (id) DO NOTHING;
```

Restore into a scratch database first and compare; a restore into a running
KulOffice is a money operation and follows `docs/financeiro` there.

## Settings

All in `.env` (`.env.example`, section "live customers' backup"):
`TXKEEPER_DB_ROOT_PASSWORD`, `TXKEEPER_WRITER_PASSWORD`,
`TXKEEPER_READER_PASSWORD` (generated, hex), `TXKEEPER_TAG`,
`TXKEEPER_VOLUME`, `TXKEEPER_INTERVAL`, `TXKEEPER_FULL_EVERY`,
`TXKEEPER_AGE_RECIPIENT`, `TXKEEPER_OFFSITE_TARGET`, `TXKEEPER_OFFSITE_PORT`,
`TXKEEPER_OFFSITE_SSH_KEY`, `TXKEEPER_BACKUP_DIR`, `TXKEEPER_BACKUP_AT`,
`TXKEEPER_BACKUP_KEEP`.
