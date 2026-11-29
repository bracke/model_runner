from pathlib import Path
import json,hashlib,shutil,re,difflib,tarfile,datetime
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-query';d=r/'artifacts/inkling2/vulkan-query';load=lambda p:json.loads(p.read_text());save=lambda p,x:p.write_text(json.dumps(x,indent=2)+'\n');sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
a=load(o/'before/baseline-long.json');b=load(o/'candidate-long.json');q=load(o/'qualification/evidence.json');assert a['status']==b['status']=='passed';assert a['prompt_tokens']==b['prompt_tokens']==2048 and a['generated_tokens']==b['generated_tokens']==64 and a['digest']==b['digest'];assert a['command'][a['command'].index('speed'):]==b['command'][b['command'].index('speed'):];assert q['status']=='passed'and q['total']==80 and q['binary_sha256']==b['binary_sha256']
base=load(o/'before/source-sha256.json');current=load(o/'candidate/source-sha256.json');assert all(sha(r/n)==h for n,h in current.items());bins=load(o/'candidate/binary-sha256.json');assert bins['tests/bin/tests']==b['binary_sha256'] and all(sha(r/n)==h for n,h in bins.items())
for v,folder in [(a,r/'artifacts/inkling2/vulkan-rows'),(b,o)]:
 s=(folder/'candidate-long.stderr').read_text();t=(folder/'candidate-long.time').read_text();m=re.search(r'; ([0-9.]+) s wall -- ([0-9.]+) s evaluating.*? and ([0-9.]+) s generating',s);assert m
 v.update(wall_s=float(m[1]),prefill_s=float(m[2]),decode_s=float(m[3]),load_s=float(re.search(r'loading took ([0-9.]+) s',s)[1]));rss=re.search(r'Maximum resident set size \(kbytes\):\s+(\d+)',t);v['peak_process_rss_bytes']=int(rss[1])*1024 if rss else None
assert b['prefill_tok_s']>a['prefill_tok_s'] and b['wall_s']<a['wall_s'],('No intended prefill/end-to-end improvement; do not publish selection',a,b)
changes=[n for n,h in current.items()if h!=base[n]];assert len(changes)==8,changes
proof=(o/'pipeline-proof.log').read_text();seen=[]
for section in proof.split('REFERENCE_QUERY_TILE_CALL')[1:]:
 vals=re.findall(r'\$\d+ = ([^\n]+)',section)
 if len(vals)>=6 and vals[0]=='128'and vals[2]=='10':
  addresses=[int(re.search(r'0x([0-9a-f]+)',v)[1],16)for v in vals[3:6]];assert all(addresses)and addresses[1]!=addresses[2];seen.append({'count':128,'format':vals[1],'rows':10,'new_module_and_pipeline_nonnull':True,'legacy_pipeline_distinct':True})
assert len(seen)==5 and'suite: passed'in proof;d.mkdir(exist_ok=True)
patch=[]
for n in changes:
 old=o/'before'/n;assert sha(old)==base[n],n
 patch.extend(difflib.unified_diff(old.read_text().splitlines(True),(r/n).read_text().splitlines(True),fromfile='a/'+n,tofile='b/'+n))
(d/'candidate.patch').write_text(''.join(patch));save(d/'baseline-long.json',a);save(d/'candidate-long.json',b);save(d/'pipeline-proof.json',{'status':'passed','native_dispatch_cases':seen,'method':'GDB reads live native module/pipeline handles and direct native product count/format/row shapes. Frozen dispatch selects four-query workgroups for these eligible reference-integer products; the device API has no CPU computation fallback.'})
for old,new in [('before/source-sha256.json','task-start-source-sha256.json'),('candidate/source-sha256.json','source-sha256.json'),('candidate/binary-sha256.json','binary-sha256.json'),('candidate/integrity.json','integrity.json'),('before/selected-evidence.json','previous-selected-evidence.json'),('shaders/generation.json','shader-generation.json'),('shaders/compiler.json','shader-compiler.json')]:shutil.copy2(o/old,d/new)
for ext in ['stderr','stdout','time']:
 shutil.copy2(o/('candidate-long.'+ext),d/('candidate-long.'+ext));shutil.copy2(r/'artifacts/inkling2/vulkan-rows'/('candidate-long.'+ext),d/('baseline-long.'+ext))
for n in ['integer-regression.log','pipeline-proof.log','tests-build.log','shader-generation.log']:shutil.copy2(o/n,d/n)
qd=d/'qualification';qd.mkdir(exist_ok=True)
for p in(o/'qualification').iterdir():shutil.copy2(p,qd/p.name)
for c in q['cases']:c['log']=str((qd/Path(c['log']).name).relative_to(r))
save(qd/'evidence.json',q)
methods=d/'methods';methods.mkdir(exist_ok=True)
for n in ['inkling-vulkan-query-shaders.py','inkling-vulkan-query-qualify.py','inkling-vulkan-query-measure.py','inkling-vulkan-query-publish.py','inkling-vulkan-query-proof.gdb']:shutil.copy2(Path('/tmp')/n,methods/n)
for label,manifest in [('before',base),('candidate',current)]:
 with tarfile.open(o/(label+'-source.tar.gz'),'w:gz')as archive:
  for n,h in manifest.items():
   p=r/n
   if sha(p)!=h:p=o/'before'/n
   assert sha(p)==h,(label,n)
   archive.add(p,arcname=n,recursive=False)
gain={k:100*(b[k]/a[k]-1)for k in ['prefill_tok_s','decode_tok_s']};integrity=load(d/'integrity.json');g=load(d/'shader-generation.json');assert sum(x['new']for x in g)==1 and all(x['new']or x['before_sha256']==x['sha256']for x in g)
e={'schema':'model_runner.inkling2_vulkan_query.v1','status':'qualified; native four-query quantized projection selected','finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'checkpoint':load(d/'previous-selected-evidence.json')['checkpoint'],'configuration':{'weights':'GSQ-RCO IQ3_S','kv_cache':'Q4T','loops':3,'backend':'native Vulkan/RADV','device_budget_bytes':12*2**30,'scope_memory_bytes':20*2**30,'swap_bytes':0,'threads':8,'batch':128,'context':2304,'arithmetic':'int8','repack':'none','pgo':'off'},'implementation':['Fixed QUERY_TILE=4 compilation of the existing native reference-integer product source. Each decoded physical weight word is reused for up to four queries.','Retain each query\'s original eight ordered FP32 FMA streams and final folds; Q4_K minimum streams and Q5_K integer-bias folding stay reference-exact. Q6_K input-sum correction stays integer-exact.','Select only eligible Q4_K/Q5_K/Q6_K/Q5_0/Q8_0 reference products with count>=4 and an available pipeline. Rounded-activation packing, buffers, GSQ expert kernels and single-token kernels are unchanged.','Partial query tiles guard activation reads and result writes; partial matrix-row groups keep the same bounds. Optional module/pipeline allocation and cleanup use the existing native engine.'],'measurements':{'saved_control':a,'candidate':b},'single_sample_tok_s_change_percent':gain,'verification':integrity|{'qualification':str((qd/'evidence.json').relative_to(r)),'pipeline_proof':str((d/'pipeline-proof.json').relative_to(r)),'real_generation':'Same 64-output-token digest as the saved native engine. This is not an independent full-checkpoint conformance run.','shader_toolchain':'Existing installed glslang16.6.0 supports the original integer-dot extension; compiler hash/version/commands recorded. No new build infrastructure or inference runtime.'},'build':{'source_manifest':str((d/'source-sha256.json').relative_to(r)),'binary_manifest':str((d/'binary-sha256.json').relative_to(r)),'changed_inputs':changes,'patch':str((d/'candidate.patch').relative_to(r)),'shader_recipe':'compile-shaders.sh','full_local_source_snapshots':['artifacts/inkling2/obj/gsq-vulkan-query/before-source.tar.gz','artifacts/inkling2/obj/gsq-vulkan-query/candidate-source.tar.gz']},'selection':'Retain the measured GPU prompt-processing improvement. CPU recommendation is unchanged; no fresh matched CPU speed run.','limitations':['One candidate warmup and one measured 2048/64 pass compared with the saved previous 2048/64 measurement; no baseline rerun, confidence interval or repeatability claim.','No single-token kernel change; any decode-rate difference is an observed sample, not isolated evidence of a decode optimization.','All163previous SPIR-V variants stay byte-identical; source-declared query accumulators/shared reduction arrays grow only inside the new workgroup. No persistent tensor buffer or floating weight expansion.','RSS and the device budget are different quantities on a shared-memory GPU. No16K/32K speed claim, new independent full-checkpoint suite, coding benchmark or full release verification.']}
save(r/'docs/inkling2-vulkan-query-evidence.json',e)
report=f'''# Native Vulkan projection batching

The IQ3_S/Q4T decoder can reuse native quantized weight decoding across four
prompt tokens. The new fixed shader keeps the existing engine, rounded-input
buffers, model/session ownership and physical weight cache. All163previous
SPIR-V variants are byte-identical; single-token and GSQ expert kernels remain.

## Measured comparison

| Same2048-token prompt and64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | {a['prefill_tok_s']:.2f} | {b['prefill_tok_s']:.2f} |
| Decode, tok/s | {a['decode_tok_s']:.2f} | {b['decode_tok_s']:.2f} |
| Measured prefill plus decode, s | {a['wall_s']:.3f} | {b['wall_s']:.3f} |
| Reported model loading, s | {a['load_s']:.3f} | {b['load_s']:.3f} |

The single-sample changes are {gain['prefill_tok_s']:+.1f}% prefill and
{gain['decode_tok_s']:+.1f}% decode. Both produced digest`{b['digest']}`.
The control is the saved previous one-row-attention measurement; it was not
run again. The candidate uses one internal warmup and one measured pass.
Both use eight threads, batch128, integer activations, context2304, no
repacking or drafting, a12GiB device budget and the existing20GiB process
scope with swap disabled. Timeline capture is off. This is one observed
comparison without confidence intervals. Decode uses its original kernel;
its rate difference is not evidence of a separate decode optimization.

## Implementation

The previous reference-integer shader gives one query its own workgroup.
The added`QUERY_TILE=4` variant decodes each weight word once and applies it
to up to four queries. Every query retains the original eight FP32 FMA
streams, block order and final fold. Q4_K's four minimum streams, Q5_K's
ordered integer bias fold and Q6_K's integer offset correction preserve their
reference arithmetic. No floating weight expansion is used.

The native sequence dispatcher selects it only for Q4_K, Q5_K, Q6_K, Q5_0 and
Q8_0 reference products with at least four queries and an available pipeline.
The Y dispatch dimension rounds up by four; guards protect both activation
reads and outputs in the last partial tile. The original matrix-row bounds
remain. Optional allocation failures retain the original native pipeline.
Module and pipeline ownership/cleanup stay in the existing device engine.
The model's IQ3_S experts, Q4T cache and three loop visits are unchanged.

Shader generation uses the existing installed glslang16.6.0 and repository
shader writer, with the recipe recorded in`compile-shaders.sh`. The added
workgroup uses bounded local query accumulators and shared reduction arrays;
no persistent tensor workspace, new device feature or runtime is introduced.

## Verification and limits

All80focused registered AUnit checks passed. The native integer test compares
exact bits against the protected independent scalar lane implementation using
unchanged independently generated quantization fixtures. It covers five
formats, counts1..17, additional4/5/7/8/9/16/17/31/32/33/63/64/65/127/128
query boundaries, matrix row groups of2and10, mixed/grouped products, zero
and signed-zero inputs, ties and extreme scales. Unrequested output tails
remain untouched. The original CPU integer-kernel source and254original
fixture files are unchanged; production binaries have no profile runtime.

A debugger-only native test records a non-null distinct four-query pipeline
for128-token,10-row calls in every supported format. The regular device API
has no CPU-computation fallback. Full-model comparison retains all64output
 tokens and their digest. Optional external-checkpoint suites require their
existing environment; no new independent full-checkpoint conformance,
coding-quality benchmark or full release verification is claimed.

CPU remains the recommended backend based on prior evidence; it was not timed
again here. Reported process RSS does not include all driver allocations on
this shared-memory GPU. See [the evidence](inkling2-vulkan-query-evidence.json)
and [patch, logs and methods](../artifacts/inkling2/vulkan-query/).
'''
for old,new in [('All163previous','All 163 previous'),('Same2048','Same 2048'),('and64','and 64'),('digest`','digest `'),('batch128','batch 128'),('context2304','context 2304'),('a12GiB','a 12 GiB'),('existing20GiB','existing 20 GiB'),('added`','added `'),('glslang16.6.0','glslang 16.6.0'),('in`','in `'),('All80focused','All 80 focused'),('counts1..17','counts 1..17'),('additional4/','additional 4/'),('of2and10','of 2 and 10'),('and254original','and 254 original'),('for128-token,10-row','for 128-token, 10-row'),('all64output\n tokens','all 64 output\ntokens')]:report=report.replace(old,new)
(r/'docs/inkling2-vulkan-query.md').write_text(report)
p=r/'docs/inference-api.md';s=p.read_text();key='[the one-row implementation and comparison](inkling2-vulkan-rows.md).';assert key in s;s=s.replace(key,key+'\nEligible native reference-integer Q4_K/Q5_K/Q6_K/Q5_0/Q8_0 products can reuse\nweight decoding across four prompt queries. Per-query accumulation order,\ninput packing and the original fallback kernels are preserved. See\n[the GPU projection batching comparison](inkling2-vulkan-query.md).');p.write_text(s)
p=r/'docs/inkling2-gsq-selected-evidence.json';v=load(p);v['schema']='model_runner.inkling2_gsq_selected.v20';v['status']='Native IQ3_S/Q4T release adds four-query Vulkan reference-integer projection batching; prior one-row attention, expert residency and generation policy retained. CPU recommendation unchanged; PGO off.';v['vulkan_query_evaluation']='docs/inkling2-vulkan-query-evidence.json';v['current_vulkan_measurement']=b;v['current_native_build']={'source_manifest':str((d/'source-sha256.json').relative_to(r)),'binary_manifest':str((d/'binary-sha256.json').relative_to(r)),'full_qualification':str((qd/'evidence.json').relative_to(r)),'qualified_cases':80,'selected_query_tile':8,'native_reference_query_tile':4,'hashed_plain_interval_tokens':256,'additional_checkpoint_slots':0};by={c['filter']:c for c in q['cases']};v['validation']['binary_sha256']=q['binary_sha256'];v['validation']['cases']=[by[c['filter']]for c in v['validation']['cases']];save(p,v)
save(o/'state.json',{'status':'complete; four-query native GPU projections selected','evidence':'docs/inkling2-vulkan-query-evidence.json','qualified_cases':80,'output_digest_matches':True,'running_jobs':False})
print(json.dumps({'status':'published','baseline_prefill_tok_s':a['prefill_tok_s'],'prefill_tok_s':b['prefill_tok_s'],'baseline_decode_tok_s':a['decode_tok_s'],'decode_tok_s':b['decode_tok_s'],'single_sample_change_percent':gain,'digest':b['digest']}))
