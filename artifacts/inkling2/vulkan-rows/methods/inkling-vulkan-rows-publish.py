from pathlib import Path
import json,hashlib,shutil,re,difflib,tarfile,datetime
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-rows';d=r/'artifacts/inkling2/vulkan-rows';load=lambda p:json.loads(p.read_text());save=lambda p,x:p.write_text(json.dumps(x,indent=2)+'\n');sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
a=load(o/'before/baseline-long.json');b=load(o/'candidate-long.json');q=load(o/'qualification/evidence.json');assert a['status']==b['status']=='passed';assert a['prompt_tokens']==b['prompt_tokens']==2048 and a['generated_tokens']==b['generated_tokens']==64 and a['digest']==b['digest'];assert a['command'][a['command'].index('speed'):]==b['command'][b['command'].index('speed'):];assert q['status']=='passed'and q['total']==80 and q['binary_sha256']==b['binary_sha256']
base=load(o/'before/source-sha256.json');current=load(o/'candidate/source-sha256.json');assert all(sha(r/n)==h for n,h in current.items());bins=load(o/'candidate/binary-sha256.json');assert bins['tests/bin/tests']==b['binary_sha256'] and all(sha(r/n)==h for n,h in bins.items())
for v,label,folder in [(a,'baseline-long',r/'artifacts/inkling2/vulkan-resident'),(b,'candidate-long',o)]:
 s=(folder/('final-long.stderr'if label=='baseline-long'else label+'.stderr')).read_text();t=(folder/('final-long.time'if label=='baseline-long'else label+'.time')).read_text();m=re.search(r'; ([0-9.]+) s wall -- ([0-9.]+) s evaluating.*? and ([0-9.]+) s generating',s);assert m
 v.update(wall_s=float(m[1]),prefill_s=float(m[2]),decode_s=float(m[3]),load_s=float(re.search(r'loading took ([0-9.]+) s',s)[1]));rss=re.search(r'Maximum resident set size \(kbytes\):\s+(\d+)',t);v['peak_process_rss_bytes']=int(rss[1])*1024 if rss else None
assert b['decode_tok_s']>a['decode_tok_s'] and b['wall_s']<a['wall_s'],('No end-to-end speed improvement; do not publish selection',a,b)
changes=[n for n,h in current.items()if h!=base[n]];assert len(changes)==9,changes
proof=(o/'fixed-pipeline-proof.log').read_text();rows=[]
for section in proof.split('FIXED_ROW_PIPELINE_HANDLES')[1:]:
 vals=re.findall(r'\$\d+ = ([^\n]+)',section)
 if len(vals)>=7 and vals[:3]==['1','3','7000']:
  addresses=[int(re.search(r'0x([0-9a-f]+)',v)[1],16)for v in vals[3:6]]
  assert all(addresses)and addresses[1]!=addresses[2]and vals[6]=='false';rows.append({'positions':1,'group_size':3,'relative_at':7000,'one_row_shader_and_pipeline_nonnull':True,'generic_pipeline_distinct':True,'plain_packing':False})
assert len(rows)>=4 and 'suite: passed'in proof;d.mkdir(exist_ok=True)
patch=[]
for n in changes:
 old=o/'before'/n;assert sha(old)==base[n],n
 patch.extend(difflib.unified_diff(old.read_text().splitlines(True),(r/n).read_text().splitlines(True),fromfile='a/'+n,tofile='b/'+n))
(d/'candidate.patch').write_text(''.join(patch));save(d/'baseline-long.json',a);save(d/'candidate-long.json',b);save(d/'pipeline-proof.json',{'status':'passed','valid_one_row_relative_calls':rows,'method':'GDB reads live native backend engine shader/pipeline handles and direct-call shapes. The frozen selector chooses the distinct pipeline only for relative attention with Queries*Bundle=1 and subgroup packing. The native test has no CPU implementation fallback.'})
for old,new in [('before/source-sha256.json','task-start-source-sha256.json'),('candidate/source-sha256.json','source-sha256.json'),('candidate/binary-sha256.json','binary-sha256.json'),('candidate/integrity.json','integrity.json'),('before/selected-evidence.json','previous-selected-evidence.json'),('fixed-shaders/generation.json','shader-generation.json')]:shutil.copy2(o/old,d/new)
for ext in ['stderr','stdout','time']:
 shutil.copy2(o/('candidate-long.'+ext),d/('candidate-long.'+ext));shutil.copy2(r/'artifacts/inkling2/vulkan-resident'/('final-long.'+ext),d/('baseline-long.'+ext))
for n in ['fixed-regression.log','fixed-pipeline-proof.log','fixed-tests-build.log','fixed-shader-generation.log']:shutil.copy2(o/n,d/n)
shutil.copy2(o/'rejected-spec-constant/regression.log',d/'rejected-spec-constant.log')
qd=d/'qualification';qd.mkdir(exist_ok=True)
for p in(o/'qualification').iterdir():shutil.copy2(p,qd/p.name)
for c in q['cases']:c['log']=str((qd/Path(c['log']).name).relative_to(r))
save(qd/'evidence.json',q)
methods=d/'methods';methods.mkdir(exist_ok=True)
for n in ['inkling-vulkan-rows-fixed-shaders.py','inkling-vulkan-rows-qualify.py','inkling-vulkan-rows-measure.py','inkling-vulkan-rows-publish.py','inkling-vulkan-rows-proof.gdb']:shutil.copy2(Path('/tmp')/n,methods/n)
for label,manifest in [('before',base),('candidate',current)]:
 with tarfile.open(o/(label+'-source.tar.gz'),'w:gz')as archive:
  for n,h in manifest.items():
   p=r/n
   if sha(p)!=h:p=o/'before'/n
   assert sha(p)==h,(label,n)
   archive.add(p,arcname=n,recursive=False)
gain={k:100*(b[k]/a[k]-1)for k in ['prefill_tok_s','decode_tok_s']};integrity=load(d/'integrity.json');g=load(d/'shader-generation.json');assert sum(x['new']for x in g)==1 and all(x['new']or x['before_sha256']==x['sha256']for x in g)
e={'schema':'model_runner.inkling2_vulkan_rows.v1','status':'qualified; fixed one-row packed relative attention selected','finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'checkpoint':load(d/'previous-selected-evidence.json')['checkpoint'],'configuration':{'weights':'GSQ-RCO IQ3_S','kv_cache':'Q4T','loops':3,'backend':'native Vulkan/RADV','device_budget_bytes':12*2**30,'scope_memory_bytes':20*2**30,'swap_bytes':0,'threads':8,'batch':128,'context':2304,'arithmetic':'int8','repack':'none','pgo':'off'},'implementation':['Add a fixed ROW_ROOM=1 subgroup compilation of the existing packed attention source, selected only when relative metadata exists and Queries*Bundle=1. Generic/plain fallbacks and batch geometry remain.','Use the same selection in direct and recorded attention. Create and release the optional shader module/pipeline through the existing native engine lifecycle.','Source-declared workgroup shared arrays shrink from 14 KiB to 1.75 KiB; per-row dot products, reductions, exponentials, cache coordinates and chronological value accumulation are unchanged. No new persistent tensor buffers, GPU feature or runtime.'],'measurements':{'saved_control':a,'candidate':b},'single_sample_tok_s_change_percent':gain,'verification':integrity|{'qualification':str((qd/'evidence.json').relative_to(r)),'pipeline_proof':str((d/'pipeline-proof.json').relative_to(r)),'scalar_equation':'Unchanged independent two-key relative-bias/sink equation matches the fixed pipeline.','wide_comparison':'1536 values match generic eight-row bits: nonzero D=128 packed data, group size 3, 129 cached cells, global/local window, origin0/origin97; recorded and standalone results match.','real_generation':'Same 64-output-token digest as the previously saved native engine. This comparison is not an independent full-checkpoint conformance test.'},'rejected_prototype':{'form':'Vulkan specialization constant replacing workspace row count','reason':'Failed the unchanged scalar equation: actual1.12435 versus expected0.772780. Removed before model timing. No tolerance changed. The retained fixed variant leaves all162original SPIR-V variants byte-identical.','log':str((d/'rejected-spec-constant.log').relative_to(r))},'build':{'source_manifest':str((d/'source-sha256.json').relative_to(r)),'binary_manifest':str((d/'binary-sha256.json').relative_to(r)),'changed_inputs':changes,'patch':str((d/'candidate.patch').relative_to(r)),'shader_recipe':'compile-shaders.sh','full_local_source_snapshots':['artifacts/inkling2/obj/gsq-vulkan-rows/before-source.tar.gz','artifacts/inkling2/obj/gsq-vulkan-rows/candidate-source.tar.gz']},'selection':'Retain the measured native GPU improvement. CPU recommendation remains unchanged; no fresh matched CPU speed run.','limitations':['One candidate warmup and one measured 2048/64 pass compared with the saved previous 2048/64 measurement; no baseline rerun, confidence interval or repeatability claim.','Shared-memory sizes describe source declarations; driver register counts and occupancy were not measured.','RSS and the device budget are different quantities on a shared-memory GPU. No16K/32K speed claim, new independent full-checkpoint suite, coding benchmark or full release verification.']}
save(r/'docs/inkling2-vulkan-rows-evidence.json',e)
report=f'''# One-row native Vulkan relative attention

The native IQ3_S/Q4T Vulkan decoder uses a fixed one-row packed-attention
compilation when its existing dispatch has one query/head row. All162original
SPIR-V variants stay byte-identical. IQ3_S weights, Q4T cache, three loops,
context limit, expert residency and execution geometry are preserved.

## Measured comparison

| Same2048-token prompt and64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | {a['prefill_tok_s']:.2f} | {b['prefill_tok_s']:.2f} |
| Decode, tok/s | {a['decode_tok_s']:.2f} | {b['decode_tok_s']:.2f} |
| Measured prefill plus decode, s | {a['wall_s']:.3f} | {b['wall_s']:.3f} |
| Reported model loading, s | {a['load_s']:.3f} | {b['load_s']:.3f} |

The single-sample changes are {gain['prefill_tok_s']:+.1f}% prefill and
{gain['decode_tok_s']:+.1f}% decode. Both produced digest`{b['digest']}`.
The control is the saved previous resident-expert measurement; it was not run
again. The candidate uses one internal warmup and one measured pass. Both
have eight threads, batch128, integer activations, context2304, no repacking,
no drafting, a12GiB device budget and the existing20GiB process scope with
swap disabled. Timeline capture is off, so no extra campaign is triggered.
This establishes one observed comparison, without confidence intervals.

## Implementation

Inkling's group of three heads currently dispatches one head per workgroup.
The generic packed kernel reserves eight rows and runs reductions for all
eight. The fixed compilation bounds those arrays and loops to one row while
retaining the per-row arithmetic and all cached positions. Source-declared
workgroup shared arrays shrink from14KiB to1.75KiB. Actual driver register
counts and occupancy are not claimed.

The engine selects the optional pipeline only for relative attention with
`Queries*Bundle=1` and subgroup packing. The same guard applies to direct
attention and recorded sequences. Other dispatches retain their original
compiled kernels. Module and pipeline creation, failure fallback and cleanup
use the existing device engine. No persistent tensor workspace, weight
expansion, KV sharing or external model runtime is added.

A Vulkan specialization-constant prototype failed the unchanged independent
scalar equation before model benchmarking and was removed. The retained
fixed shader passes that equation and keeps every original SPIR-V byte.
No numerical acceptance bound or original fixture was changed.

## Verification and limits

All80focused registered AUnit checks passed. The expanded packed relative
attention test covers nonzero128-wide keys/values, three grouped heads,
129cached positions, multiple tiles and partial tiles, global/local windows,
shifted origins, direct calls and recorded sequences. All1536comparison
values match generic eight-row results bit-for-bit. The original absolute
`1e-6` bound is unchanged. A debugger-only check records a non-null distinct
one-row pipeline on valid relative-attention call shapes with subgroup
packing enabled. The protected CPU integer kernel and254original fixtures
are unchanged, and production binaries contain no profile-generation runtime.

Optional external-checkpoint suites require their existing environment
settings. No new full-checkpoint independent conformance, coding-quality
benchmark or full release-gate run is claimed. CPU remains the recommended
backend based on its previous evidence; it was not measured again here.
Reported process RSS does not account for all shared-memory driver allocations.

See [the evidence](inkling2-vulkan-rows-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-rows/).
'''
for old,new in [('All162original','All 162 original'),('Same2048','Same 2048'),('and64','and 64'),('digest`','digest `'),('batch128','batch 128'),('context2304','context 2304'),('a12GiB','a 12 GiB'),('existing20GiB','existing 20 GiB'),('from14KiB','from 14 KiB'),('to1.75KiB','to 1.75 KiB'),('All80focused','All 80 focused'),('nonzero128','nonzero 128'),('129cached','129 cached'),('All1536comparison','All 1,536 comparison'),('and254original','and 254 original')]:report=report.replace(old,new)
(r/'docs/inkling2-vulkan-rows.md').write_text(report)
p=r/'docs/inference-api.md';s=p.read_text();key='[the GPU implementation and measured comparison](inkling2-vulkan-resident.md).';assert key in s;s=s.replace(key,key+'\nRelative attention with one query/head row can use a fixed one-row subgroup\npipeline through the existing direct and recorded paths. The generic kernels,\nKV layout and per-row arithmetic remain unchanged. See\n[the one-row implementation and comparison](inkling2-vulkan-rows.md).');p.write_text(s)
p=r/'docs/inkling2-gsq-selected-evidence.json';v=load(p);v['schema']='model_runner.inkling2_gsq_selected.v19';v['status']='Native IQ3_S/Q4T release adds a fixed one-row Vulkan relative-attention pipeline; prior expert residency and generation policy retained. CPU recommendation unchanged; PGO off.';v['vulkan_rows_evaluation']='docs/inkling2-vulkan-rows-evidence.json';v['current_vulkan_measurement']=b;v['current_native_build']={'source_manifest':str((d/'source-sha256.json').relative_to(r)),'binary_manifest':str((d/'binary-sha256.json').relative_to(r)),'full_qualification':str((qd/'evidence.json').relative_to(r)),'qualified_cases':80,'selected_query_tile':8,'hashed_plain_interval_tokens':256,'additional_checkpoint_slots':0};by={c['filter']:c for c in q['cases']};v['validation']['binary_sha256']=q['binary_sha256'];v['validation']['cases']=[by[c['filter']]for c in v['validation']['cases']];save(p,v)
save(o/'state.json',{'status':'complete; fixed one-row GPU attention selected','evidence':'docs/inkling2-vulkan-rows-evidence.json','qualified_cases':80,'output_digest_matches':True,'running_jobs':False})
print(json.dumps({'status':'published','baseline_decode_tok_s':a['decode_tok_s'],'decode_tok_s':b['decode_tok_s'],'baseline_prefill_tok_s':a['prefill_tok_s'],'prefill_tok_s':b['prefill_tok_s'],'single_sample_change_percent':gain,'digest':b['digest']}))
