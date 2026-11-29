from pathlib import Path
import json,hashlib,shutil,re,difflib,tarfile,datetime
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-unroll-opt';d=r/'artifacts/inkling2/vulkan-unroll'
load=lambda p:json.loads(p.read_text());save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n');sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
a=load(o/'before/baseline-long.json');b=load(o/'candidate-long.json');q=load(o/'qualification/evidence.json');base=load(o/'before/source-sha256.json');cur=load(o/'candidate/source-sha256.json');bins=load(o/'candidate/binary-sha256.json')
assert a['status']==b['status']=='passed' and a['digest']==b['digest'] and q['status']=='passed' and q['total']==81 and q['binary_sha256']==b['binary_sha256']
assert a['command'][a['command'].index('speed'):]==b['command'][b['command'].index('speed'):]
assert all(sha(r/n)==h for n,h in cur.items()) and all(sha(r/n)==h for n,h in bins.items()) and bins['tests/bin/tests']==b['binary_sha256']
s=(o/'candidate-long.stderr').read_text();t=(o/'candidate-long.time').read_text();m=re.search(r'; ([0-9.]+) s wall -- ([0-9.]+) s evaluating.*? and ([0-9.]+) s generating',s);assert m
b.update(wall_s=float(m[1]),prefill_s=float(m[2]),decode_s=float(m[3]),load_s=float(re.search(r'loading took ([0-9.]+) s',s)[1]),peak_process_rss_bytes=int(re.search(r'Maximum resident set size \(kbytes\):\s+(\d+)',t)[1])*1024)
gain={k:100*(b[k]/a[k]-1)for k in ['prefill_tok_s','decode_tok_s']};selected=b['decode_tok_s']>a['decode_tok_s'] or b['prefill_tok_s']>a['prefill_tok_s']
changes=[n for n in cur if cur[n]!=base[n]];assert set(changes)=={'src/shaders/row_product_gsq_reference.comp','src/library/model_runner-shaders.ads','compile-shaders.sh'}
exact=load(o/'exact-comparison.json');bits=load(o/'coverage.json');assert exact['status']=='passed' and exact['total_exact_values']==3240 and bits['status']=='passed' and bits['ordered_block_coordinates']==256 and bits['maximum_absolute_integer_block_product']==1904640
patch=[]
for n in changes:
 p=o/'before'/n;assert sha(p)==base[n];patch.extend(difflib.unified_diff(p.read_text().splitlines(True),(r/n).read_text().splitlines(True),fromfile='a/'+n,tofile='b/'+n))
d.mkdir(exist_ok=True);patchname='candidate.patch' if selected else 'rejected-candidate.patch';(d/patchname).write_text(''.join(patch));save(d/'baseline-long.json',a);save(d/'candidate-long.json',b)
for src,dst in [('before/source-sha256.json','task-start-source-sha256.json'),('candidate/source-sha256.json','candidate-source-sha256.json'),('candidate/binary-sha256.json','candidate-binary-sha256.json'),('candidate/integrity.json','candidate-integrity.json'),('before/selected-evidence.json','previous-selected-evidence.json'),('shaders/generation.json','shader-generation.json'),('shaders/compiler.json','shader-compiler.json')]:shutil.copy2(o/src,d/dst)
for n in ['packed-proof.log','exact-comparison.json','coverage.json','tests-build.log','root-build.log','shader-generation.log']:shutil.copy2(o/n,d/n)
for ext in ['stderr','stdout','time']:
 shutil.copy2(o/('candidate-long.'+ext),d/('candidate-long.'+ext));shutil.copy2(r/'artifacts/inkling2/vulkan-fixed'/('candidate-long.'+ext),d/('baseline-long.'+ext))
qd=d/'qualification';qd.mkdir(exist_ok=True)
for p in(o/'qualification').iterdir():shutil.copy2(p,qd/p.name)
for c in q['cases']:c['log']=str((qd/Path(c['log']).name).relative_to(r))
save(qd/'evidence.json',q)
methods=d/'methods';methods.mkdir(exist_ok=True)
for kind in ['shaders.py','qualify.py','measure.py','freeze.py','coverage.py','compare.py','proof.gdb','publish.py']:shutil.copy2(Path('/tmp')/('inkling-vulkan-unroll-opt-'+kind),methods/('inkling-vulkan-unroll-opt-'+kind))
for label,manifest in [('before',base),('candidate',cur)]:
 if(o/(label+'-source.tar.gz')).exists():continue
 with tarfile.open(o/(label+'-source.tar.gz'),'w:gz')as archive:
  for n,h in manifest.items():
   p=r/n
   if sha(p)!=h:p=o/'before'/n
   assert sha(p)==h,(label,n);archive.add(p,arcname=n,recursive=False)
first=r/'artifacts/inkling2/obj/gsq-vulkan-unroll';trial=load(first/'candidate-long.json');trial_text=(first/'candidate-long.stderr').read_text();tm=re.search(r'; ([0-9.]+) s wall -- ([0-9.]+) s evaluating.*? and ([0-9.]+) s generating',trial_text);assert tm
trial.update(wall_s=float(tm[1]),prefill_s=float(tm[2]),decode_s=float(tm[3]),load_s=float(re.search(r'loading took ([0-9.]+) s',trial_text)[1]))
assert trial['status']=='passed' and trial['digest']==a['digest'] and trial['command'][trial['command'].index('speed'):]==a['command'][a['command'].index('speed'):]
trial_cur=load(first/'candidate/source-sha256.json');trial_base=load(first/'before/source-sha256.json');trial_bins=load(first/'candidate/binary-sha256.json');assert trial_bins['tests/bin/tests']==trial['binary_sha256']
td=d/'unoptimized';td.mkdir(exist_ok=True);save(td/'candidate-long.json',trial)
for src,dst in [('candidate/source-sha256.json','source-sha256.json'),('candidate/binary-sha256.json','binary-sha256.json'),('candidate/integrity.json','integrity.json'),('exact-comparison.json','exact-comparison.json'),('coverage.json','coverage.json'),('packed-proof.log','packed-proof.log'),('shaders/generation.json','shader-generation.json'),('shaders/compiler.json','shader-compiler.json'),('tests-build.log','tests-build.log'),('root-build.log','root-build.log')]:shutil.copy2(first/src,td/dst)
for ext in ['stdout','stderr','time']:shutil.copy2(first/('candidate-long.'+ext),td/('candidate-long.'+ext))
tpatch=[]
for n,h in trial_cur.items():
 if h==trial_base[n]:continue
 old=first/'before'/n;new=first/'candidate/source'/n;assert sha(old)==trial_base[n] and sha(new)==h;tpatch.extend(difflib.unified_diff(old.read_text().splitlines(True),new.read_text().splitlines(True),fromfile='a/'+n,tofile='b/'+n))
(td/'candidate.patch').write_text(''.join(tpatch))
tq=load(first/'qualification/evidence.json');assert tq['status']=='passed' and tq['total']==81 and tq['binary_sha256']==trial['binary_sha256'];tqd=td/'qualification';tqd.mkdir(exist_ok=True)
for p in(first/'qualification').iterdir():shutil.copy2(p,tqd/p.name)
for c in tq['cases']:c['log']=str((tqd/Path(c['log']).name).relative_to(r))
save(tqd/'evidence.json',tq)
tmd=td/'methods';tmd.mkdir(exist_ok=True)
for kind in ['shaders.py','qualify.py','measure.py','freeze.py','coverage.py','compare.py','proof.gdb']:shutil.copy2(Path('/tmp')/('inkling-vulkan-unroll-'+kind),tmd/('inkling-vulkan-unroll-'+kind))
trial_archive=first/'unoptimized-source.tar.gz'
if not trial_archive.exists():
 with tarfile.open(trial_archive,'w:gz')as archive:
  for n,h in trial_cur.items():
   p=r/n
   if sha(p)!=h:p=first/'candidate/source'/n
   assert sha(p)==h,n;archive.add(p,arcname=n,recursive=False)

phase={'saved_control':38.449,'candidate':float(re.search(r'FEEDING\s+([0-9.]+) s',s)[1])}
restoration=None
if not selected:
 prior=r/'artifacts/inkling2/obj/gsq-vulkan-fixed/candidate';priorbins=load(prior/'binary-sha256.json')
 for n,h in priorbins.items():assert sha(prior/n)==h
 for n in changes:shutil.copy2(o/'before'/n,r/n)
 for n,h in priorbins.items():shutil.copy2(prior/n,r/n);assert sha(r/n)==h
 assert all(sha(r/n)==h for n,h in base.items())
 restoration={'status':'passed','source_inputs_restored':changes,'all_source_and_fixture_hashes_equal_task_start':True,'source_and_fixture_count':len(base),'restored_binary_sha256':priorbins,'canonical_selected_evidence_retained':sha(r/'docs/inkling2-gsq-selected-evidence.json')==sha(o/'before/selected-evidence.json')};save(d/'restoration.json',restoration)
e={'schema':'model_runner.inkling2_vulkan_unroll.v1','status':'selected' if selected else 'neither experiment selected; qualified baseline retained','finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'checkpoint':load(d/'previous-selected-evidence.json')['checkpoint'],'configuration':{'weights':'GSQ-RCO IQ3_S','kv_cache':'Q4T','loops':3,'backend':'native Vulkan/RADV','device_budget_bytes':12*2**30,'scope_memory_bytes':20*2**30,'swap_bytes':0,'threads':8,'batch':128,'context':2304,'arithmetic':'int8','repack':'none','pgo':'off'},'implementation':['The existing optional fixed-format IQ3_S shader explicitly evaluates its eight integer group products. Each call uses the original packed activation, decoded signed weights and odd scale factor. Other formats retain their original loop.','The expansion covers all 256 coordinates exactly once. Its maximum absolute block product is1904640, within int32. Float block scaling, FP32 FMA streams and the final binary64 fold stay unchanged. Compile-time guards restrict expansion to the fixed packed-dot IQ3_S variant.','All 168 other SPIR-V variants are byte-identical. Initialization, dispatch selection and cleanup source hashes are unchanged from v29, whose failure/cleanup verification remains applicable. No pipeline, buffer, layout, dispatch geometry, weight storage or runtime is added.'],'measurements':{'saved_control':a,'candidate':b},'single_sample_tok_s_change_percent':gain,'feeding_phase_seconds':phase,'verification':load(d/'candidate-integrity.json')|{'qualification':str((qd/'evidence.json').relative_to(r)),'exact_comparison':str((d/'exact-comparison.json').relative_to(r)),'coordinate_coverage':str((d/'coverage.json').relative_to(r)),'real_generation':'Same 64-token digest as the saved native build; no new independent full-checkpoint conformance run.','restoration':restoration},'build':{'candidate_source_manifest':str((d/'candidate-source-sha256.json').relative_to(r)),'candidate_binary_manifest':str((d/'candidate-binary-sha256.json').relative_to(r)),'changed_inputs':changes,'patch':str((d/patchname).relative_to(r)),'recipe':'compile-shaders.sh','full_local_source_snapshots':[str((o/(label+'-source.tar.gz')).relative_to(r))for label in ['before','candidate']]},'selection_rule':'Retain correctness-qualified observed gains without a minimum percentage cutoff. Report both rates and any tradeoff. A single-run change is not a confidence interval.','limitations':['One internal warmup and one measured 2048/64 candidate pass against a saved control; no control rerun or confidence interval.','No fresh CPU, 16K/32K, full-release or autonomous coding benchmark. Prior CPU recommendation remains.','Host-offset cases test native slice/cache invariance; native placement normalizes those bases.','Prior failure and cleanup proofs were not rerun because their source is unchanged; this iteration verifies the modified shader and runs all81 focused checks.','Process RSS excludes some driver allocations on this shared-memory GPU.']}
e['measurements']['unoptimized']=trial
e['configuration']['shader_compile_optimization']='-Os for fixed IQ3_S only'
e['shader_spirv_bytes']={'saved_control':33060,'unoptimized':32936,'optimized':26440}
e['implementation'].append('The compiler size-optimization pass is enabled only for this fixed-format shader; all other embedded shader bytes are retained.')
e['verification']['unoptimized_trial']='artifacts/inkling2/vulkan-unroll/unoptimized/candidate-long.json'
e['build']['unoptimized_source_snapshot']=str(trial_archive.relative_to(r))
e['overall_assessment']='Keep the qualified v29 baseline. The unoptimized expansion has a small decode gain, slower prefill and substantially higher loading; the size-optimized expansion improves neither reported token rate. Preserve both trials as experiments.'
e['selection_rule']='No minimum percentage cutoff. Assess both rates and loading tradeoffs: preserve the small unoptimized decode gain as an experiment, retain the faster overall baseline as default, and record that the optimized variant has no observed rate gain.'
save(r/'docs/inkling2-vulkan-unroll-evidence.json',e)
report=f'''# Native explicit IQ3_S group products

Status: {'selected after the observed rate gain' if selected else 'neither experiment selected; qualified baseline retained'}.
The checkpoint remains GSQ-RCO IQ3_S, with Q4T and three-loop execution.

The qualified v29 baseline remains the active default. The first trial has
a small decode gain but slower prefill and substantially higher loading;
the optimized trial improves neither token rate. Both experiments are saved.

| Same 2,048-token prompt and 64 output tokens | Saved control | Expanded groups | Expanded groups, -Os |
| --- | ---: | ---: | ---: |
| Prefill, tok/s | {a['prefill_tok_s']:.2f} | {trial['prefill_tok_s']:.2f} | {b['prefill_tok_s']:.2f} |
| Decode, tok/s | {a['decode_tok_s']:.2f} | {trial['decode_tok_s']:.2f} | {b['decode_tok_s']:.2f} |
| Prefill plus decode, s | {a['wall_s']:.3f} | {trial['wall_s']:.3f} | {b['wall_s']:.3f} |
| Reported loading, s | {a['load_s']:.3f} | {trial['load_s']:.3f} | {b['load_s']:.3f} |

Observed changes: {gain['prefill_tok_s']:+.1f}% prefill and
{gain['decode_tok_s']:+.1f}% decode. Both output digests are `{b['digest']}`.
Each candidate has one measured pass after its own internal warmup, against
the same saved fixed-format control. The control was not rerun. Both use eight threads,
batch 128, integer activations, context 2304, a 12 GiB device budget and a
20 GiB process scope with swap disabled. Repacking, drafting and timeline
capture are off. Observed gains have no minimum percentage cutoff; both rates
and tradeoffs are reported. One run does not establish repeatability.
Feed-forward phase accounting is {phase['saved_control']:.3f} versus
{phase['candidate']:.3f} s, including host and GPU work.

`UNROLL_IQ3_S` explicitly evaluates the fixed-format shader's eight integer
groups instead of its inner loop, exposing constant group indices to the
compiler. Each group retains its packed signed-byte dot and odd scale factor.
The expansion visits the original 256 coordinates exactly once. The maximum
absolute integer block product is 1,904,640, below int32 overflow, so integer
sums stay exact. Float scaling, FP32 FMA streams and the final binary64 fold
remain in their original order. Compile-time guards require fixed IQ3_S and
the packed-dot/factor variant. Other formats keep the original loop.

All 168 other SPIR-V variants remain byte-identical. The size-optimized candidate applies `-Os` only to this fixed shader, reducing
its SPIR-V from 32,936 to 26,440 bytes. Both variants passed all 81 focused
checks and all 3,240 exact fixture comparisons independently. The initial
variant remains under `unoptimized/` with its patch, source/binary manifests,
checks and timing logs. No new pipeline, buffer,
layout, dispatch geometry, weight expansion or runtime was added. Initialization,
routing and cleanup source hashes match the previous qualified build; its
[failure and cleanup evidence](inkling2-vulkan-fixed-evidence.json) is retained
without rerunning those unchanged probes. All prior optimizations remain.

All 81 focused checks passed. The live pipeline probe confirms the new shader
loaded. All 3,240 fixture values match the retained build exactly, including
independent goldens, counts 1..9, all four formats, shifted host buffers and
output guards. Host offsets test cache/slice handling; their device bases
are normalized. All 254 original fixtures and the protected CPU integer
kernel remain unchanged. No numerical tolerance changed.

Matching generation is not a new independent full-model conformance suite.
No fresh CPU, 16K/32K, full-release or autonomous coding benchmark is claimed.
Process RSS excludes some driver allocations.
See [the evidence](inkling2-vulkan-unroll-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-unroll/).
'''
(r/'docs/inkling2-vulkan-unroll.md').write_text(report)
if selected:
 p=r/'docs/inference-api.md';s=p.read_text();key='[the fixed-format comparison](inkling2-vulkan-fixed.md).';assert key in s;s=s.replace(key,key+'\nThe fixed IQ3_S shader can evaluate its eight integer groups explicitly while\nretaining the original float block fold. See\n[the group-expansion comparison](inkling2-vulkan-unroll.md).');p.write_text(s)
 p=r/'docs/inkling2-gsq-selected-evidence.json';v=load(p);v['schema']='model_runner.inkling2_gsq_selected.v30';v['status']='Native IQ3_S/Q4T release expands eight integer groups and size-optimizes the fixed IQ3_S shader. Generic fallback and all previous metadata, packed-dot/sign/read, subgroup attention, projection and residency improvements retained. CPU recommendation unchanged; PGO off.';v['vulkan_unroll_evaluation']='docs/inkling2-vulkan-unroll-evidence.json';v['current_vulkan_measurement']=b;v['current_native_build']|={'source_manifest':str((d/'candidate-source-sha256.json').relative_to(r)),'binary_manifest':str((d/'candidate-binary-sha256.json').relative_to(r)),'full_qualification':str((qd/'evidence.json').relative_to(r)),'qualified_cases':81,'gsq_explicit_iq3_s_groups':True,'gsq_iq3_s_size_optimized':True};by={c['filter']:c for c in q['cases']};v['validation']['binary_sha256']=q['binary_sha256'];v['validation']['cases']=[by[c['filter']]for c in v['validation']['cases']];save(p,v)
save(o/'state.json',{'status':'complete; explicit IQ3_S groups selected' if selected else 'complete; no observed gain, previous qualified build restored','evidence':'docs/inkling2-vulkan-unroll-evidence.json','qualified_candidate_cases':81,'output_digest_matches':True,'running_jobs':False})
save(first/'state.json',{'status':'complete; two variants evaluated, qualified v29 baseline retained','evidence':'docs/inkling2-vulkan-unroll-evidence.json','candidate_measurements':2,'qualified_cases_per_variant':81,'exact_values_per_variant':3240,'running_jobs':False})
manifest={str(p.relative_to(r)):sha(p)for p in sorted(d.rglob('*'))if p.is_file() and p.name!='sha256.json'};save(d/'sha256.json',manifest)
print(json.dumps({'status':'selected' if selected else 'restored; no observed rate gain','candidate_prefill_tok_s':b['prefill_tok_s'],'candidate_decode_tok_s':b['decode_tok_s'],'selected_prefill_tok_s':b['prefill_tok_s']if selected else a['prefill_tok_s'],'selected_decode_tok_s':b['decode_tok_s']if selected else a['decode_tok_s'],'single_sample_change_percent':gain,'portable_artifact_files':len(manifest)}))
