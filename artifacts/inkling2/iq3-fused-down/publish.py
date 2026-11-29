from pathlib import Path
import json,hashlib,shutil,re,sys,difflib,datetime
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/iq3-fused-down';d=r/'artifacts/inkling2/iq3-fused-down';d.mkdir(exist_ok=True)
read=lambda p:json.loads(p.read_text());h=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n')
selected=sys.argv[1]=='select';arm='candidate'if selected else'control'
rows={a:read(o/'measurement'/a/'result.json')for a in ('control','candidate')}
assert all(v['status']=='passed' for v in rows.values())
assert rows['control']['comparison']['digest']==rows['candidate']['comparison']['digest']
for a in rows:assert all(h(o/a/p)==v for p,v in read(o/a/'binary-sha256.json').items())
assert all(h(r/p)==v for p,v in read(o/arm/'source-sha256.json').items())
assert all(h(r/p)==v for p,v in read(o/arm/'binary-sha256.json').items())
def cp(p,name):
 target=d/name;target.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(p,target)
for name in ['control-build.log','control-build-final.log','candidate-build.log','control-exact.log','control-initial-test-diagnostic.log','protocol.json']:
 cp(o/name,name)
cp(o/'original/docs/inkling2-gsq-selected-evidence.json','previous-selection.json')
cp(o/'turns/01.txt','turns/01.txt');save(d/'prompt-sha256.json',{'turns/01.txt':h(d/'turns/01.txt')})
for suffix in ['run','qualify','freeze','publish']:cp(Path('/tmp/inkling-iq3-fused-down-'+suffix+'.py'),suffix+'.py')
for a in rows:
 for name in ['source-sha256.json','binary-sha256.json']:cp(o/a/name,Path(a)/name)
 shutil.copytree(o/'measurement'/a,d/'measurement'/a,dirs_exist_ok=True)
patch=''
for p in ['src/library/model_runner-llama-mixture_batch_body.adb','tests/src/tests-inkling_cases.adb']:
 before=(o/'original'/p).read_text();after=(r/p).read_text()
 if p.endswith('mixture_batch_body.adb')and not selected:after=before.replace('| Model_Runner.GGUF.Type_Q6_K\n','| Model_Runner.GGUF.Type_Q6_K\n                            | Model_Runner.GGUF.Type_IQ3_S\n')
 patch+=''.join(difflib.unified_diff(before.splitlines(True),after.splitlines(True),fromfile='a/'+p,tofile='b/'+p))
(d/'change.patch').write_text(patch)
shutil.copytree(o/'qualification',d/'qualification',dirs_exist_ok=True)
q=read(o/'qualification/evidence.json');assert q['status']=='passed'and q['total']==96
for c in q['cases']:c['log']=str((d/'qualification'/Path(c['log']).name).relative_to(r))
save(d/'qualification/evidence.json',q)
restored=None
if not selected:
 shutil.copytree(o/'qualification-restored',d/'qualification-restored',dirs_exist_ok=True)
 restored=read(o/'qualification-restored/evidence.json');assert restored['status']=='passed'
 for c in restored['cases']:c['log']=str((d/'qualification-restored'/Path(c['log']).name).relative_to(r))
 save(d/'qualification-restored/evidence.json',restored)
rates={a:{k:float(v['comparison'][k])for k in ['prefill_tok_s','decode_tok_s','first_text_ms']}for a,v in rows.items()}
phases={};io={}
for a in rows:
 text=(o/'measurement'/a/'stderr.log').read_text()+'\n'+(o/'measurement'/a/'stdout.log').read_text()
 phases[a]={m[1]:float(m[2])for m in re.finditer(r'^\s+(NORMALIZING|PROJECTING|ATTENDING|FEEDING|JOINING|READING_OUT)\s+([\d.]+) s',text,re.MULTILINE)}
 timing=(o/'measurement'/a/'time.txt').read_text();io[a]={}
 for key,label in [('major_faults','Major (requiring I/O) page faults'),('file_system_inputs','File system inputs')]:
  m=re.search(re.escape(label)+r':\s*(\d+)',timing)
  if m:io[a][key]=int(m[1])
gain=100*(rates['candidate']['prefill_tok_s']/rates['control']['prefill_tok_s']-1)
original=read(o/'original/docs/inkling2-gsq-selected-evidence.json')
e={'schema':'model_runner.inkling2_iq3_fused_down.v1','status':'passed','selected':selected,
'finished_at':max(v['finished_at']for v in rows.values()),
'change':'Admit IQ3_S to the existing reference expert down path: blockwise exact SiTU while packing 256-value Q8_K inputs, direct mapped down outputs when supported, and the existing buffered fallback otherwise.',
'checkpoint':original['checkpoint'],'qualification':q,'restored_qualification':restored,
'installed_build':arm,'source_manifest':str((d/arm/'source-sha256.json').relative_to(r)),
'source_inputs_verified':len(read(o/arm/'source-sha256.json')),'compiled_source_changes_since_v35':['src/library/model_runner-llama-mixture_batch_body.adb','tests/src/tests-inkling_cases.adb'],
'measurement':rows,'rates':rates,'phase_seconds_prefill_and_decode':phases,'io_counters':io,
'same_output_digest':True,'same_prompt_and_generated_counts':True,'numerical_tolerances_changed':False,
'weight_storage':'Native IQ3_S unchanged; Q4T unchanged; no repacking or weight duplication.',
'protected_kernel_sha256':read(o/arm/'source-sha256.json')['src/library/model_runner-quantization-integers-kernels.adb'],
'prior_optimizations_retained':True,'observed_prefill_change_percent':gain,
'limitations':['One fresh measured session per build in control then candidate order; not a repeatability estimate.',
'Each arm sequentially reads the 11.4 GB weight file outside timing to warm OS cache; no inference warmup and no global cache reset.',
'4K/64 native CPU IQ3_S/Q4T, three loops, int8, eight workers, batch128, drafting off only. No new DSpark, tool-task, Vulkan or 16K/32K speed result.',
'Scope peaks can omit already-shared mapped weights; peak process RSS is reported separately.']}
save(d/'results.json',e);save(r/'docs/inkling2-iq3-fused-down-evidence.json',e)
report=f'''# IQ3_S expert down-path integration

The native CPU comparison measured **{rates['control']['prefill_tok_s']:.2f} → {rates['candidate']['prefill_tok_s']:.2f} tok/s prefill**
and **{rates['control']['decode_tok_s']:.2f} → {rates['candidate']['decode_tok_s']:.2f} tok/s decode**.
Selection: **{'retained'if selected else'not retained'}**. Both builds processed 4,096 new prompt tokens,
generated 64 tokens and produced the same output digest.

| Measurement | Control | Candidate |
|---|---:|---:|
| Prefill tok/s | {rates['control']['prefill_tok_s']:.3f} | {rates['candidate']['prefill_tok_s']:.3f} |
| Decode tok/s | {rates['control']['decode_tok_s']:.3f} | {rates['candidate']['decode_tok_s']:.3f} |
| Feed-forward, prefill plus decode seconds | {phases['control']['FEEDING']:.3f} | {phases['candidate']['FEEDING']:.3f} |
| Major page faults | {io['control']['major_faults']} | {io['candidate']['major_faults']} |
| First text, seconds | {rates['control']['first_text_ms']/1000:.3f} | {rates['candidate']['first_text_ms']/1000:.3f} |
| Peak process RSS, GiB | {rows['control']['peak_process_rss_bytes']/2**30:.3f} | {rows['candidate']['peak_process_rss_bytes']/2**30:.3f} |

The change admits IQ3_S experts to the existing combined down path. Exact
reference SiTU is computed on one 256-value block while preparing its Q8_K
activation input. The native down product writes supported groups directly to
routed output rows. Groups beyond the mapped-product limit keep the existing
buffered fallback. Bias handling, reference rounding, physical weight ownership,
expert order and the output reduction are unchanged. The model weights remain
compressed IQ3_S and retained KV uses Q4T; no checkpoint conversion or weight
expansion is involved.

The control first passed the expanded exact product check. That check compares
whole-row SiTU plus separate packing against blockwise transformation and routed
down output for groups of 1, 3, 8, 16 and 32. It uses nine-block expert rows,
nonzero bounds, sparse destinations and sentinel rows. A 32-member mapped call
is refused without output changes, then its buffered fallback matches. Existing
independent IQ3_S fixtures are still checked. The candidate passed all 96 focused
CPU/Vulkan, generation and agent cases, including scalar-versus-batch logits and
states for IQ3_S experts. An initial test incorrectly expected mapped output for
32 members; its diagnostic is retained, and the test was corrected to check the
existing limit and fallback before enabling the candidate.

The observed prefill change is {gain:.2f}%. This is one paired measurement,
control then candidate, with no confidence interval. Both use eight CPU workers,
batch 128, int8 arithmetic, no weight repacking, context 4,352 and drafting off.
Each arm reads the checkpoint sequentially outside timing to warm the OS file
cache, then runs one fresh full-prompt session with no prompt reuse or inference
warmup. No build, test or other model job runs concurrently. Both honor the
existing host-idle guard with `--wait 5` and a 22 GiB scope with swap disabled.
Scope charging can omit already-shared pages; the table reports process RSS.

All prior v35 improvements and protected integer kernels are retained.
{'The candidate is installed.'if selected else'The production candidate was removed; the expanded passing regression remains.'}
No full release or new full-checkpoint independent conformance result is claimed.
DSpark, autonomous tasks, Vulkan throughput and 16K/32K contexts were not timed.

[Structured evidence](inkling2-iq3-fused-down-evidence.json) and
[prompt, commands, patch, hashes and logs](../artifacts/inkling2/iq3-fused-down/)
retain the experiment. Executables and model weights are excluded.
'''
(r/'docs/inkling2-iq3-fused-down.md').write_text(report)
s=original.copy();s['schema']='model_runner.inkling2_gsq_selected.v36'if selected else original['schema']
s['previous_selection']=str((d/'previous-selection.json').relative_to(r));s['finished_at']=e['finished_at']
s['status']=('v36 retains native IQ3_S expert down activation/packing integration after exact regression and a warmed 4K/64 CPU comparison. All prior CPU/Vulkan and DSpark retry optimizations remain. PGO off.'if selected else 'v35 production retained. IQ3_S fused down candidate evaluated without a measured improvement; expanded exact regression retained. All prior optimizations remain.')
build=dict(original['current_native_build']);build.update(source_manifest=e['source_manifest'],binary_manifest=str((d/arm/'binary-sha256.json').relative_to(r)),full_qualification=str((d/('qualification'if selected else'qualification-restored')/'evidence.json').relative_to(r)),iq3_fused_down=selected,expanded_iq3_activation_down_regressions=True,performance_measured_on_this_build=True,measurement_kind='Warmed 4K/64 native CPU IQ3_S/Q4T, no drafting; one fresh run per build.')
s['current_native_build']=build;s['last_measured_native_build']=build;s['last_measured_raw_speed_build']=build
s['prior_plain_measurement']=original['current_plain_measurement'];s['current_plain_measurement']=rows[arm]
s['measurement_correspondence']='current_native_build and current_plain_measurement identify the '+arm+' of the IQ3_S expert down-path comparison. Prior /work, DSpark and Vulkan measurements keep their own provenance.'
s['iq3_fused_down_evidence']='docs/inkling2-iq3-fused-down-evidence.json'
save(r/'docs/inkling2-gsq-selected-evidence.json',s)
save(d/'checksums.json',{str(p.relative_to(d)):h(p)for p in sorted(d.rglob('*'))if p.is_file()and p.name!='checksums.json'})
print(json.dumps({'selected':selected,'rates':rates,'phases':phases,'prefill_change_percent':gain},indent=2))
