# Read completion and database-scoped lifecycle identities

Phase 12 A16's real AQ/Improve handoff exposed completed read transactions that remained active in
MVCC state. A subsequent plan save could observe an older identity-counter row and report a duplicate
primary key. Read-only commit now removes its own lifecycle entry without changing other transactions.

A separate real-process regression created two database files with overlapping persisted transaction
numbers. Holding reader 3 in one database made the other database's row deleted by historical writer 3
reappear. Lifecycle keys now include the owning handle namespace. WAL recovery, row visibility,
full-text visibility and vacuum use that namespace. Closing a handle clears only its namespace under
the exclusive close lock. Equal per-database commit versions retain distinct reclamation entries.
The on-disk database format is unchanged.

The first release-check attempt passed all 264 tests and then failed because the isolated inspector
crate had no resolved dependency workspace. After resolving the inspector and all seven examples, the
complete `tools/bin/check_all --proof-strict` gate passed: 264/264 tests, inspector checks, examples,
GNATdoc generation and all 13 SPARK projects. The overlapping-ID regression covers both clean
checkpoint and WAL recovery. Reader completion, exact repeated commit, an active writer in another
handle and equal-version reclamation are covered independently.

Evidence is retained in `obj/phase12-a16-release-20261213/`, including failed reproductions, both release
checker logs, proof reports and validated production-input hashes. The real isolated model repair,
candidate measurements and preliminary acceptance remain separate evidence: this dependency correction
does not complete A16 or qualify a production operating window.
