from pathlib import Path
import json,hashlib,shutil
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/dspark-current-confirm';d=r/'artifacts/inkling2/dspark-current-confirm';d.mkdir(exist_ok=True)
read=lambda p:json.loads(p.read_text());h=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n')
v=read(o/'evidence.json');assert v['status']=='complete'and v['measurement_valid']and v['output_matches_baseline'];b=v['baseline']
assert all(h(r/p)==x for p,x in read(o/'source-sha256.json').items())
assert all(h(r/p)==x for p,x in read(o/'binary-sha256.json').items())
for name in ['cpu.time','cpu.stdout','cpu.stderr','evidence.json','source-sha256.json','binary-sha256.json','previous-selection.json','prompt-2048.txt','initial-strict-check.json']:shutil.copy2(o/name,d/name)
for suffix in ['confirm','publish']:shutil.copy2(Path('/tmp/inkling-dspark-current-'+suffix+'.py'),d/(suffix+'.py'))
shutil.copy2(r/'artifacts/inkling2/dspark-current-confirm-driver.log',d/'driver.log')
v['limitations']=['One measured current-build pass after the benchmark warmup, compared with a saved earlier result; not a new paired estimate or confidence interval.','Synthetic repeated-text prompt: all 434 current proposals and all 448 historical proposals were accepted. This is not a representative /work task throughput figure.','Current source, compiler configuration and native defaults differ from the historical build; the measurement evaluates the current build as a whole.','Scope memory can omit already-shared mapped weights; process RSS is recorded separately.']
save(d/'evidence.json',v);save(r/'docs/inkling2-dspark-current-evidence.json',v)
report=f'''# Current build on the earlier DSpark benchmark

The current native build measured **{v['decode_tok_s']:.2f} tok/s decode**, compared
with **{b['decode_tok_s']:.2f} tok/s** in the saved earlier baseline, using the same
2048-token prompt, 512 generated tokens and seven DSpark proposals.

| Measurement | Saved baseline | Current build |
|---|---:|---:|
| Prefill tok/s | {b['prefill_tok_s']:.2f} | {v['prefill_tok_s']:.2f} |
| Decode tok/s | {b['decode_tok_s']:.2f} | {v['decode_tok_s']:.2f} |
| Proposed / accepted tokens | {b['proposed']} / {b['accepted']} | {v['proposed']} / {v['accepted']} |
| Prompt evaluation, seconds | {b['prefill_seconds']:.3f} | {v['prefill_seconds']:.3f} |
| Generation, seconds | {b['decode_seconds']:.3f} | {v['decode_seconds']:.3f} |

The observed decode difference is {v['observed_decode_change_percent']:+.2f}%.
The prompt and output counts and output digest `{v['output_digest']}` match the
baseline. The current build proposed and accepted 434 tokens, versus 448 in the
baseline. The current native DSpark policy periodically times four plain tokens
against drafted rounds; its smaller proposal count is consistent with those
probes. No per-round timing trace was collected. Both use native CPU inference,
IQ3_S target weights, Q8_0 DSpark weights, int8 arithmetic, Q4T KV, three loops,
eight workers, batch 128, context 2,688, no weight repacking and prefix caching
disabled. The historical CLI arguments are preserved, including `--repeats 1`:
the existing benchmark executes one warmup followed by one measured pass.
The same 20 GiB process scope and swap-disabled policy are used. No build,
test or other model job ran concurrently. Existing host-idle checks remain.

This is one current-build result against a saved earlier result, not a fresh
paired timing estimate. The build and its native defaults have changed since
the historical run; this is an evaluation of the current build as a whole.
The older build used profile-guided optimization (PGO), while the current
build has PGO disabled: its saved profiles were rejected by compiler
source-location checks. The same CLI command therefore does not establish a
comparison with identical compiler optimization or drafting policy. This single
run cannot separate those effects from other source or host variation.
The current result is below the saved 16.59 tok/s; that rate has not been
reproduced on the current build.

The synthetic prompt is repeated text, and all DSpark proposals are accepted.
It should not be used as the expected throughput for arbitrary code generation
or tool-heavy `/work` sessions. The recent 7.04 tok/s result used a different
4K/64 code workload with drafting disabled, so it is a separate measurement.

Peak process RSS was {v['peak_process_rss_bytes']/2**30:.3f} GiB. The model retains
IQ3_S weights and Q4T state. Process RSS and cgroup accounting are distinct;
the latter may omit already-shared mapped weights.

An initial reporting check required the old proposal count and therefore
flagged the completed run. That was overly strict for the current adaptive
policy. The raw diagnostic is retained; the result was reclassified as a valid
measurement with identical output and different proposal counts, without an
inference rerun.

No inference source or build configuration changed for this measurement.
The current executable and all {v['source_inputs_verified']} compiled-input hashes
match the v36 manifest. That build's existing {v['qualified_cases']}-case focused
qualification remains applicable; tests were not rerun merely for timing.

[Structured evidence](inkling2-dspark-current-evidence.json) and
[command, prompt, hashes, logs and runner](../artifacts/inkling2/dspark-current-confirm/)
retain the result. Checkpoints and executables are excluded from the portable
bundle.
'''
(r/'docs/inkling2-dspark-current.md').write_text(report)
s=read(r/'docs/inkling2-gsq-selected-evidence.json');assert s['current_native_build']['binary_manifest']==v['binary_manifest']
s['current_dspark_measurement']={k:x for k,x in v.items()if k not in ['baseline','checkpoint','runtime_environment']}
s['dspark_current_evidence']='docs/inkling2-dspark-current-evidence.json'
s['current_native_build']['measurement_kind']='Warmed 4K/64 native CPU IQ3_S/Q4T with drafting off, and historical 2K/512 native DSpark protocol with seven proposals (one warmup plus one measured pass).'
s['last_measured_native_build']=dict(s['current_native_build']);s['last_measured_raw_speed_build']=dict(s['current_native_build'])
s['measurement_correspondence']='current_native_build matches current_plain_measurement and current_dspark_measurement. latest_baseline_confirmation retains the historical 16.59 tok/s DSpark result. Prior /work and Vulkan measurements retain their own build provenance.'
s['finished_at']=v['finished_at'];save(r/'docs/inkling2-gsq-selected-evidence.json',s)
save(d/'checksums.json',{str(p.relative_to(d)):h(p)for p in sorted(d.rglob('*'))if p.is_file()and p.name!='checksums.json'})
print(json.dumps({k:v[k]for k in ['status','prefill_tok_s','decode_tok_s','observed_decode_change_percent','output_matches_baseline','proposal_counts_match_baseline']},indent=2))
