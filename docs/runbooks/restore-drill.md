# Runbook: restore drill

**A backup you have not restored is not a backup.** This drill proves the offsite copy is
usable and produces the only number that matters — how long recovery actually takes.

Run it quarterly, and after any change to the backup script, storage class, or encryption
config. Record the result at the bottom.

Estimated time: 30–45 minutes, most of it waiting on transfers.

---

## Scope

This drill restores the **database dump** from `STANDARD_IA`. It does not restore bulk media
from `DEEP_ARCHIVE` — that retrieval is measured in hours and costs real money per drill. Test
the media path once at initial setup with a single small object, then rely on the database drill
for routine verification.

Do this on a **throwaway host or container**. Never restore into production to "check."

---

## 0. Pre-flight

```bash
# Confirm the crypt remote resolves and you can see the dumps.
sudo rclone listremotes --long
sudo rclone ls s3-crypt:database
```

Expected: one or more `db_dump_<timestamp>.sql` entries with plausible byte counts.

> If `rclone ls` shows **readable filenames on the raw remote**, encryption is not in the path
> you think it is. Filename obfuscation is on by default for crypt remotes. Stop and
> investigate before continuing.

## 1. Pull the most recent dump

```bash
WORK=$(mktemp -d)
LATEST=$(sudo rclone lsf s3-crypt:database | grep '^db_dump_' | sort | tail -1)
echo "Restoring: $LATEST"

time sudo rclone copy "s3-crypt:database/$LATEST" "$WORK/"
ls -lh "$WORK/$LATEST"
```

**Record the transfer time.** This is the first half of your recovery objective.

## 2. Verify the dump before trusting it

```bash
head -5 "$WORK/$LATEST"
grep -c "PostgreSQL database cluster dump" "$WORK/$LATEST"

# Carriage returns indicate a dump captured through a TTY — it may restore badly.
# Expected: 0
grep -c $'\r' "$WORK/$LATEST" || true
```

A healthy `pg_dumpall` opens with `--` comment lines and contains the cluster dump header. Any
CR characters mean the capture path has regressed to using `docker exec -t`.

## 3. Restore into a throwaway Postgres

```bash
docker run -d --name restore-test \
  -e POSTGRES_PASSWORD=throwaway \
  -p 55432:5432 \
  postgres:16

sleep 10

time docker exec -i restore-test psql -U postgres < "$WORK/$LATEST"
```

**Record the restore time.** Transfer time plus restore time is your real RTO for the database.

Errors scrolling past are not automatically fatal — `pg_dumpall -c` emits `DROP` statements for
objects that don't exist yet on a fresh cluster. What matters is that it completes and the data
is present.

## 4. Prove the data is actually there

```bash
docker exec -i restore-test psql -U postgres -c "\l"
docker exec -i restore-test psql -U postgres -d <APP_DB> -c "\dt" | head -20

# Spot-check a table you know should have rows.
docker exec -i restore-test psql -U postgres -d <APP_DB> \
  -c "SELECT count(*) FROM <KNOWN_TABLE>;"
```

Row counts in the expected order of magnitude means the restore is real. A schema that restored
with zero rows everywhere is a failed drill, not a successful one — check for it explicitly,
because it looks like success in the logs.

## 5. Tear down

```bash
docker rm -f restore-test
shred -u "$WORK/$LATEST" 2>/dev/null || rm -f "$WORK/$LATEST"
rmdir "$WORK"
```

The dump contains production data. Do not leave it on a scratch host.

---

## Recording results

| Date | Dump timestamp | Size | Transfer | Restore | Total RTO | Result | Notes |
|---|---|---|---|---|---|---|---|
| | | | | | | | |

Log failures here too. A drill that fails and gets fixed is worth more than one that passed —
it is the only evidence the process works.

---

## If the drill fails

**Cannot list the remote** — crypt config or credentials problem. If the config is gone and
there is no off-box copy of the crypt password, the archive is unrecoverable. This is the
scenario that makes key custody non-negotiable.

**Downloads but won't decrypt** — wrong crypt password, or the object was written through a
different remote than the one you are reading with.

**Restores with errors and no data** — likely a truncated or partial dump. Check the size
against the expected baseline, then check whether the validation thresholds in the backup script
were ever tripped and silently overridden.

**Restore succeeds but data is stale** — the backup job has been failing and nobody was told.
Check whether failure alerting is actually configured, not merely present in the script.
