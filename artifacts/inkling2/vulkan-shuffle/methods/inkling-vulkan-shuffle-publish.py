from pathlib import Path
import json,hashlib,shutil,re,difflib,tarfile,datetime,gzip
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-shuffle';d=r/'artifacts/inkling2/vulkan-shuffle'
load=lambda p:json.loads(p.read_text());save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n');sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
a=load(o/'before/baseline-long.json');b=load(o/'candidate-long.json');q=load(o/'qualification/evidence.json');base=load(o/'before/source-sha256.json');cur=load(o/'candidate/source-sha256.json');bins=load(o/'candidate/binary-sha256.json')
assert a['status']==b['status']=='passed' and a['digest']==b['digest'] and q['status']=='passed' and q['total']==81 and q['binary_sha256']==b['binary_sha256']
assert a['command'][a['command'].index('speed'):]==b['command'][b['command'].index('speed'):]
assert all(sha(r/n)==h for n,h in cur.items()) and all(sha(r/n)==h for n,h in bins.items()) and bins['tests/bin/tests']==b['binary_sha256']
s=(o/'candidate-long.stderr').read_text();t=(o/'candidate-long.time').read_text();m=re.search(r'; ([0-9.]+) s wall -- ([0-9.]+) s evaluating.*? and ([0-9.]+) s generating',s);assert m
b.update(wall_s=float(m[1]),prefill_s=float(m[2]),decode_s=float(m[3]),load_s=float(re.search(r'loading took ([0-9.]+) s',s)[1]),peak_process_rss_bytes=int(re.search(r'Maximum resident set size \(kbytes\):\s+(\d+)',t)[1])*1024)
gain={k:100*(b[k]/a[k]-1)for k in ['prefill_tok_s','decode_tok_s']};selected=b['decode_tok_s']>a['decode_tok_s'] or b['prefill_tok_s']>a['prefill_tok_s']
changes=[n for n in cur if cur[n]!=base[n]];assert len(changes)==10
exact=load(o/'exact-comparison.json');assert exact['status']=='passed' and exact['total_exact_values']==534528 and exact['cases']==56
patch=[]
for n in changes:
 p=o/'before'/n;assert sha(p)==base[n];patch.extend(difflib.unified_diff(p.read_text().splitlines(True),(r/n).read_text().splitlines(True),fromfile='a/'+n,tofile='b/'+n))
d.mkdir(exist_ok=True);patchname='candidate.patch' if selected else 'rejected-candidate.patch';(d/patchname).write_text(''.join(patch));save(d/'baseline-long.json',a);save(d/'candidate-long.json',b)
for src,dst in [('before/source-sha256.json','task-start-source-sha256.json'),('candidate/source-sha256.json','candidate-source-sha256.json'),('candidate/binary-sha256.json','candidate-binary-sha256.json'),('candidate/integrity.json','candidate-integrity.json'),('before/selected-evidence.json','previous-selected-evidence.json'),('shaders/generation.json','shader-generation.json'),('shaders/compiler.json','shader-compiler.json')]:shutil.copy2(o/src,d/dst)
for n in ['exact-comparison.json','tests-build.log','tests-build-final.log','root-build.log','shader-generation.log']:shutil.copy2(o/n,d/n)
for n in ['shuffle-proof.log','control-proof.log']:
 with (o/n).open('rb') as src,gzip.open(d/(n+'.gz'),'wb',compresslevel=6) as dst:shutil.copyfileobj(src,dst)
for ext in ['stderr','stdout','time']:
 shutil.copy2(o/('candidate-long.'+ext),d/('candidate-long.'+ext));shutil.copy2(r/'artifacts/inkling2/vulkan-small'/('candidate-long.'+ext),d/('baseline-long.'+ext))
qd=d/'qualification';qd.mkdir(exist_ok=True)
for p in(o/'qualification').iterdir():shutil.copy2(p,qd/p.name)
for c in q['cases']:c['log']=str((qd/Path(c['log']).name).relative_to(r))
save(qd/'evidence.json',q)
methods=d/'methods';methods.mkdir(exist_ok=True)
for kind in ['shaders.py','qualify.py','measure.py','freeze.py','proof.gdb','control.gdb','compare.py','publish.py']:shutil.copy2(Path('/tmp')/('inkling-vulkan-shuffle-'+kind),methods/('inkling-vulkan-shuffle-'+kind))
for label,manifest in [('before',base),('candidate',cur)]:
 if(o/(label+'-source.tar.gz')).exists():continue
 with tarfile.open(o/(label+'-source.tar.gz'),'w:gz')as archive:
  for n,h in manifest.items():
   p=r/n
   if sha(p)!=h:p=o/'before'/n
   assert sha(p)==h,(label,n);archive.add(p,arcname=n,recursive=False)
phase={'saved_control':47.794,'candidate':float(re.search(r'ATTENDING\s+([0-9.]+) s',s)[1])}
restoration=None
if not selected:
 prior=r/'artifacts/inkling2/obj/gsq-vulkan-small/candidate';priorbins=load(prior/'binary-sha256.json')
 for n,h in priorbins.items():assert sha(prior/n)==h
 for n in changes:shutil.copy2(o/'before'/n,r/n)
 for n,h in priorbins.items():shutil.copy2(prior/n,r/n);assert sha(r/n)==h
 assert all(sha(r/n)==h for n,h in base.items())
 restoration={'status':'passed','source_inputs_restored':changes,'all_source_and_fixture_hashes_equal_task_start':True,'source_and_fixture_count':len(base),'restored_binary_sha256':priorbins,'canonical_selected_evidence_retained':sha(r/'docs/inkling2-gsq-selected-evidence.json')==sha(o/'before/selected-evidence.json')};save(d/'restoration.json',restoration)
e={'schema':'model_runner.inkling2_vulkan_shuffle.v1','status':'selected' if selected else 'no observed rate gain; previous qualified source and binaries restored','finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'checkpoint':load(d/'previous-selected-evidence.json')['checkpoint'],'configuration':{'weights':'GSQ-RCO IQ3_S','kv_cache':'Q4T','loops':3,'backend':'native Vulkan/RADV','device_budget_bytes':12*2**30,'scope_memory_bytes':20*2**30,'swap_bytes':0,'threads':8,'batch':128,'context':2304,'arithmetic':'int8','repack':'none','pgo':'off'},'implementation':['A new optional 128-wide relative-attention shader replaces the 2 KiB shared softmax-weight tile and its two per-tile barriers with subgroupShuffle. Values are consumed in the same token order and all floating-point operations remain.','The shader requires one full 64-lane subgroup, 128-wide heads and values, and reported compute shuffle capability in addition to existing basic/arithmetic support. It uses subgroup invocation IDs explicitly. Every lane owns two value components, so every lane participates in the exchange.','The physical-device capability is retained in context and identity, exposed by a documented accessor and cleared on close. Unsupported and Windows stubs remain false.','All 167 previous SPIR-V variants are byte-identical. A device lacking shuffle, or refusing the new shader module, keeps the retained single-subgroup module; existing pipeline failure fallback remains. No new engine handle, persistent tensor buffer, weight format, cache layout, allocation or runtime.'],'measurements':{'saved_control':a,'candidate':b},'single_sample_tok_s_change_percent':gain,'attention_phase_seconds':phase,'verification':load(d/'candidate-integrity.json')|{'qualification':str((qd/'evidence.json').relative_to(r)),'exact_comparison':str((d/'exact-comparison.json').relative_to(r)),'real_generation':'Same 64-token digest as the saved native build; no new independent full-checkpoint conformance run.','restoration':restoration},'build':{'candidate_source_manifest':str((d/'candidate-source-sha256.json').relative_to(r)),'candidate_binary_manifest':str((d/'candidate-binary-sha256.json').relative_to(r)),'changed_inputs':changes,'patch':str((d/patchname).relative_to(r)),'recipe':'compile-shaders.sh','full_local_source_snapshots':[str((o/(label+'-source.tar.gz')).relative_to(r))for label in ['before','candidate']]},'selection_rule':'Retain correctness-qualified observed gains without a minimum percentage cutoff. Report both rates and any tradeoff. A single-run change is not a confidence interval.','limitations':['One internal warmup and one measured 2048/64 candidate pass against a saved control; no control rerun or confidence interval.','The shader targets batched attention; the one-row decode shader is unchanged. A changed decode rate alone does not demonstrate acceleration of that shader.','No fresh CPU, 16K/32K, full-release, Windows cross-build or autonomous coding benchmark. Prior CPU recommendation remains.','Native fixture comparisons use the same binary with shuffle enabled versus a GDB-simulated missing shuffle capability, selecting byte-identical retained SPIR-V. They supplement existing independent-equation checks.','Process RSS excludes some driver allocations on this shared-memory GPU.']}
save(r/'docs/inkling2-vulkan-shuffle-evidence.json',e)
report=f'''# Native packed-attention subgroup weight exchange

Status: {'selected after the observed rate gain' if selected else 'no observed rate gain; previous qualified source and binaries restored'}.
The checkpoint remains GSQ-RCO IQ3_S, with Q4T and three-loop execution.

| Same 2,048-token prompt and 64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | {a['prefill_tok_s']:.2f} | {b['prefill_tok_s']:.2f} |
| Decode, tok/s | {a['decode_tok_s']:.2f} | {b['decode_tok_s']:.2f} |
| Prefill plus decode, s | {a['wall_s']:.3f} | {b['wall_s']:.3f} |
| Reported loading, s | {a['load_s']:.3f} | {b['load_s']:.3f} |

Observed changes are {gain['prefill_tok_s']:+.1f}% prefill and
{gain['decode_tok_s']:+.1f}% decode. Both outputs have digest `{b['digest']}`.
One measured candidate pass follows the existing internal warmup, compared
with the saved small-block packed-dot result. The control was not rerun.
Both use eight threads, batch 128, integer activations, context 2304, a 12 GiB
device budget and a 20 GiB process scope with swap disabled. Repacking,
drafting and timeline capture are off. Correct observed gains have no minimum
percentage cutoff. Both rates and any tradeoff are reported; one run does
not establish repeatability. Existing attention phase accounting is
{phase['saved_control']:.3f} s versus {phase['candidate']:.3f} s, including
host and GPU execution. The one-row decode kernel is unchanged; its reported
rate difference does not demonstrate a direct shader improvement.

The new `SHUFFLE_WEIGHTS` variant removes the 2 KiB shared softmax-weight
tile and two barriers per tile. Each lane exchanges register values with
`subgroupShuffle`, retaining chronological value accumulation and all
floating-point operations. Subgroup invocation IDs explicitly index lanes.
Compilation requires one full 64-lane subgroup and fixed 128-wide keys and
values. Every lane owns two value components and reaches the exchange.

Selection additionally requires reported basic, arithmetic and shuffle
operations in compute shaders. The capability is retained in context and
identity and cleared on close; the accessor has GNATdoc. Unsupported and
Windows stubs remain false. All 167 prior shader variants stay byte-identical.
Lacking shuffle or refusing the new shader module selects the retained
single-subgroup shader; existing pipeline-failure fallback remains. No tensor
buffer, dispatch geometry, engine handle, cache layout or second runtime was
added. All previous GSQ optimizations remain.

All 81 focused registered checks passed. GDB confirms the candidate module
and required full subgroup width. With shuffle capability disabled under GDB,
the same binary loads the retained module. All 534,528 native output values
match exactly across 56 cases: batch counts 2, 3, 7, 8, 9, 17 and 128;
cache origins 0 and 97; global and 65-token local windows; causal and
noncausal attention. Existing independent-equation, single-row control,
recorded-versus-standalone and output-tail checks pass without tolerance
changes. All 254 original fixtures and the protected CPU integer kernel
remain unchanged.

Matching generation supplements focused checks; it is not a new independent
full-checkpoint conformance run. Optional checkpoint tests retain their existing
environment requirements. No fresh CPU, 16K/32K, full-release, Windows
cross-build or autonomous coding benchmark is claimed. Process RSS excludes
some driver allocations. See [the evidence](inkling2-vulkan-shuffle-evidence.json)
and [patch, compressed logs and methods](../artifacts/inkling2/vulkan-shuffle/).
'''
(r/'docs/inkling2-vulkan-shuffle.md').write_text(report)
if selected:
 p=r/'docs/inference-api.md';s=p.read_text();key='[the small-block comparison](inkling2-vulkan-small.md).';assert key in s;s=s.replace(key,key+'\nOn devices reporting shuffle support, fixed 128-wide batched relative attention\ncan exchange weights within its full 64-lane subgroup and omit the shared\nweight tile. See [the lane-exchange comparison](inkling2-vulkan-shuffle.md).');p.write_text(s)
 p=r/'docs/inkling2-gsq-selected-evidence.json';v=load(p);v['schema']='model_runner.inkling2_gsq_selected.v27';v['status']='Native IQ3_S/Q4T release uses capability-gated subgroup weight exchange in batched relative attention. All prior GSQ packed-dot, sign/read, scalar-fallback, single-subgroup, projection batching and residency improvements retained. CPU recommendation unchanged; PGO off.';v['vulkan_shuffle_evaluation']='docs/inkling2-vulkan-shuffle-evidence.json';v['current_vulkan_measurement']=b;v['current_native_build']|={'source_manifest':str((d/'candidate-source-sha256.json').relative_to(r)),'binary_manifest':str((d/'candidate-binary-sha256.json').relative_to(r)),'full_qualification':str((qd/'evidence.json').relative_to(r)),'qualified_cases':81,'packed_attention_subgroup_weight_exchange':True};by={c['filter']:c for c in q['cases']};v['validation']['binary_sha256']=q['binary_sha256'];v['validation']['cases']=[by[c['filter']]for c in v['validation']['cases']];save(p,v)
save(o/'state.json',{'status':'complete; subgroup weight exchange selected' if selected else 'complete; no observed gain, previous qualified build restored','evidence':'docs/inkling2-vulkan-shuffle-evidence.json','qualified_candidate_cases':81,'output_digest_matches':True,'running_jobs':False})
manifest={str(p.relative_to(r)):sha(p)for p in sorted(d.rglob('*'))if p.is_file() and p.name!='sha256.json'};save(d/'sha256.json',manifest)
print(json.dumps({'status':'selected' if selected else 'restored; no observed rate gain','candidate_prefill_tok_s':b['prefill_tok_s'],'candidate_decode_tok_s':b['decode_tok_s'],'selected_prefill_tok_s':b['prefill_tok_s']if selected else a['prefill_tok_s'],'selected_decode_tok_s':b['decode_tok_s']if selected else a['decode_tok_s'],'single_sample_change_percent':gain,'portable_artifact_files':len(manifest)}))
