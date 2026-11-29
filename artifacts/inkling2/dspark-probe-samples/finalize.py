from pathlib import Path
import json,hashlib,shutil,difflib,subprocess,datetime
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/dspark-probe-samples';d=r/'artifacts/inkling2/dspark-probe-samples';d.mkdir(exist_ok=True)
read=lambda p:json.loads(p.read_text());h=lambda p:hashlib.sha256(p.read_bytes()).hexdigest();save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n')
s=read(o/'previous-selection.json');base=s['current_dspark_measurement'];m=read(o/'measurement/evidence.json');q=read(o/'qualification/evidence.json');retained=read(o/'qualification-retained/evidence.json')
assert m['status']=='passed'and m['output_matches_control'];assert q['status']==retained['status']=='passed'and q['total']==retained['total']==97
source=read(o/'retained/source-sha256.json');pins=read(o/'retained/binary-sha256.json');assert all(h(r/p)==v for p,v in source.items());assert all(h(r/p)==v for p,v in pins.items());assert pins['tests/bin/tests']==retained['binary_sha256']
assert 'Probe_Plain_Stable'not in(r/'src/library/model_runner-generation.adb').read_text()
def cp(p,name):
 t=d/name;t.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(p,t)
for name in ['previous-selection.json','original-source-sha256.json','build.log','build-final.log','build-guarded.log','build-budget-only.log','controlled-clock.log','candidate.patch']:cp(o/name,name)
for arm in ['candidate','retained']:
 for name in ['source-sha256.json','binary-sha256.json','compiled-switches.json']:cp(o/arm/name,Path(arm)/name)
for folder in ['qualification','qualification-retained']:
 shutil.copytree(o/folder,d/folder,dirs_exist_ok=True)
 data=read(o/folder/'evidence.json')
 for c in data['cases']:c['log']=str((d/folder/Path(c['log']).name).relative_to(r))
 save(d/folder/'evidence.json',data)
q=read(d/'qualification/evidence.json');retained=read(d/'qualification-retained/evidence.json')
shutil.copytree(o/'measurement',d/'measurement',dirs_exist_ok=True)
for name in ['freeze','measure','qualify','freeze-retained','qualify-retained','finalize']:cp(Path('/tmp/inkling-dspark-probe-samples-'+name+'.py'),name+'.py')
cp(r/'artifacts/inkling2/obj/performance-round2/prompt-2048.txt','prompt-2048.txt')
patch=''
for f in ['src/library/model_runner-generation.adb','tests/src/tests-inkling_cases.adb']:
 patch+=''.join(difflib.unified_diff((o/'original'/f).read_text().splitlines(True),(r/f).read_text().splitlines(True),fromfile='a/'+f,tofile='b/'+f))
(d/'retained.patch').write_text(patch)
e={'schema':'model_runner.inkling2_dspark_probe_samples.v1','status':'passed','selected':False,'retained_change':'Native DSpark final proposal/verification blocks respect the remaining output-token budget. Probe timing shortcut removed after inconclusive throughput result.','finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'source_manifest':str((d/'candidate/source-sha256.json').relative_to(r)),'binary_manifest':str((d/'candidate/binary-sha256.json').relative_to(r)),'installed_source_manifest':str((d/'retained/source-sha256.json').relative_to(r)),'installed_binary_manifest':str((d/'retained/binary-sha256.json').relative_to(r)),'source_inputs_verified':len(source),'compiled_source_changes':['src/library/model_runner-generation.adb','tests/src/tests-inkling_cases.adb'],'qualification':q,'retained_qualification':retained,'measurement':m,'control':base,'installed_build_performance_measured':False,'checkpoint':s['checkpoint'],'pgo_retained':True,'profiled_sources_unchanged':True,'profile_archive':s['pgo']['profile_archive'],'profile_archive_sha256':s['pgo']['archive_sha256'],'protected_kernel_sha256':source['src/library/model_runner-quantization-integers-kernels.adb'],'all_prior_optimizations_retained':True,'limitations':['One warmup plus one measured trial pass against a saved PGO-enabled same-protocol control; the 0.38% difference is insufficient to establish a gain.','The measured candidate included the removed probe shortcut and budget cap. The installed cap-only executable is not separately timed.','Repeated-text 2K/512 DSpark protocol, not arbitrary coding or /work throughput. No new plain-code, Vulkan or task benchmark.']}
save(d/'evidence.json',e);save(r/'docs/inkling2-dspark-probe-samples-evidence.json',e)
report=f'''# DSpark probe experiment and final-block budget fix

The probe-shortcut trial measured **{base['decode_tok_s']:.2f} → {m['decode_tok_s']:.2f} tok/s decode**,
only {m['observed_decode_change_percent']:+.2f}% in one measured pass after warmup.
That is inconclusive, so the new probe-timing heuristic was removed.
The independently useful native output-budget cap is retained.

| Trial measurement | Saved PGO control | Experimental candidate |
|---|---:|---:|
| Decode tok/s | {base['decode_tok_s']:.2f} | {m['decode_tok_s']:.2f} |
| Prefill tok/s | {base['prefill_tok_s']:.2f} | {m['prefill_tok_s']:.2f} |
| Proposed / accepted | {base['proposed']} / {base['accepted']} | {m['proposed']} / {m['accepted']} |
| Generation, seconds | {base['decode_seconds']:.3f} | {m['decode_seconds']:.3f} |

Both read 2,048 prompt tokens and generate 512 tokens with identical output
digest `{m['output_digest']}`. Same IQ3_S target, Q8_0 DSpark, int8 arithmetic,
Q4T KV, three loops, eight workers, batch 128, context 2,688, seven requested
proposals, no repack or prefix caching, one warmup and one measured pass,
20 GiB scope and swap disabled. Existing host-idle checks remain. No other
model, test or build job ran concurrently. Prefill code is unchanged; its
variation is not an optimization result. The repeated-text workload is
favorable to DSpark and does not establish coding-task throughput.

The rejected candidate allowed a native probe to finish after two consecutive
positive plain per-token timings agreed within 10%, with a measured draft
speed advantage of at least 1.5x. Controlled-clock tests passed for stable,
weak, missing, later-slowdown and noisy timing cases. All 97 focused checks
passed, but the throughput evidence did not justify retaining the additional
policy state. The preceding v38 four-step probing, bounded winning interval
and loss backoff are restored unchanged. All prior speed work remains.

The installed change caps a native DSpark proposal block to the output tokens
still requested before it proposes or verifies them. A final block no longer
performs work for, or commits, tokens beyond that budget. In particular, a
one-token reply makes no draft proposals. Existing context capacity guards
remain. This also protects retained session prefixes at short output limits.

Regressions compare greedy plain and native DSpark generation for output
limits one through seven, check the maximum proposal-work bound and assert
that both paired sessions end exactly at prompt length plus returned tokens.
The existing four controlled timing scenarios also assert exact final session
positions. The cap-only release passes all 97 focused CPU/Vulkan, generation
and agent checks. Fixture payloads, numerical tolerances, protected kernels,
weight formats, model loops and cache formats are unchanged.

**The cap-only executable was not separately timed.** The experimental
{m['decode_tok_s']:.2f} tok/s result belongs to the rejected combined candidate;
the last retained measured control remains {base['decode_tok_s']:.2f} tok/s.
No additional model benchmark was run after removing the unproven heuristic.
PGO remains enabled using the same source-matched decoder/CPU profiles; only
unprofiled generation and tests changed. Final binaries contain no training
counters. Q4T memory savings and all earlier optimizations remain. No full
release or new full-checkpoint independent conformance claim is made.

[Structured evidence](inkling2-dspark-probe-samples-evidence.json) and
[prompt, rejected/retained patches, hashes, commands and logs](../artifacts/inkling2/dspark-probe-samples/)
retain the experiment. Checkpoints and executables are excluded.
'''
(r/'docs/inkling2-dspark-probe-samples.md').write_text(report)
n=dict(s);n.update(schema='model_runner.inkling2_gsq_selected.v39',status='Native DSpark final-block output-budget fix retained. Probe-timing shortcut was inconclusive and removed. PGO, IQ3_S/Q4T and all prior v38 speed improvements remain.',previous_selection=str((d/'previous-selection.json').relative_to(r)),dspark_probe_samples_evidence='docs/inkling2-dspark-probe-samples-evidence.json')
build=dict(s['current_native_build']);build.update(source_manifest=e['installed_source_manifest'],binary_manifest=e['installed_binary_manifest'],full_qualification=str((d/'qualification-retained/evidence.json').relative_to(r)),qualified_cases=97,native_draft_output_budget_cap=True,performance_measured_on_this_build=False,measurement_kind='Native DSpark output-budget cap validated; cap-only executable not separately throughput-measured. Saved current_dspark_measurement belongs to the preceding v38 control.')
n['current_native_build']=build;n['finished_at']=e['finished_at']
n['latest_rejected_optimization']={'evidence':'docs/inkling2-dspark-probe-samples-evidence.json','selected':False,'candidate_decode_tok_s':m['decode_tok_s'],'control_decode_tok_s':base['decode_tok_s'],'observed_decode_change_percent':m['observed_decode_change_percent'],'reason':'One-pass 0.38% difference is inconclusive; remove extra probe state. Retain independently verified output-budget fix.'}
n['measurement_correspondence']='current_native_build is the validated cap-only v39 binary, not throughput-measured separately. current_dspark_measurement and last_measured_native_build retain the preceding PGO v38 control at 15.97 tok/s. The rejected combined candidate measured 16.03 tok/s and is stored separately. Earlier plain, /work and Vulkan measurements keep their original provenance.'
save(r/'docs/inkling2-gsq-selected-evidence.json',n)
save(d/'checksums.json',{str(p.relative_to(d)):h(p)for p in sorted(d.rglob('*'))if p.is_file()and p.name!='checksums.json'})
print(json.dumps({'probe_shortcut_retained':False,'output_budget_cap_retained':True,'trial_decode_tok_s':m['decode_tok_s'],'last_retained_measured_decode_tok_s':base['decode_tok_s'],'pgo_retained':True,'retained_qualification_cases':97},indent=2))
