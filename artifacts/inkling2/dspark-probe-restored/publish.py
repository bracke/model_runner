from pathlib import Path
import json,hashlib,shutil,datetime,difflib,subprocess
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/dspark-probe-restored';d=r/'artifacts/inkling2/dspark-probe-restored';d.mkdir(exist_ok=True)
read=lambda p:json.loads(p.read_text());h=lambda p:hashlib.sha256(p.read_bytes()).hexdigest();save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n')
s=read(o/'previous-selection.json');trial=read(r/'artifacts/inkling2/dspark-probe-samples/evidence.json');m=trial['measurement'];base=trial['control'];q=read(o/'qualification-retained/evidence.json');source=read(o/'restored/source-sha256.json');pins=read(o/'restored/binary-sha256.json')
assert q['status']=='passed'and q['total']==97 and q['binary_sha256']==pins['tests/bin/tests'];assert all(h(r/p)==v for p,v in source.items())and all(h(r/p)==v for p,v in pins.items())
measured_source=read(r/trial['source_manifest']);diff=[p for p in source if source[p]!=measured_source[p]];assert diff==['tests/src/tests-inkling_cases.adb'],diff
assert 'Probe_Plain_Stable'in(r/'src/library/model_runner-generation.adb').read_text();assert s['pgo']['selected']
assert all(h(r/'artifacts/inkling2/obj/pgo-current/pgo-data'/p)==v for p,v in read(r/s['pgo']['profile_manifest']).items())
nm=subprocess.run(['nm',str(r/'bin/model_runner')],capture_output=True,text=True,check=True);assert not any(line.split()[-1].startswith('__gcov')for line in nm.stdout.splitlines())
def cp(p,name):
 t=d/name;t.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(p,t)
for f in ['previous-selection.json','original-source-sha256.json','build.log']:cp(o/f,f)
for f in ['source-sha256.json','binary-sha256.json','compiled-switches.json']:cp(o/'restored'/f,Path('restored')/f)
shutil.copytree(o/'qualification-retained',d/'qualification',dirs_exist_ok=True)
for c in q['cases']:c['log']=str((d/'qualification'/Path(c['log']).name).relative_to(r))
save(d/'qualification/evidence.json',q)
for f in ['freeze','qualify','publish']:cp(Path('/tmp/inkling-dspark-probe-restored-'+f+'.py'),f+'.py')
cp(r/'docs/inkling2-dspark-probe-samples.md','superseded-decision.md');cp(r/'docs/inkling2-dspark-probe-samples-evidence.json','superseded-decision-evidence.json')
patch=''
for f in ['src/library/model_runner-generation.adb','tests/src/tests-inkling_cases.adb']:
 patch+=''.join(difflib.unified_diff((o/'before'/f).read_text().splitlines(True),(r/f).read_text().splitlines(True),fromfile='a/'+f,tofile='b/'+f))
(d/'restoration.patch').write_text(patch)
policy={'retain_positive_measured_gains':True,'do_not_reject_solely_because_gain_is_small':True,'report_measurement_uncertainty_separately':True,'correctness_and_resource_checks_remain_required':True,'source':'User instruction to retain small positive measured gains.'}
e={'schema':'model_runner.inkling2_dspark_probe_restored.v1','status':'passed','selected':True,'finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'retention_policy':policy,'change':'Restore the previously measured guarded native DSpark probe optimization while retaining the output-budget cap and all newer budget regressions.','source_manifest':str((d/'restored/source-sha256.json').relative_to(r)),'binary_manifest':str((d/'restored/binary-sha256.json').relative_to(r)),'source_inputs_verified':len(source),'production_sources_match_measured_candidate':True,'source_differences_from_measured_candidate':diff,'qualification':q,'saved_measurement':m,'saved_control':base,'measurement_repeated':False,'pgo_retained':True,'profiled_sources_unchanged':True,'output_budget_fix_retained':True,'short_budget_regressions_retained':[1,2,3,4,5,6,7],'protected_kernel_sha256':source['src/library/model_runner-quantization-integers-kernels.adb'],'limitations':['The observed 15.97 to 16.03 tok/s difference is from one saved measured pass after warmup, without a repeatability estimate. It is retained as requested rather than treated as a statistically established gain.','Restored inference source matches the measured candidate; the current build includes additional tests. Its executables were rebuilt and not rebenchmarked.','Repeated-text 2048/512 DSpark result, not arbitrary coding or /work throughput.']}
save(d/'evidence.json',e);save(r/'docs/inkling2-dspark-probe-restored-evidence.json',e)
report=f'''# Restored guarded DSpark probe optimization

The guarded probe optimization is restored, keeping the observed
**{base['decode_tok_s']:.2f} → {m['decode_tok_s']:.2f} tok/s decode** result
({m['observed_decode_change_percent']:+.2f}%). The output-budget fix, all earlier
speed work, PGO and Q4T remain.

The project retention preference is to keep positive measured gains, including
small ones, after correctness and resource checks. Measurement uncertainty is
reported separately. This saved single-pass result is retained under that
preference; it is not presented as a repeatability estimate. No additional
model benchmark was run for restoration.

The restored native policy can finish a plain-decoding probe after two
consecutive positive per-token timings agree within 10%, provided the measured
DSpark speed margin is at least 1.5x. The four-step maximum, weak/loss/missing
signal behavior and bounded slowdown checks remain. Final proposal blocks stay
capped to the remaining output budget, including zero proposals for a one-token
reply. Sampling and target verification are unchanged.

All production-source hashes match the saved measured candidate. The only
source difference is additional test coverage. The rebuilt executables pass
all 97 focused CPU/Vulkan, generation and agent checks, including five
controlled-clock scenarios, one- through seven-token output budgets, greedy
output parity and exact paired-session positions. All newer budget regressions
remain. Source-matched decoder/CPU PGO profiles and protected integer kernels
are unchanged, and the final executable contains no training counters.

The {m['decode_tok_s']:.2f} tok/s figure comes from the saved benchmark driver:
2,048 repeated-text prompt tokens, 512 generated tokens, seven proposals,
IQ3_S target, Q8_0 DSpark, Q4T, int8, eight workers, batch 128, context 2688,
three loops, no repacking or prefix cache, one warmup and one measured pass.
Its output digest matches and all {m['proposed']} proposals were accepted.
The rebuilt executable has not been separately timed. No new real-task,
Vulkan throughput, full release or independent full-checkpoint result is claimed.

[Evidence](inkling2-dspark-probe-restored-evidence.json) and
[patch, hashes, commands and validation logs](../artifacts/inkling2/dspark-probe-restored/)
record the restoration. The earlier rejection decision is superseded; its
raw trial and interim budget-only build remain archived.
'''
(r/'docs/inkling2-dspark-probe-restored.md').write_text(report)
old=r/'docs/inkling2-dspark-probe-samples.md';text=old.read_text();banner='> **Decision superseded:** The positive measured probe change has been restored, with uncertainty recorded separately. See [current restoration](inkling2-dspark-probe-restored.md). The report below preserves the initial decision.\n\n';old.write_text(banner+text)
old=r/'docs/inkling2-dspark-probe-samples-evidence.json';v=read(old);v['superseded_by']='docs/inkling2-dspark-probe-restored-evidence.json';save(old,v)
n=dict(s);n.update(schema='model_runner.inkling2_gsq_selected.v40',status='Guarded native DSpark probe optimization restored under the user preference to retain small positive measured gains. Budget fix, additional regressions, PGO and Q4T preserved.',previous_selection=str((d/'previous-selection.json').relative_to(r)),finished_at=e['finished_at'],optimization_retention_policy=policy,dspark_probe_restored_evidence='docs/inkling2-dspark-probe-restored-evidence.json')
build=dict(s['current_native_build']);build.update(source_manifest=e['source_manifest'],binary_manifest=e['binary_manifest'],full_qualification=str((d/'qualification/evidence.json').relative_to(r)),dspark_consistent_probe_minimum_steps=2,dspark_probe_timing_agreement_fraction=0.1,performance_measured_on_this_build=False,production_sources_match_measured_candidate=True,measurement_kind='Restored measured-candidate production source, with expanded budget regressions. Saved 16.03 tok/s benchmark retained; rebuilt executables not rebenchmarked.')
n['current_native_build']=build
measured_build=dict(build);measured_build.update(source_manifest=trial['source_manifest'],binary_manifest=trial['binary_manifest'],full_qualification='artifacts/inkling2/dspark-probe-samples/qualification/evidence.json',performance_measured_on_this_build=True,measurement_kind='Saved PGO-enabled 2K/512 native DSpark trial retained as a small observed gain.')
n['last_measured_native_build']=measured_build;n['last_measured_raw_speed_build']=measured_build
n['prior_dspark_measurement']=base;n['current_dspark_measurement']=m|{'source_manifest':trial['source_manifest'],'binary_manifest':trial['binary_manifest'],'qualification':measured_build['full_qualification'],'pgo_enabled':True,'small_observed_gain_retained':True}
n['latest_rejected_optimization']['decision_superseded_by']='docs/inkling2-dspark-probe-restored-evidence.json'
n['measurement_correspondence']='Current production source matches the saved 16.03 tok/s DSpark candidate; rebuilt tests add budget regressions and pass 97 focused cases. current_dspark_measurement and last_measured_native_build refer to the original saved benchmark driver. No new benchmark was run. The initial rejection and interim budget-only selection are superseded.'
save(r/'docs/inkling2-gsq-selected-evidence.json',n)
save(d/'checksums.json',{str(p.relative_to(d)):h(p)for p in sorted(d.rglob('*'))if p.is_file()and p.name!='checksums.json'})
print(json.dumps({'restored':True,'saved_decode_tok_s':m['decode_tok_s'],'control_decode_tok_s':base['decode_tok_s'],'qualification_cases':97,'pgo_retained':True,'budget_regressions_retained':True,'benchmark_repeated':False},indent=2))
