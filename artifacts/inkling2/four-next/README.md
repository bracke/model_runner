# Native Inkling four-candidate campaign

See [the report](../../../docs/inkling2-four-next.md) and
[structured evidence](../../../docs/inkling2-four-next-evidence.json).

The target is the existing pinned GSQ-RCO IQ3_S checkpoint with Q4T cache,
three loops, CPU with eight threads and no weight repacking. Full-checkpoint timings and
synthetic D=128 attention timings are separate. All measurements are one
invocation per configuration; the synthetic pair has one warmup followed by
one measured pass. No concurrent build, test suite or model job ran during
measurement. A 20 GiB process scope and 24 GiB engine/session limit were retained.

Production source, executable and profile hashes are recorded here alongside
raw logs, corpus bytes and 80 focused qualification cases. Models, executables,
object files and complete source archives remain local and are not included
in this small evidence bundle. The local frozen candidate, source archive and
patch are under `artifacts/inkling2/obj/gsq-four-next/candidate/`.

## Rebuild with the recorded profiles

```sh
mkdir -p artifacts/inkling2/obj/gsq-four-next/pgo-data
tar -xf artifacts/inkling2/four-next/profiles.tar \
  -C artifacts/inkling2/obj/gsq-four-next/pgo-data
export MODEL_RUNNER_PGO=use
export MODEL_RUNNER_PGO_UNITS=decoder
export MODEL_RUNNER_PGO_DIR="$PWD/artifacts/inkling2/obj/gsq-four-next/pgo-data"
alr exec -- gprbuild -P model_runner.gpr -j8 -p -s
(cd tests && alr exec -- gprbuild -P tests.gpr -j8 -p -s)
```

Both decoder and CPU profiles were freshly collected. Profile filenames and
checksums depend on compiler, source and build location. These use GNAT 15.2
under `/home/bent/Projekte/Ada/model_runner`; relocation does not promise a
compatible or byte-identical build. Ordinary builds can use
`MODEL_RUNNER_PGO=off`. Inference does not need profile files. The build retains
a recorded missing-count warning for an internal GCC floating helper; focused
qualification passed. Instrumented training rates are not performance evidence.

## Replay

`methods/` preserves orchestration through existing native tools. The nested
comparison uses four identical full prompt files per depth: prime, plain,
DSpark and hashed drafting. The repeated-policy run uses eight identical 4K
files with `--compare-drafts --repeat-draft-mode 3`: prime, plain, two DSpark
turns and four hashed turns. Preserve native template bytes and use `--no-bos`.
Use the recorded model/drafter, context 4608, threads 8, batch 128, int8, Q4T,
`--repack none`, a 64-token output limit, normal EOS and repeat penalty 1.
The JSON records exact commands and binary pins.

The query-tile pair uses a native synthetic Q8_0 model with D=128, not the
full IQ3_S checkpoint. Its rates must not be presented as checkpoint tok/s.
The default tile remains eight. The sixteen-query setting has validated math
and memory planning but was not selected after its slower component result.

Outputs are compared by digest and generated-token count. This establishes
native self-consistency, not new independent full-checkpoint conformance.
Existing independent numerical fixtures are included in the focused checks.
No full release qualification or repeatability estimate is claimed.
