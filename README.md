# Encrypted Offsite Backup Pipeline

A weekly backup job that encrypts locally, then syncs ciphertext to AWS S3 — the storage
provider never receives plaintext and never holds a decryption key.

The original script was **AI-generated and lightly adapted** — which is how a fast-growing share
of infrastructure code now gets written. It ran weekly, in production, for months, and appeared
to work.

Then I audited it line by line and found **two defects that could each have silently destroyed
the data it existed to protect.** Both were invisible in the logs. Both only triggered when
something else failed first.

That audit is the reason this repository exists. Generating plausible-looking ops code is no
longer the hard part. Reviewing it before it costs you something is.

- **[The audit →](docs/audit-2026-07.md)** — findings, severity, and what each one would have
  cost
- **[Restore drill runbook →](docs/runbooks/restore-drill.md)** — because a backup you have not
  restored is not a backup

---

## Design

```
  Application host                Storage host                      AWS S3
  ────────────────                ────────────                      ──────
  PostgreSQL  ──── ssh ────▶  pg_dumpall (staged,
   (container)                    validated)
                                      │
  Bulk media  ─────────────▶   local array  ──── rclone crypt ────▶  ciphertext
                                      │        (encrypt on host)      │
  Service configs ─────────▶          │                               ├── media/     DEEP_ARCHIVE
                                      │                               ├── database/  STANDARD_IA
                                      └───────────────────────────────┴── configs/   STANDARD
```

Encryption happens on the storage host via an rclone `crypt` remote layered over the S3 remote.
Object contents *and* filenames are encrypted before anything leaves the network. This is
client-side encryption, not SSE — a compromise of the storage account yields ciphertext.

**Storage classes are chosen by recovery objective, not by size.** Bulk media goes to Deep
Archive, where a 12-hour retrieval is acceptable for a total-loss scenario. Database dumps go to
Standard-IA, because a restore that begins with a 12-hour wait is not a restore. Getting this
backwards was one of the audit findings.

## What's here

| Path | What it is |
|---|---|
| `aws_backup.sh` | The hardened job. Runs weekly from cron. |
| `aws_backup.env.example` | Optional overrides — copy to `/etc/aws_backup.env`, `chmod 600`. |
| `docs/audit-2026-07.md` | The audit. Findings, severity, fixes, verification output. |
| `docs/runbooks/restore-drill.md` | Quarterly restore verification with a results table. |
| `iam/backup-least-privilege-policy.json` | Scoped S3 policy for the backup principal. |
| `iam/bucket-lifecycle.json` | Versioning and lifecycle config, with the reasoning inline. |

## The two defects, briefly

**A failed dump destroyed the good dump.** The database dump was written straight to its final
path. Shell redirection truncates the target *before* the command runs, so any failure — host
down, container stopped, network blip — left a 0-byte file. With no `set -e`, the script
continued and synced that file over the only offsite copy. A transient network error could
silently replace a valid backup with nothing.

Now the dump is staged to a temp file and validated four ways (non-empty, correct header,
absolute size floor, and ≥60% of the previous dump) before it is allowed to replace anything.

**Deletions propagated offsite.** `rclone sync --delete-during` makes the destination match the
source, so anything deleted locally was deleted from S3 on the next run. Ransomware, a bad
`rm -rf`, or a mount that came up empty would have replicated within one cycle. Fixed with S3
Object Versioning rather than a script change — see the lifecycle config for why the two obvious
alternatives don't work.

## Verification

The fixes were confirmed by inducing the failure, not by reading the code. Pointing the dump
target at an unreachable address produces:

```
[Sat Jul 25 21:23:52 UTC 2026] === Starting encrypted offsite backup ===
[Sat Jul 25 21:23:52 UTC 2026] Dumping database...
[Sat Jul 25 21:24:07 UTC 2026] ERROR: pg_dumpall failed — previous dump left intact, nothing overwritten
```

with both prior dumps intact on disk and no sync attempted. Under the original script, that same
run would have pushed an empty file offsite. Full output in the audit.

`shellcheck` clean. Pruning and size-regression logic unit-tested.

## Known limitations

Stated because a backup writeup claiming full coverage should not be trusted:

- **Hypervisor VM snapshots do not leave the premises.** Excluded on size and cost. The storage
  host is both the backup server and the backup target, so losing it loses every VM snapshot.
  A documented tradeoff, not a solved problem.
- **Encryption key custody is an operational control, not a technical one.** The crypt password
  is obscured rather than encrypted on disk, so root on the storage host can recover it — and
  losing that host without an off-box copy makes the entire archive permanently undecryptable.
  Mitigated by keeping the key in a password manager with an offline copy. This is the kind of
  circular dependency that only becomes visible during a real recovery, which is why it's here
  and not omitted.
- **Deep Archive bills a 180-day minimum per object**, including noncurrent versions. Lifecycle
  expiry shorter than 180 days saves nothing and discards recoverable copies already paid for.

## Setup

```bash
sudo cp aws_backup.sh /usr/local/bin/aws_backup.sh
sudo chmod 750 /usr/local/bin/aws_backup.sh
sudo cp aws_backup.env.example /etc/aws_backup.env
sudo chmod 600 /etc/aws_backup.env   # edit it

# rclone: create the s3 remote, then a crypt remote layered over it
rclone config      # s3-raw  (type: s3)
rclone config      # s3-crypt (type: crypt, remote: s3-raw:bucket)

# Enable bucket versioning BEFORE the first run
aws s3api put-bucket-versioning --bucket YOUR-BUCKET \
  --versioning-configuration Status=Enabled
aws s3api put-bucket-lifecycle-configuration --bucket YOUR-BUCKET \
  --lifecycle-configuration file://iam/bucket-lifecycle.json

# Schedule
0 3 * * 0 /usr/local/bin/aws_backup.sh
```

Run it by hand once and read the log before trusting cron. Then run the restore drill.

## License

MIT — see [LICENSE](LICENSE).
