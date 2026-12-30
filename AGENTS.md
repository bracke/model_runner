# Phase 12 disk usage

Run Phase 12 scratch builds, coverage, benchmarks and evidence staging from
the repository root through `tools/phase12/bin/phase12_run COMMAND [ARG ...]`.
For the initial build, follow `tools/phase12/README.md`. This Linux
launcher uses bubblewrap and flock. It starts in a private 6 GiB /tmp that
disappears on exit, including failed runs. The checkout is read-only and
available as `$PHASE12_SOURCE`. Stage only the inputs needed for one step.
For example, to work from committed sources, run

    tools/phase12/bin/phase12_run sh -ec 'git -C "$PHASE12_SOURCE" archive HEAD > src.tar && tar xf src.tar && rm src.tar && ls'

Include relevant uncommitted changes explicitly when testing them. Keep
dependent commands together inside one invocation. Return small summaries
on stdout. Avoid unbounded output redirection, duplicate build archives,
per-attempt checkouts and coverage dumps in persistent storage.

If isolation is unavailable or a step exceeds the limit, split the work or
report the blocker. Do not retry with unrestricted host scratch space.
Device tests that need a normal host session require separate planning.
