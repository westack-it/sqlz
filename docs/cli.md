# Build-integrated CLI

The single command surface is `zig build sqlz -- <command>`. There are no separate
`sqlz-check` or `sqlz-migrate` top-level steps.

## Commands

```text
zig build sqlz -- init
zig build sqlz -- check [--project NAME] [--format human|json]
zig build sqlz -- status [--project NAME] --backend NAME
zig build sqlz -- migrate upgrade TARGET [connection options]
zig build sqlz -- revision create [--message TEXT]
zig build sqlz -- schema write [--project NAME]
zig build sqlz -- bootstrap postgres --from-sqlite PATH [--postgres-url URL]
    [--project NAME] [--wipe-postgres --yes]
zig build sqlz -- state init|stamp|repair|rebind
zig build sqlz -- journal show|prune
```

The build installs/runs one host tool and registers all projects with it. `--project`
is inferred only when exactly one registration is applicable.

The internal build-cache generator accepts `--format human|json` under the same
diagnostic transport. Build integration uses human mode by default; tooling that
invokes it directly may request newline-delimited JSON diagnostics.

## Output contract

Human output is concise and source-oriented. `--format json` writes only a
versioned stream of JSON records to stdout; progress and human diagnostics go to
stderr. Records contain `format_version`, kind, stable code, project, backend, and
command-specific payload. Exit status is zero only when the requested operation
completed and all requested checks passed.

## Safety

Read-only commands never prompt. Destructive or history-asserting operations—such
as stamp, repair, rebind, and journal prune—prompt on an interactive
terminal. Non-interactive use must pass `--yes`; otherwise the command fails before
opening a mutation transaction. Secrets are accepted through driver-appropriate
environment/config channels and are redacted from output.

`bootstrap postgres` is the first implemented operational command. It requires
both backend dependencies, a registered project with SQLite and PostgreSQL
profiles, and a dedicated single-entry PostgreSQL `search_path` other than
`public`. The destination URL comes from `--postgres-url` or `DATABASE_URL`.
Without `--wipe-postgres`, an existing managed destination is rejected. The
initial implementation requires `--yes` with `--wipe-postgres`; interactive
confirmation, JSON output, migration-state recording, and nontransactional
migration support remain pending.

`migrate upgrade` accepts `head`, a full or unambiguous revision ID prefix, or
`+N`. There is no downgrade command; a wrong applied revision is corrected by a new
forward revision or a backup restore.

`revision create` (deferred) writes a new revision directory and appends its ID to
the end of `migrations/history.ziggy`. Until it exists, authors do both by hand.

`schema write` replays the ledger offline and rewrites
`migrations/schema.<backend>.sql` for every checked backend. It is the only command
that writes snapshots; `check` and code generation only compare them. It needs no
database connection and does not prompt.

`status` and plans report the database's ledger position. A database whose applied
revisions are not a ledger prefix is reported with its first diverging position.
0.2 baselines add bootstrap reporting: a baseline-bootstrapped database reports the
baseline ID and its `through` position.

Migration lock acquisition defaults to 30 seconds and is configurable. Timeout is
a structured failure and never falls back to running unlocked.
