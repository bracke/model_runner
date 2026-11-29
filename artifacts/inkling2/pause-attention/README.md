# Rejected DSpark and Q4T value-tile experiments

Both candidates were rejected. Production source and the previous profiled
executables were restored byte-for-byte. See
[the report](../../../docs/inkling2-pause-attention.md) and
[structured evidence](../../../docs/inkling2-pause-attention-evidence.json).

The bundle retains baseline/candidate source manifests, compiled switches,
raw once-per-configuration timing logs, the 80-case candidate qualification,
restored executable hashes, synthetic-fixture provenance and measurement
scripts. `rejected-candidate.patch` describes the frozen measured candidate
against the preceding working source represented by `baseline-source-sha256.json`.
It is experimental evidence and is not applied to current production source.

Model weights and executables are excluded from Git. Full local source archives
and frozen executables remain in `artifacts/inkling2/obj/gsq-pause-attention/`.
The synthetic operator checkpoint was derived from the earlier D=128 test model
by changing only its context-length metadata; it is not the IQ3_S checkpoint.

Controlled measurements used release builds with PGO off for both sources.
Current production continues to use the previously selected build documented in
`artifacts/inkling2/four-next/`. These controlled trial rates must not be treated
as new measurements of those restored profiled executables.
