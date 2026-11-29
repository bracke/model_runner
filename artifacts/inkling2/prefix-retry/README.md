# Selected deep-prefix and hashed-retry changes

The native IQ3_S/Q4T build retains a reconstructed deep shared boundary in the
existing fallback slot and uses a 256-token initial plain interval after a
timed loss for optional hashed drafting. Existing backoff is bounded at 1,024.
No checkpoint slot, persistent workspace or weight copy was added.

See [the report](../../../docs/inkling2-prefix-retry.md) and
[structured evidence](../../../docs/inkling2-prefix-retry-evidence.json).

This bundle retains the four valid once-per-configuration measurements,
compiler switches, source and executable manifests, new regression's expected
failure on the old implementation, 80 passing candidate checks, small prefix
inputs, method scripts and `candidate.patch` against the starting working tree.
`baseline-inference-source-sha256.json` describes the baseline engine; the test
benchmark tool also includes the new full-prompt mode. The candidate's test
suite additionally covers growing prompts. Benchmark formatting differences
have no inference semantics. `task-start-source-sha256.json` preserves the
entire pre-task source state.

The invalid mixed-mode pilot is diagnostic only. Switching from a plain edit
back to DSpark can reset the target when auxiliary context differs, so the
controlled checkpoint measurements use plain full-prompt turns instead.

Both controlled versions use PGO off. The saved profiles failed compiler
source-location checks; `baseline-build.log` retains those diagnostics.
Ordinary release builds use the existing project structure:

```sh
MODEL_RUNNER_PGO=off alr exec -- gprbuild -Pmodel_runner.gpr -j8 -p -s
(cd tests && MODEL_RUNNER_PGO=off alr exec -- gprbuild -Ptests.gpr -j8 -p -s)
(cd tests && MODEL_RUNNER_PGO=off alr exec -- gprbuild -Ptests.gpr no_adapter_probe.adb -j8 -p)
```

Model weights and binaries are excluded from Git. Frozen executables and the
complete candidate source archive remain locally under
`artifacts/inkling2/obj/gsq-prefix-retry/`. The 4K policy inputs reuse the
preceding officially rendered corpus; their exact paths appear in raw commands.
The original selected profiled configuration is preserved in
`previous-selected-evidence.json` and its referenced recovery bundle.
