from pathlib import Path
import json,hashlib,shutil,difflib,subprocess,tarfile,datetime
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/dspark-work';d=r/'artifacts/inkling2/dspark-work';d.mkdir(exist_ok=True)
load=lambda p:json.loads(p.read_text());save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n');sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
q=load(o/'qualification/evidence.json');assert q['status']=='passed'
selected=r/'docs/inkling2-gsq-selected-evidence.json';prior=load(selected);assert prior['schema'].endswith('v31')
base=load(r/prior['current_native_build']['source_manifest']);cur={n:sha(r/n)for n in base};before=load(o/'before-sha256.json');changes=[n for n,h in before.items()if sha(r/n)!=h]
assert all(n in before for n in cur if cur[n]!=base[n])
for n,h in before.items():assert sha(o/'before'/n)==h
patch=[]
for n in changes:patch.extend(difflib.unified_diff((o/'before'/n).read_text().splitlines(True),(r/n).read_text().splitlines(True),fromfile='a/'+n,tofile='b/'+n))
(d/'candidate.patch').write_text(''.join(patch));save(d/'task-start-source-sha256.json',base);save(d/'task-start-files-sha256.json',before);save(d/'candidate-source-sha256.json',cur);save(d/'previous-selected-evidence.json',prior)
bins={n:sha(r/n)for n in ['bin/model_runner','tests/bin/tests']};assert bins['tests/bin/tests']==q['binary_sha256']
for n,h in bins.items():
 p=o/'candidate'/n;p.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(r/n,p);assert sha(p)==h
 result=subprocess.run(['nm',str(p)],capture_output=True,text=True,check=True);assert not any(s.split()[-1].startswith('__gcov')for s in result.stdout.splitlines()if s.split())
save(d/'candidate-binary-sha256.json',bins)
fixtures=[n for n in base if n.startswith('tests/fixtures/inkling2/')];assert len(fixtures)==254 and all(cur[n]==base[n]for n in fixtures)
assert all(cur[n]==base[n]for n in base if n.startswith('src/shaders/')or n.startswith('src/library/model_runner-shaders'))
k='src/library/model_runner-quantization-integers-kernels.adb';assert cur[k]==base[k]=='c551092b42e47746131552936b7d44ebfcf3a41e832975288a15cbbaa02873a5'
qd=d/'qualification';qd.mkdir(exist_ok=True)
for p in(o/'qualification').iterdir():shutil.copy2(p,qd/p.name)
for c in q['cases']:c['log']=str((qd/Path(c['log']).name).relative_to(r))
save(qd/'evidence.json',q)
for p in sorted(o.glob('*.log*')):shutil.copy2(p,d/p.name)
methods=d/'methods';methods.mkdir(exist_ok=True)
for kind in ['qualify','publish']:shutil.copy2(Path('/tmp')/f'inkling-dspark-work-{kind}.py',methods/f'inkling-dspark-work-{kind}.py')
with tarfile.open(o/'candidate-source.tar.gz','w:gz')as archive:
 for n,h in cur.items():assert sha(r/n)==h;archive.add(r/n,arcname=n,recursive=False)
controls={key:value for key,value in prior.items()if isinstance(value,dict)and value.get('decode_tok_s')==16.59};assert controls
cpu=next(iter(controls.values()));save(d/'saved-cpu-control.json',cpu)
e={'schema':'model_runner.inkling2_dspark_work.v1','status':'implemented; focused regressions passed','finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'scope':['Connect the existing prepared drafter and distinct mutable partner sessions to /work, /agent, conversational tools and serial/pooled helpers.','Pass the pair through normal and reasoning-continuation generation. Reuse the loader and Draft_Policy via shared CLI.Run_Settings.Set_Drafting.','Keep resolved sampling unchanged; sampled DSpark turns and explicit zero-proposal turns do not open a draft session. Direct generation keeps its existing unsupported-mode diagnostics.','Keep independently verified target prefixes when draft state is missing, divergent or cannot rewind. Run that turn undrafted and leave remembered draft-cost policy unconsumed.','Reset paired sessions together whenever existing agent recovery discards tentative target state. Preserve the pre-existing context-exhaustion exception that keeps a valid target prefix.','Avoid a nested helper borrowing its active parent helper session; use a local target/draft pair when the retained helper session is in use.'],'verification':{'qualified_cases':q['total'],'qualification':str((qd/'evidence.json').relative_to(r)),'coverage':['Native exact greedy generation with DSpark on/off.','Missing and divergent draft prefixes retain positive target-prefix reuse and exact cold output; drafting resumes after a fresh pair.','Undrafted fallback does not reuse or consume seeded DSpark cost backoff.','Actual Agent.Run with greedy, forced-reasoning-continuation, sampled and explicitly disabled drafting: output parity and effective proposal/session checks.','Actual Session_Agent /work adapter with an unspellable tool grammar: exact generation error, separate work/draft ownership, paired recovery and untouched conversation pair.','Existing native CPU/Vulkan, sampler, scripted tools/permissions, delegation, work routing and policy-resolution regressions.'],'unchanged_original_fixtures':254,'all_shader_inputs_unchanged':True,'embedded_spirv_variants_unchanged':169,'protected_kernel_sha256':cur[k],'gcov_runtime_symbols':False,'numerical_tolerances_changed':False},'build':{'source_manifest':str((d/'candidate-source-sha256.json').relative_to(r)),'binary_manifest':str((d/'candidate-binary-sha256.json').relative_to(r)),'changed_files':changes,'patch':str((d/'candidate.patch').relative_to(r)),'recipe':'Existing Alire/GNAT Ada 2022 release build; MODEL_RUNNER_PGO=off.','before_full_snapshot':prior['current_native_build']['source_manifest'],'candidate_full_snapshot':str((o/'candidate-source.tar.gz').relative_to(r))},'performance':{'new_checkpoint_throughput_run':False,'saved_cpu_control':str((d/'saved-cpu-control.json').relative_to(r)),'saved_prefill_tok_s':cpu['prefill_tok_s'],'saved_decode_tok_s':cpu['decode_tok_s'],'saved_control_rerun':False,'agent_task_speedup_claimed':False},'limitations':['No new full-checkpoint /work short-edit, tool-heavy or resumed-task comparison, and no verified task-completion-rate claim.','The native /work ownership fixture intentionally exercises generation failure; successful tool dispatch and permission enforcement use the existing scripted integration suite.','No new full-checkpoint independent conformance or full release gate run.','Indexed lookup extensions, 8K/16K/32K CPU profiling and Vulkan placement/submission work are outside this change.']}
save(r/'docs/inkling2-dspark-work-evidence.json',e)
report=f'''# Native DSpark in agent sessions

The existing loaded drafter now reaches `/work`, `/agent`, conversational tool
turns and delegated agents. Each retained target has a separate draft partner;
helper slots use their own partners. Nested serial helpers use local state when
the retained helper session is already the active parent. No new model loader,
executor, checkpoint format or tool permission path was introduced.

`Agent.Run` passes the pair to both normal generation and forced reasoning
continuations. It opens a closed partner lazily with the target capacity and
worker pool under the supplied session bounds. DSpark auxiliary KV uses the
existing exact-storage contract; the target keeps Q4T. The shared draft policy
sets proposal configuration in each CLI path. Sampling remains exactly what the
resolved task policy requests. Sampled turns omit DSpark; explicit zero proposals
do not open a draft session. Other unsupported combinations retain structured
errors from generation.

A missing, divergent or unrewindable draft prefix no longer resets a verified
target prefix. The turn runs undrafted and keeps target prompt-cache accounting.
It does not consume or alter DSpark cost-policy history. A fresh full prompt can
initialize a pair again. Existing failure, cancellation, timeout and discarded-turn
resets now clear both partners. The existing context-exhaustion path that keeps
valid cached context remains.

The final release build passed **{q['total']} focused AUnit checks**, including
native CPU/Vulkan operators, generation, agent-loop behavior, tool permissions,
delegation, work routing and task policy. The expanded native DSpark case checks
exact output with drafting on/off, missing/divergent state, positive target-prefix
reuse, preserved draft-cost history, fresh recovery, sampled and disabled turns,
and a forced reasoning continuation. A real Session_Agent /work fixture uses an
unspellable tool grammar to check generation-failure recovery and independent
conversation/work state. Its initial failure found the target-only reset bug;
the retained implementation resets both partners. This fixture does not claim
successful model-generated coding or tool calls. Existing scripted work/tool
checks cover dispatch and permissions.

All 254 original Inkling fixtures, 169 embedded shader variants and the protected
CPU integer kernel are unchanged. No numerical tolerance changed. Source and
binary hashes, the patch, build logs and test logs are retained in
[the evidence](inkling2-dspark-work-evidence.json) and
[the artifacts](../artifacts/inkling2/dspark-work/).

The saved CPU control remains **{cpu['prefill_tok_s']:.2f} tok/s prefill /
{cpu['decode_tok_s']:.2f} tok/s decode** for its original benchmark protocol.
It was not rerun. This change has no new checkpoint throughput measurement and
claims no `/work` task speedup or verified coding-task completion rate. The next
performance comparison is drafting off, native lookup and native DSpark on the
same short edit, multi-turn tool task and resumed task, retaining wall time,
prompt read/reuse, valid tool calls, accepted proposals and peak memory. It is
separate from these implementation checks.
'''
(r/'docs/inkling2-dspark-work.md').write_text(report)
v=prior.copy();v['schema']='model_runner.inkling2_gsq_selected.v32';v['status']='Qualified native DSpark pairing for agent/work/helper sessions and target-prefix preservation when draft state is unavailable. All prior CPU and Vulkan optimizations retained. No new throughput measurement; saved performance controls remain historical. PGO off.';v['agent_drafting_evidence']='docs/inkling2-dspark-work-evidence.json';v['last_measured_native_build']=prior['current_native_build'].copy();v['current_native_build']=prior['current_native_build']|{'source_manifest':e['build']['source_manifest'],'binary_manifest':e['build']['binary_manifest'],'full_qualification':e['verification']['qualification'],'qualified_cases':q['total'],'dspark_agent_pairing':True,'preserve_target_prefix_without_draft':True,'paired_agent_reset':True,'performance_measured_on_this_build':False};by={c['filter']:c for c in q['cases']};v['validation']['binary_sha256']=q['binary_sha256'];v['validation']['cases']=[by[c['filter']]for c in v['validation']['cases']];v['validation']['total']=sum(c['count']for c in v['validation']['cases']);save(selected,v)
save(o/'state.json',{'status':'complete; paired agent drafting selected','evidence':'docs/inkling2-dspark-work-evidence.json','qualified_cases':q['total'],'new_performance_run':False,'running_jobs':False})
manifest={str(p.relative_to(r)):sha(p)for p in sorted(d.rglob('*'))if p.is_file()and p.name!='sha256.json'};save(d/'sha256.json',manifest)
print(json.dumps({'status':e['status'],'qualified_cases':q['total'],'changed_files':changes,'artifact_files':len(manifest),'new_throughput_measurement':False}))
