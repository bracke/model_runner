from pathlib import Path
import json,hashlib,shutil,difflib,subprocess
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/dspark-winning';d=r/'artifacts/inkling2/dspark-winning';d.mkdir(exist_ok=True)
read=lambda p:json.loads(p.read_text());h=lambda p:hashlib.sha256(p.read_bytes()).hexdigest();save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n')
s=read(o/'previous-selection.json');base=s['current_dspark_measurement'];m=read(o/'measurement/evidence.json');q=read(o/'qualification/evidence.json');assert m['status']=='passed'and m['output_matches_control'];assert q['status']=='passed'and q['total']==97
source=read(o/'candidate/source-sha256.json');pins=read(o/'candidate/binary-sha256.json');assert all(h(r/p)==v for p,v in source.items());assert all(h(r/p)==v for p,v in pins.items());assert pins['tests/bin/tests']==q['binary_sha256']==m['binary_sha256']
assert m['decode_tok_s']>base['decode_tok_s'],'Inspect result before retaining a candidate without a measured decode gain.'
def cp(p,name):
 t=d/name;t.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(p,t)
for name in ['previous-selection.json','original-source-sha256.json','build.log','controlled-clock.log']:cp(o/name,name)
for name in ['source-sha256.json','binary-sha256.json','compiled-switches.json']:cp(o/'candidate'/name,Path('candidate')/name)
shutil.copytree(o/'qualification',d/'qualification',dirs_exist_ok=True)
for c in q['cases']:c['log']=str((d/'qualification'/Path(c['log']).name).relative_to(r))
save(d/'qualification/evidence.json',q)
shutil.copytree(o/'measurement',d/'measurement',dirs_exist_ok=True)
for name in ['freeze','measure','qualify','publish']:cp(Path('/tmp/inkling-dspark-winning-'+name+'.py'),name+'.py')
cp(r/'artifacts/inkling2/obj/performance-round2/prompt-2048.txt','prompt-2048.txt')
patch=''
for f in ['src/library/model_runner-generation.adb','tests/src/tests-inkling_cases.adb']:
 patch+=''.join(difflib.unified_diff((o/'original'/f).read_text().splitlines(True),(r/f).read_text().splitlines(True),fromfile='a/'+f,tofile='b/'+f))
(d/'change.patch').write_text(patch)
e={'schema':'model_runner.inkling2_dspark_winning.v1','status':'passed','selected':True,'finished_at':m['finished_at'],'change':'After a timed native DSpark win of at least 1.5x, extend the winning hold from 96 to 256 tokens before existing resampling. First probe, weak/zero-time wins, other sources and plain-win backoff remain.','source_manifest':str((d/'candidate/source-sha256.json').relative_to(r)),'binary_manifest':str((d/'candidate/binary-sha256.json').relative_to(r)),'source_inputs_verified':len(source),'compiled_source_changes':['src/library/model_runner-generation.adb','tests/src/tests-inkling_cases.adb'],'qualification':q,'measurement':m,'control':base,'checkpoint':s['checkpoint'],'pgo_retained':True,'profiled_sources_unchanged':True,'profile_archive':s['pgo']['profile_archive'],'profile_archive_sha256':s['pgo']['archive_sha256'],'compiled_flags':str((d/'candidate/compiled-switches.json').relative_to(r)),'protected_kernel_sha256':source['src/library/model_runner-quantization-integers-kernels.adb'],'all_prior_optimizations_retained':True,'limitations':['One warmup plus one measured current candidate pass against a saved PGO-enabled same-protocol control; no repeatability estimate.','Repeated-text 2K/512 DSpark benchmark, not a /work task throughput result.','Longer winning holds can delay detection of a slowdown by up to160 held tokens relative to the old policy, before the unchanged resampling window. Exact verification remains active.','Prefill code is unchanged; prefill timing variation is not attributed to this policy. No new plain-code, Vulkan or task benchmark.']}
save(d/'evidence.json',e);save(r/'docs/inkling2-dspark-winning-evidence.json',e)
report=f'''# Fewer probes after a clear DSpark win

The native PGO-enabled DSpark run measured **{base['decode_tok_s']:.2f} → {m['decode_tok_s']:.2f} tok/s decode**,
an observed {m['observed_decode_change_percent']:+.2f}%. The candidate is retained.

| Measurement | Saved PGO control | Candidate |
|---|---:|---:|
| Decode tok/s | {base['decode_tok_s']:.2f} | {m['decode_tok_s']:.2f} |
| Prefill tok/s | {base['prefill_tok_s']:.2f} | {m['prefill_tok_s']:.2f} |
| Proposed / accepted | {base['proposed']} / {base['accepted']} | {m['proposed']} / {m['accepted']} |
| Generation, seconds | {base['decode_seconds']:.3f} | {m['decode_seconds']:.3f} |

Both process 2,048 prompt tokens and generate 512 tokens with identical output
digest `{m['output_digest']}`. Same IQ3_S target, Q8_0 DSpark, int8 arithmetic,
Q4T KV, three loops, eight workers, batch 128, context 2,688, seven proposals,
no repack or prefix caching, one warmup and one measured pass, 20 GiB scope and
swap disabled. Existing host-idle checks remain. No other model, test or build
job ran concurrently. This is one new run against a saved control, not a
repeatability estimate. The repeated-text prompt is favorable to DSpark and
must not be substituted for arbitrary coding or `/work` throughput. Prefill is
unchanged; its timing difference is not claimed as a policy improvement.

The existing generator still measures the first drafted stretch against four
plain steps. A native DSpark win of at least 1.5x, with positive timing and
sample counts, keeps drafting for 256 tokens before the existing resampling
window, instead of 96. Weak wins, missing/zero durations, lookup and other model
sources retain their original hold. Plain wins retain the existing 256-token
minimum and doubling/cap behavior. The longer successful hold can delay
recognizing a later slowdown by up to 160 held tokens; it is bounded, and every
proposal remains target-verified. Sampling, acceptance, deadlines, cancellation,
model loops, KV layout, prefix pairing and memo lifecycle are unchanged.

A controlled-clock AUnit case runs the real native verifier with independently
retained tiny weights through four timing scenarios: clear win, weak win,
zero-duration draft timing and a later slowdown. Every case preserves exact
undrafted output and paired committed tokens. Clear wins perform fewer plain
probes; zero timing does not extend the hold, and a later slowdown is detected
and returns to plain decoding. All 97 focused CPU/Vulkan, generation and agent
checks pass. Existing fixture files, tolerance limits and protected integer
kernels remain unchanged.

PGO remains enabled with the same fresh decoder/CPU profiles as v37. Only the
unprofiled generation body and tests changed, so no profile regeneration was
needed. Final compiler flags retain profile use, with no training counters in
the executable. Q4T memory savings and all previous optimizations remain. No
full release or new full-checkpoint independent conformance run is claimed.

[Structured evidence](inkling2-dspark-winning-evidence.json) and
[prompt, patch, hashes, commands and logs](../artifacts/inkling2/dspark-winning/)
retain the result. Executables and model weights are excluded.
'''
(r/'docs/inkling2-dspark-winning.md').write_text(report)
n=dict(s);n.update(schema='model_runner.inkling2_gsq_selected.v38',status='Native DSpark clear wins use a bounded 256-token winning hold after the initial timed probe. PGO, IQ3_S/Q4T and all prior optimizations retained.',previous_selection=str((d/'previous-selection.json').relative_to(r)),finished_at=m['finished_at'],dspark_winning_evidence='docs/inkling2-dspark-winning-evidence.json')
build=dict(s['current_native_build']);build.update(source_manifest=e['source_manifest'],binary_manifest=e['binary_manifest'],full_qualification=str((d/'qualification/evidence.json').relative_to(r)),qualified_cases=97,dspark_clear_win_hold=256,dspark_clear_win_minimum_ratio=1.5,measurement_kind='PGO-enabled 2K/512 native CPU DSpark, one warmup and one measured pass; bounded winning-interval optimization.')
n['current_native_build']=build;n['last_measured_native_build']=build;n['last_measured_raw_speed_build']=build
n['prior_dspark_measurement']=base;n['current_dspark_measurement']=m|{'source_manifest':e['source_manifest'],'binary_manifest':e['binary_manifest'],'qualification':build['full_qualification'],'pgo_enabled':True}
n['pgo']=dict(s['pgo']);n['pgo']['scope']='Keep PGO enabled. Current decoder/CPU source and compile switches are unchanged from the fresh v37 profiles; only unprofiled generation policy and tests changed. Regenerate profiles when profiled sources change.'
n['measurement_correspondence']='current_native_build and current_dspark_measurement are PGO-enabled v38. prior_dspark_measurement is the saved 15.58 tok/s PGO v37 control. Older PGO-off plain, /work and Vulkan results retain their original source/compiler provenance. Historical 16.59 tok/s baseline remains separate.'
save(r/'docs/inkling2-gsq-selected-evidence.json',n)
save(d/'checksums.json',{str(p.relative_to(d)):h(p)for p in sorted(d.rglob('*'))if p.is_file()and p.name!='checksums.json'})
print(json.dumps({'selected':True,'decode_tok_s':m['decode_tok_s'],'prefill_tok_s':m['prefill_tok_s'],'decode_change_percent':m['observed_decode_change_percent'],'proposed':m['proposed'],'accepted':m['accepted'],'pgo_retained':True,'qualification_cases':97},indent=2))
