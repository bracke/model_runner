from pathlib import Path
import json,hashlib,shutil,difflib,datetime,re,tarfile,subprocess
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-resident';d=r/'artifacts/inkling2/vulkan-resident';d.mkdir(exist_ok=True)
load=lambda p:json.loads(p.read_text());save=lambda p,x:p.write_text(json.dumps(x,indent=2)+'\n');sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
a=load(o/'baseline-long.json');b=load(o/'final-long.json');q=load(o/'qualification/evidence.json');assert a['status']==b['status']=='passed';assert a['prompt_tokens']==b['prompt_tokens']==2048 and a['generated_tokens']==b['generated_tokens']==64 and a['digest']==b['digest'];assert a['command'][a['command'].index('speed'):]==b['command'][b['command'].index('speed'):];assert q['status']=='passed'and q['total']==80 and q['binary_sha256']==b['binary_sha256']
base=load(o/'before/source-sha256.json');current=load(o/'final/source-sha256.json');assert all(sha(r/n)==h for n,h in current.items());bins=load(o/'final/binary-sha256.json');assert bins['tests/bin/tests']==b['binary_sha256'] and all(sha(r/n)==h for n,h in bins.items())
changes=[n for n,h in current.items()if h!=base[n]];assert len(changes)==6,changes
patch=[]
for n in changes:
 old=o/'before'/n;assert sha(old)==base[n],n
 patch.extend(difflib.unified_diff(old.read_text().splitlines(True),(r/n).read_text().splitlines(True),fromfile='a/'+n,tofile='b/'+n))
(d/'candidate.patch').write_text(''.join(patch))
for old,new in [('before/source-sha256.json','task-start-source-sha256.json'),('final/source-sha256.json','source-sha256.json'),('final/binary-sha256.json','binary-sha256.json'),('final/integrity.json','integrity.json'),('before/selected-evidence.json','previous-selected-evidence.json'),('grid-word-equivalence.json','grid-word-equivalence.json'),('grid-shaders/generation.json','shader-generation.json'),('vulkan-summary.txt','vulkan-summary.txt')]:shutil.copy2(o/old,d/new)
for name in ['resident-12g','candidate-12g','baseline-long','final-long']:
 for ext in ['json','stderr','stdout','time']:shutil.copy2(o/(name+'.'+ext),d/(name+'.'+ext))
for n in ['fused-layout-red-regression.log','resident-regression.log','grid-tests-build.log','final-tests-build.log','grid-fixtures.log','grid-experts.log','grid-residency.log']:shutil.copy2(o/n,d/n)
qd=d/'qualification';qd.mkdir(exist_ok=True)
for p in(o/'qualification').iterdir():shutil.copy2(p,qd/p.name)
for case in q['cases']:case['log']=str((qd/Path(case['log']).name).relative_to(r))
save(qd/'evidence.json',q)
m=d/'methods';m.mkdir(exist_ok=True)
for n in ['inkling-vulkan-resident-measure.py','inkling-vulkan-resident-qualify.py','inkling-vulkan-grid-shaders.py','inkling-vulkan-grid-equivalence.py','inkling-vulkan-grid-build.py','inkling-vulkan-resident-publish.py']:shutil.copy2(Path('/tmp')/n,m/n)
# Full snapshots stay outside Git beside the frozen native binaries.
for label,manifest in [('before',base),('final',current)]:
 with tarfile.open(o/(label+'-source.tar.gz'),'w:gz')as archive:
  for n,h in manifest.items():
   p=r/n
   if sha(p)!=h:p=o/'before'/n
   assert sha(p)==h,(label,n)
   archive.add(p,arcname=n,recursive=False)
for label in ['baseline-long','final-long']:
 v=load(d/(label+'.json'));s=(d/(label+'.stderr')).read_text();t=(d/(label+'.time')).read_text();match=re.search(r'; ([0-9.]+) s wall -- ([0-9.]+) s evaluating.*? and ([0-9.]+) s generating',s);assert match
 v.update(wall_s=float(match[1]),prefill_s=float(match[2]),decode_s=float(match[3]));v['load_s']=float(re.search(r'loading took ([0-9.]+) s',s)[1]);v['load_plus_measured_wall_s']=v['load_s']+v['wall_s'];rss=re.search(r'Maximum resident set size \(kbytes\):\s+(\d+)',t);v['peak_process_rss_bytes']=int(rss[1])*1024 if rss else None;save(d/(label+'.json'),v)
a=load(d/'baseline-long.json');b=load(d/'final-long.json');gain={k:100*(b[k]/a[k]-1)for k in ['prefill_tok_s','decode_tok_s']};assert b['decode_tok_s']>a['decode_tok_s'] and b['prefill_tok_s']>=a['prefill_tok_s'] and b['wall_s']<a['wall_s'];integrity=load(d/'integrity.json');g=load(d/'shader-generation.json');assert sum(x['recompiled']for x in g)==1 and all(x['recompiled']or x['before_sha256']==x['sha256']for x in g)
e={'schema':'model_runner.inkling2_vulkan_resident.v1','status':'qualified; measured native Vulkan improvement','finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'checkpoint':load(d/'previous-selected-evidence.json')['checkpoint'],'configuration':{'weights':'GSQ-RCO IQ3_S','cache':'Q4T','loops':3,'backend':'native Vulkan/RADV','device_budget_bytes':12*2**30,'process_scope_bytes':20*2**30,'swap_bytes':0,'threads':8,'batch':128,'arithmetic':'int8','repack':'none','pgo':'off'},'changes':['Preload physical gate/up/down expert slices through the existing bounded device cache. Both fused gate/up and separate tensor layouts are supported; logical visits reuse the same views.','Use existing exact reference SiTU/MoE device sequences for resident decode and common ordered expert routes. Ordinary prefill retains its existing product path and split CPU placement.','Decode each aligned IQ3 grid word and sign mask once for four weights. Integer products, FP32 FMA streams and the ordered binary64 final fold are unchanged. No new Vulkan feature or runtime dependency.'],'measurements':{'control':a,'candidate':b},'single_sample_tok_s_change_percent':gain,'load_tradeoff':{'control_s':a['load_s'],'candidate_s':b['load_s'],'control_load_plus_measured_wall_s':a['load_plus_measured_wall_s'],'candidate_load_plus_measured_wall_s':b['load_plus_measured_wall_s'],'decision':'Extra up-front admission of physical expert views increases measured loading. Retain for persistent loaded-model sessions; this64-output invocation including load is slightly slower. Load figures are single samples, not a controlled disk-cache study.'},'short_prototype':{'baseline':'artifacts/inkling2/vulkan-resident/resident-12g.json','candidate':'artifacts/inkling2/vulkan-resident/candidate-12g.json','decision':'Reject unrestricted resident grouped prefill: 10.38 to7.17 tok/s despite decode3.60 to3.84. Final ordinary prefill retains its former path. Timeline diagnostics also invoke an automatic second verification campaign; long comparison omits timeline and runs only standard round0 warmup plus one measured pass.'},'verification':integrity|{'qualification':str((qd/'evidence.json').relative_to(r)),'grid_quad_cases':393216,'grid_weight_cases':1572864,'other_spirv_variants_unchanged':161,'complete_tiny_model_gpu_logits':'CPU-exact single-token and uniform batched resident inference; GPU counters required; zero reserve admissions.','independent_components':'Unchanged native GSQ product and reference SiTU/expert fixtures; existing precision tolerances retained.','measured_generation':'Same complete64-token digest, compared with the frozen pre-change engine, not an independent full-checkpoint reference.'},'build':{'source_manifest':str((d/'source-sha256.json').relative_to(r)),'binary_manifest':str((d/'binary-sha256.json').relative_to(r)),'patch':str((d/'candidate.patch').relative_to(r)),'changed_inputs':changes,'full_local_snapshots':['artifacts/inkling2/obj/gsq-vulkan-resident/before-source.tar.gz','artifacts/inkling2/obj/gsq-vulkan-resident/final-source.tar.gz']},'selection':'Retain native GPU changes. CPU remains the recommended backend on this 780M; previous CPU timing is from a different build and is not remeasured here.','limitations':['One warmup and one measured2048/64pass per final comparison build; no confidence interval or repeatability claim.','12GiB device budget and20GiB scope are limits, not total physical-memory measurements. RSS does not include all driver allocations on the shared-memory GPU.','Three GPU changes are measured together; no isolated per-change attribution.','No16K/32K speed claim, new full-checkpoint independent conformance, coding-quality benchmark or full release-gate run.','Default Float32 activation semantics and Q4T storage remain; full GPU expert preload does not reserve an additional adaptive expert cache.']}
save(r/'docs/inkling2-vulkan-resident-evidence.json',e)
report=f'''# Native Vulkan resident experts and IQ3 grid decoding

The native IQ3_S/Q4T Vulkan path improves on the 780M at the same12GiB device
budget. CPU remains the recommended backend on this machine. The three-loop
architecture, physical model weights and Q4T storage are unchanged.

## Measured comparison

| Same2048-token prompt,64 output tokens | Control | Final candidate |
| --- | ---: | ---: |
| Prefill, tok/s | {a['prefill_tok_s']:.2f} | {b['prefill_tok_s']:.2f} |
| Decode, tok/s | {a['decode_tok_s']:.2f} | {b['decode_tok_s']:.2f} |
| Complete measured wall time, s | {a['wall_s']:.3f} | {b['wall_s']:.3f} |
| Model loading, s | {a['load_s']:.3f} | {b['load_s']:.3f} |
| Loading plus measured work, s | {a['load_plus_measured_wall_s']:.3f} | {b['load_plus_measured_wall_s']:.3f} |

The single-sample changes are {gain['prefill_tok_s']:+.1f}% prefill and
{gain['decode_tok_s']:+.1f}% decode. Both produced digest`{b['digest']}`.
Each final comparison used one internal warmup and one measured pass, with
timeline capture disabled. These are not confidence intervals. Both use eight
threads, batch128, integer activations, no repacking, no drafting, a2304-token
context, a12GiB device budget, and the existing20GiB scope with swap disabled.
The benchmark's wall time excludes model loading. Admission of individual
expert views increases startup work. Including loading, this single short-output
invocation is slightly slower; the retained improvement benefits persistent
loaded-model sessions. The disk-cache contribution to loading is not isolated.

## Implementation

The loader now retains physical expert slices using`Hold_Expert`, handling
separate and fused gate/up tensors. The existing matrix cache looks up exact
keys and dimensions; a resident whole stack did not satisfy those slice
lookups. Physical ownership remains separate from logical visits.

Decode and common ordered expert routes use the existing reference SiTU/MoE
sequence, guarded by arithmetic roles, residency, adapters, observers and device
capabilities. Ordinary prompt batches retain their previous product path; a
split model retains CPU expert prefill. Device-run counters include these fully
held expert sequences even when the adaptive-cache reserve and admissions are
zero. Incomplete residency retains the existing fallback behavior.

The GSQ shader decodes one grid entry per aligned group of four weights.
Packed two's-complement signs are byte-exact because every grid magnitude is
nonzero. Integer products, original FP32 FMA streams and the binary64 final
fold remain unchanged. This requires no new device capability. The other161
SPIR-V variants are byte-identical.

The first prototype moved ordinary prefill into resident grouped GPU expert
sequences. Its42-token diagnostic changed prefill10.38→7.17tok/s and
decode3.60→3.84tok/s. That prefill policy is rejected. Its timeline option also
triggered the tool's automatic no-timeline verification; the long comparison
omits that option and its extra campaign.

## Verification and limits

All80focused registered AUnit checks passed, including native GPU fixtures and
legacy model/backend checks. The extended test requires actual GPU aggregation
and CPU-exact tiny-model logits for batched and single-token execution with no
adaptive reserve. Existing independent fixture tolerances are unchanged. The
packed-sign check covers393216quad cases and1572864weights. All254original
Inkling fixture files and the protected CPU integer-kernel source are unchanged.
The production binaries have no profile-generation runtime symbols; PGO is off.
Optional external-checkpoint tests require their existing environment settings;
this does not claim a new independent full-checkpoint conformance or release run.

The process RSS and driver/device budgets measure different things and should
not be added as a physical RAM total. No weights are duplicated by logical
loop visits, no floating weight expansion is introduced, and no external model
runtime is used. The prior CPU performance result belongs to an earlier build;
CPU was not timed again for this GPU-only implementation.

See the [machine-readable evidence](inkling2-vulkan-resident-evidence.json),
[patch and raw logs](../artifacts/inkling2/vulkan-resident/) and the archived
commands, source manifests and binary hashes for reproduction.
'''
# Insert spaces in the report's deliberate numeric placeholders.
for old,new in [('the 780M','the 780M'),('same12GiB','same 12 GiB'),('Same2048','Same 2048'),('prompt,64','prompt, 64'),('digest`','digest `'),('batch128','batch 128'),('a2304','a 2304'),('a12GiB','a 12 GiB'),('existing20GiB','existing 20 GiB'),('using`','using `'),('other161','other 161'),('Its42','Its 42'),('prefill10.38','prefill 10.38'),('decode3.60','decode 3.60'),('7.17tok/s','7.17 tok/s'),('3.84tok/s','3.84 tok/s'),('All80focused','All 80 focused'),('covers393216quad','covers 393,216 quad'),('and1572864weights','and 1,572,864 weights'),('All254original','All 254 original')]:report=report.replace(old,new)
(r/'docs/inkling2-vulkan-resident.md').write_text(report)
p=r/'docs/inference-api.md';s=p.read_text();key='[qualification and measurements](inkling2-batch-chain-eight-evidence.json).';assert key in s;s=s.replace(key,key+'\nFully held physical experts also reuse these native sequences without an\nadaptive-cache reserve. Decode and common ordered routes can fuse expert work;\nordinary prompt batches retain their existing product path and split CPU\nplacement. Native IQ3 grid decoding reuses each packed four-weight lookup. See\n[the GPU implementation and measured comparison](inkling2-vulkan-resident.md).');p.write_text(s)
p=r/'docs/inkling2-gsq-selected-evidence.json';v=load(p);v['schema']='model_runner.inkling2_gsq_selected.v18';v['status']='Native IQ3_S/Q4T release retains generation policy and adds bounded physical-expert Vulkan residency, guarded expert fusion and packed-grid decoding. CPU remains recommended on the 780M; PGO off.';v['vulkan_resident_evaluation']='docs/inkling2-vulkan-resident-evidence.json';v['current_vulkan_measurement']=b;v['current_native_build']={'source_manifest':str((d/'source-sha256.json').relative_to(r)),'binary_manifest':str((d/'binary-sha256.json').relative_to(r)),'full_qualification':str((qd/'evidence.json').relative_to(r)),'qualified_cases':80,'selected_query_tile':8,'hashed_plain_interval_tokens':256,'additional_checkpoint_slots':0};v['measurement_correspondence']='current_vulkan_measurement uses the installed current build. Existing current_measurement is retained as the prior CPU generation-policy measurement; CPU not remeasured for this GPU-only work.';by={x['filter']:x for x in q['cases']};v['validation']['binary_sha256']=q['binary_sha256'];v['validation']['cases']=[by[x['filter']]for x in v['validation']['cases']];save(p,v)
save(o/'state.json',{'status':'complete; native GPU changes selected, CPU recommendation retained','evidence':'docs/inkling2-vulkan-resident-evidence.json','qualified_cases':80,'output_digest_matches':True,'running_jobs':False})
print(json.dumps({'status':'published','control_prefill_tok_s':a['prefill_tok_s'],'prefill_tok_s':b['prefill_tok_s'],'control_decode_tok_s':a['decode_tok_s'],'decode_tok_s':b['decode_tok_s'],'change_percent':gain,'digest':b['digest']}))
