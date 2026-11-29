from pathlib import Path
import hashlib,json,shutil,tarfile,datetime
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/pgo-current';d=r/'artifacts/inkling2/pgo-current';d.mkdir(exist_ok=True)
read=lambda p:json.loads(p.read_text());h=lambda p:hashlib.sha256(p.read_bytes()).hexdigest();save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n')
s=read(o/'previous-selection.json');m=read(o/'use/measurement/evidence.json');base=s['current_dspark_measurement']
assert m['status']=='passed'and m['output_matches_pgo_off']
source=read(o/'source-sha256.json');assert all(h(r/p)==v for p,v in source.items())
pins=read(o/'use/binary-sha256.json');assert all(h(r/p)==v for p,v in pins.items())
profiles=read(o/'profile-sha256.json');assert len(profiles)==2 and all(h(o/'pgo-data'/p)==v for p,v in profiles.items())
assert not read(o/'use/instrumentation.json')['gcov_instrumentation_present']
def cp(p,name):
 target=d/name;target.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(p,target)
for name in ['previous-selection.json','state.json','source-sha256.json','profile-sha256.json','profiles.tar.gz']:cp(o/name,name)
cp(o/'training-turns/01.txt','prompt-2048.txt')
for phase in ['generate','use']:
 for name in ['environment.json','build.log','source-sha256.json','binary-sha256.json','compiled-switches.json','instrumentation.json']:cp(o/phase/name,Path(phase)/name)
 shutil.copytree(o/phase/'qualification',d/phase/'qualification',dirs_exist_ok=True)
 q=read(o/phase/'qualification/evidence.json');assert q['status']=='passed'and q['total']==96
 for c in q['cases']:c['log']=str((d/phase/'qualification'/Path(c['log']).name).relative_to(r))
 save(d/phase/'qualification/evidence.json',q)
for name in ['training.json','training.time','training.stdout','training.stderr','training-driver.log']:cp(o/'generate'/name,Path('generate')/name)
shutil.copytree(o/'use/measurement',d/'use/measurement',dirs_exist_ok=True)
for name in ['freeze','train','measure','publish','generate-qualify','use-qualify']:
 cp(Path('/tmp/inkling-pgo-current-'+name+'.py'),name+'.py')
cp(Path('/tmp/inkling-pgo-current-build-use.sh'),'rebuild-use.sh');(d/'rebuild-use.sh').chmod(0o755)
q=read(d/'use/qualification/evidence.json');pgo={'selected':True,'environment':read(o/'use/environment.json'),'profiled_units':['llama','backend-cpu'],'matched_training':read(o/'generate/training.json'),'training_qualification':str((d/'generate/qualification/evidence.json').relative_to(r)),'profile_manifest':str((d/'profile-sha256.json').relative_to(r)),'profile_archive':str((d/'profiles.tar.gz').relative_to(r)),'archive_sha256':h(d/'profiles.tar.gz'),'compiled_flags':str((d/'use/compiled-switches.json').relative_to(r)),'production_has_gcov_instrumentation':False,'scope':'Fresh current-source decoder and CPU profiles. All v36 inference source, native IQ3_S weights, Q4T and fixed loops unchanged. Keep PGO enabled; regenerate profiles when profiled source changes instead of silently disabling it.'}
e={'schema':'model_runner.inkling2_pgo_current.v1','status':'passed','selected':True,'finished_at':m['finished_at'],'checkpoint':s['checkpoint'],'change':'Enable existing PGO policy with newly generated current-source decoder/CPU profiles; no inference-source change.','source_manifest':str((d/'use/source-sha256.json').relative_to(r)),'binary_manifest':str((d/'use/binary-sha256.json').relative_to(r)),'compiled_source_changes':[],'source_inputs_verified':len(source),'pgo':pgo,'qualification':q,'measurement':m,'pgo_off_baseline':base,'historical_pgo_baseline':s['latest_baseline_confirmation'],'protected_kernel_sha256':source['src/library/model_runner-quantization-integers-kernels.adb'],'all_prior_optimizations_retained':True,'limitations':['One current PGO-enabled measurement after warmup compared with a saved same-source PGO-off measurement; no confidence interval or new paired control.','Synthetic repeated-text 2048/512 DSpark workload. Do not substitute this result for /work or arbitrary code-generation throughput.','Adaptive drafting can change proposal counts. Output parity and actual proposal counts are recorded independently.','No new 4K/64 drafting-off, Vulkan or autonomous-task throughput measurement.']}
save(r/'docs/inkling2-pgo-current-evidence.json',e);save(d/'evidence.json',e)
report=f'''# Fresh PGO for the current native build

Profile-guided optimization is enabled in the installed executable, using new
profiles generated from the unchanged v36 decoder and CPU backend.

| Native CPU DSpark measurement | PGO off | Fresh PGO |
|---|---:|---:|
| Prefill tok/s | {base['prefill_tok_s']:.2f} | {m['prefill_tok_s']:.2f} |
| Decode tok/s | {base['decode_tok_s']:.2f} | {m['decode_tok_s']:.2f} |
| Proposed / accepted | {base['proposed']} / {base['accepted']} | {m['proposed']} / {m['accepted']} |
| Prompt evaluation, seconds | {base['prefill_seconds']:.3f} | {m['prefill_seconds']:.3f} |
| Generation, seconds | {base['decode_seconds']:.3f} | {m['decode_seconds']:.3f} |

The observed decode change is {m['observed_decode_change_percent']:+.2f}%.
The older saved PGO build measured 16.59 tok/s decode. The new result uses
exactly the preceding PGO-off CLI settings: IQ3_S target, Q8_0 DSpark, Q4T KV,
int8 arithmetic, three loops, eight workers, batch 128, context 2,688, 2,048
prompt tokens, 512 output tokens, seven proposals, no repacking or prefix cache.
Both use the existing benchmark's one warmup plus one measured pass, a 20 GiB
scope with swap disabled and the normal host-idle guard. No other build, test
or model job runs concurrently with timing. Output digest `{m['output_digest']}`
and token counts match; proposal-count parity with PGO off is
{str(m['proposal_counts_match_pgo_off']).lower()}. The adaptive policy is unchanged.
This is one new run against a saved same-source control, not a repeatability
estimate. The repeated-text prompt is favorable to DSpark and does not establish
expected `/work` throughput.

The existing Alire/GPR policy instruments only `llama` and `backend-cpu` with
atomic profile updates. An empty campaign-specific directory receives the
96 focused regression cases and one native 2K/16 DSpark turn; that turn preserves
its independent saved digest and 14/14 acceptance. The two fresh profile files
are hashed and archived. Training throughput is excluded from speed results.
Both build phases pass `-s` to GPRbuild so compiler-switch changes trigger
recompilation. Profile-use compilation keeps missing-profile errors enabled.

The final profile-use build passes all 96 focused CPU/Vulkan, generation and
agent cases. All {len(source)} compiled-source and fixture hashes remain
identical to v36. The protected integer kernel is unchanged. Final compiler
flags show `-fprofile-use`, and symbol inspection confirms that the installed
production executable contains no gcov instrumentation. It needs no profile
files, Python, external executor or profiling runtime during inference.
IQ3_S weights, Q4T memory savings and all prior optimizations remain.

PGO is a build choice, not a runtime flag. The installed release is already
optimized. To rebuild the same unchanged source with the retained local profiles:

```sh
MODEL_RUNNER_PGO=use \\
MODEL_RUNNER_PGO_DIR="$PWD/artifacts/inkling2/obj/pgo-current/pgo-data" \\
MODEL_RUNNER_PGO_UNITS=decoder alr build --release -- -s
```

Run the command from the repository root for the production executable; the
same environment applies from `tests` when rebuilding tests, with the profile
directory kept absolute. The retained [rebuild helper](../artifacts/inkling2/pgo-current/rebuild-use.sh)
builds both through the existing tests crate. Ordinary unconfigured builds
still follow the repository's opt-in PGO policy. Keep PGO enabled for subsequent
optimization comparisons. When profiled sources change, collect fresh matching
profiles before rebuilding with `use`; do not silently turn PGO off or suppress
compiler profile-mismatch checks.

[Structured evidence](inkling2-pgo-current-evidence.json) and
[profiles, commands, hashes and logs](../artifacts/inkling2/pgo-current/)
retain this work. Model weights and executables are excluded from the portable
bundle. Previous plain-generation, `/work` and Vulkan measurements retain their
original build provenance; they were not remeasured for PGO. No full release or
new full-checkpoint independent conformance result is claimed.
'''
(r/'docs/inkling2-pgo-current.md').write_text(report)
new=dict(s);new.update(schema='model_runner.inkling2_gsq_selected.v37',status='PGO enabled with freshly collected current-source decoder and CPU profiles. All v36 inference code, IQ3_S/Q4T and previous optimizations retained. Final executable has no profiling instrumentation.',previous_selection=str((d/'previous-selection.json').relative_to(r)),previous_pgo_policy=s['pgo'],pgo=pgo,finished_at=m['finished_at'],pgo_current_evidence='docs/inkling2-pgo-current-evidence.json')
build=dict(s['current_native_build']);build.update(source_manifest=e['source_manifest'],binary_manifest=e['binary_manifest'],full_qualification=str((d/'use/qualification/evidence.json').relative_to(r)),pgo_enabled=True,measurement_kind='Current-source PGO-use build, 2K/512 native CPU DSpark, one warmup plus one measured pass; other saved measurements retain their prior compiler configuration.')
new['current_native_build']=build;new['last_measured_native_build']=build;new['last_measured_raw_speed_build']=build
new['prior_dspark_measurement']=s['current_dspark_measurement']
new['current_dspark_measurement']=m|{'source_manifest':e['source_manifest'],'binary_manifest':e['binary_manifest'],'qualification':build['full_qualification'],'pgo_enabled':True}
new['measurement_correspondence']='current_native_build and current_dspark_measurement identify fresh PGO v37. prior_dspark_measurement is the same-source 14.79 tok/s PGO-off control. current_plain_measurement remains the earlier PGO-off 4K/64 result; /work and Vulkan results keep their original build provenance. latest_baseline_confirmation preserves the historical 16.59 tok/s PGO result.'
save(r/'docs/inkling2-gsq-selected-evidence.json',new)
save(d/'checksums.json',{str(p.relative_to(d)):h(p)for p in sorted(d.rglob('*'))if p.is_file()and p.name!='checksums.json'})
print(json.dumps({'pgo_enabled':True,'prefill_tok_s':m['prefill_tok_s'],'decode_tok_s':m['decode_tok_s'],'decode_change_percent':m['observed_decode_change_percent'],'qualification_cases':96},indent=2))
