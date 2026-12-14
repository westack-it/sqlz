# Compatibility policy

## Toolchain and engines

sqlz 0.1 guarantees exactly Zig 0.17.0. Other Zig releases may work but are not a
compatibility promise. Supported database profiles are SQLite 3.45–3.53 and
PostgreSQL 15–18. Defaults are SQLite 3.53 and PostgreSQL 15 compatibility.

Hosted live conformance runs the PostgreSQL adapter against each supported major.
The local Compose gate uses PostgreSQL 18. TLS-enabled pg.zig builds are compile
checked; live TLS remains a separate evidence requirement and is not yet a 0.1
runtime compatibility claim.

Runtime handles — connections, pools, transactions, and streaming cursors — and
the host pipeline accept any `std.Io` implementation the application supplies;
sqlz depends on the interface, not on a runtime. The test
suite runs against `std.Io.Threaded` throughout, and `zig build test-zio` and
`zig build test-zio-host` repeat runtime and host coverage against
[zio](https://github.com/lalinsky/zio) to keep a third-party implementation
honest. `std.Io.Evented` is not claimed for 0.17.0: on macOS it resolves to
`std.Io.Dispatch`, whose `init` does not compile in that release.

Profiles govern accepted syntax and offline catalogs. Runtime version checks reject
older engines and, by default, versions newer than the tested range. The explicit
`allow_untested_version` setting permits only the newer case with a warning/event.
For PostgreSQL, the selected profile is the minimum accepted major; any tested
major from that profile through 18 is valid. Direct and pooled connections expose
the detected `server_version_num` and enforce the same policy.

## APIs and persisted data

Public Zig APIs follow Semantic Versioning. During 0.x, a minor release may change
source APIs with release notes, while patch releases remain compatible. Persisted
configuration, migration manifests, the migration ledger, schema snapshot headers,
generated query metadata consumed across build steps, CLI JSON, and database state
all carry independent format versions.

Persisted formats written by an earlier 0.x release remain readable by later 0.x
releases through explicit format upgrades. Forward-incompatible newer formats are
rejected, never guessed. Generated Zig is an implementation artifact and need not
be source-compatible or committed.

The `migrations/history.ziggy` ledger and the schema snapshot header are persisted
formats with their own format versions. Snapshot bodies are generated output: a
later release may change canonical printing only with a snapshot format bump, and
`schema write` regenerates them. Ledger order of revisions merged into a default
branch is immutable. In 0.2, IDs pruned behind a baseline stay in the ledger as
tombstones and remain reserved; reusing or deleting them without an explicit
format-aware compaction operation is a compatibility violation.

Driver and Ziggy revisions are pinned. Updating a pin requires the relevant
conformance, format, runtime, and generated-binding fixtures. Dropping a database
or platform version requires release notes and ordinarily a minor release.

## Platforms

0.1 runs the complete runtime test suite on x86_64 Linux and arm64 macOS. Windows
is compile-check-only and is not a runtime support promise.
