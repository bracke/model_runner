from pathlib import Path
import json,hashlib,shutil,re,difflib,tarfile,datetime
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-indices';d=r/'artifacts/inkling2/vulkan-indices'
load=lambda p:json.loads(p.read_text());save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n');sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
a=load(o/'before/baseline-long.json');b=load(o/'candidate-long.json');q=load(o/'qualification/evidence.json');base=load(o/'before/source-sha256.json');cur=load(o/'candidate/source-sha256.json');bins=load(o/'candidate/binary-sha256.json')
assert a['status']==b['status']=='passed' and a['digest']==b['digest'] and q['status']=='passed' and q['total']==81 and q['binary_sha256']==b['binary_sha256']
assert a['command'][a['command'].index('speed'):]==b['command'][b['command'].index('speed'):]
assert all(sha(r/n)==h for n,h in cur.items()) and all(sha(r/n)==h for n,h in bins.items()) and bins['tests/bin/tests']==b['binary_sha256']
s=(o/'candidate-long.stderr').read_text();t=(o/'candidate-long.time').read_text();m=re.search(r'; ([0-9.]+) s wall -- ([0-9.]+) s evaluating.*? and ([0-9.]+) s generating',s);assert m
b.update(wall_s=float(m[1]),prefill_s=float(m[2]),decode_s=float(m[3]),load_s=float(re.search(r'loading took ([0-9.]+) s',s)[1]),peak_process_rss_bytes=int(re.search(r'Maximum resident set size \(kbytes\):\s+(\d+)',t)[1])*1024)
gain={k:100*(b[k]/a[k]-1)for k in ['prefill_tok_s','decode_tok_s']};selected=b['decode_tok_s']>a['decode_tok_s'] or b['prefill_tok_s']>a['prefill_tok_s']
changes=[n for n in cur if cur[n]!=base[n]];assert set(changes)=={'src/shaders/row_product_gsq_reference.comp','src/library/model_runner-shaders.ads','compile-shaders.sh'}
exact=load(o/'exact-comparison.json');bits=load(o/'index-equivalence.json');assert exact['status']=='passed' and exact['total_exact_values']==3240 and bits['status']=='passed' and bits['metadata_patterns']==327680 and bits['group_byte_checks']==2621440
patch=[]
for n in changes:
 p=o/'before'/n;assert sha(p)==base[n];patch.extend(difflib.unified_diff(p.read_text().splitlines(True),(r/n).read_text().splitlines(True),fromfile='a/'+n,tofile='b/'+n))
d.mkdir(exist_ok=True);patchname='candidate.patch' if selected else 'rejected-candidate.patch';(d/patchname).write_text(''.join(patch));save(d/'baseline-long.json',a);save(d/'candidate-long.json',b)
for src,dst in [('before/source-sha256.json','task-start-source-sha256.json'),('candidate/source-sha256.json','candidate-source-sha256.json'),('candidate/binary-sha256.json','candidate-binary-sha256.json'),('candidate/integrity.json','candidate-integrity.json'),('before/selected-evidence.json','previous-selected-evidence.json'),('shaders/generation.json','shader-generation.json'),('shaders/compiler.json','shader-compiler.json')]:shutil.copy2(o/src,d/dst)
for n in ['packed-proof.log','exact-comparison.json','index-equivalence.json','tests-build.log','root-build.log','shader-generation.log']:shutil.copy2(o/n,d/n)
for ext in ['stderr','stdout','time']:
 shutil.copy2(o/('candidate-long.'+ext),d/('candidate-long.'+ext));shutil.copy2(r/'artifacts/inkling2/vulkan-fixed'/('candidate-long.'+ext),d/('baseline-long.'+ext))
qd=d/'qualification';qd.mkdir(exist_ok=True)
for p in(o/'qualification').iterdir():shutil.copy2(p,qd/p.name)
for c in q['cases']:c['log']=str((qd/Path(c['log']).name).relative_to(r))
save(qd/'evidence.json',q)
methods=d/'methods';methods.mkdir(exist_ok=True)
for kind in ['shaders.py','qualify.py','measure.py','freeze.py','equivalence.py','compare.py','proof.gdb','publish.py']:shutil.copy2(Path('/tmp')/('inkling-vulkan-indices-'+kind),methods/('inkling-vulkan-indices-'+kind))
for label,manifest in [('before',base),('candidate',cur)]:
 if(o/(label+'-source.tar.gz')).exists():continue
 with tarfile.open(o/(label+'-source.tar.gz'),'w:gz')as archive:
  for n,h in manifest.items():
   p=r/n
   if sha(p)!=h:p=o/'before'/n
   assert sha(p)==h,(label,n);archive.add(p,arcname=n,recursive=False)
phase={'saved_control':38.449,'candidate':float(re.search(r'FEEDING\s+([0-9.]+) s',s)[1])}
restoration=None
if not selected:
 prior=r/'artifacts/inkling2/obj/gsq-vulkan-fixed/candidate';priorbins=load(prior/'binary-sha256.json')
 for n,h in priorbins.items():assert sha(prior/n)==h
 for n in changes:shutil.copy2(o/'before'/n,r/n)
 for n,h in priorbins.items():shutil.copy2(prior/n,r/n);assert sha(r/n)==h
 assert all(sha(r/n)==h for n,h in base.items())
 restoration={'status':'passed','source_inputs_restored':changes,'all_source_and_fixture_hashes_equal_task_start':True,'source_and_fixture_count':len(base),'restored_binary_sha256':priorbins,'canonical_selected_evidence_retained':sha(r/'docs/inkling2-gsq-selected-evidence.json')==sha(o/'before/selected-evidence.json')};save(d/'restoration.json',restoration)
e={'schema':'model_runner.inkling2_vulkan_indices.v1','status':'selected' if selected else 'not selected; previous qualified source and binaries retained','finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'checkpoint':load(d/'previous-selected-evidence.json')['checkpoint'],'configuration':{'weights':'GSQ-RCO IQ3_S','kv_cache':'Q4T','loops':3,'backend':'native Vulkan/RADV','device_budget_bytes':12*2**30,'scope_memory_bytes':20*2**30,'swap_bytes':0,'threads':8,'batch':128,'context':2304,'arithmetic':'int8','repack':'none','pgo':'off'},'implementation':['The fixed IQ3_S shader reads its eight contiguous index-extension bytes as two words once per physical block, then selects the same byte for each group from registers.','The existing grid decoder receives the selected byte; its low-index bytes, selected high bit, table lookup, sign handling and factors remain unchanged. Compile-time guards restrict reuse to fixed IQ3_S with packed block factors.','Both reads touch exactly the original containing uint words at every alignment. All 168 other SPIR-V variants and all host initialization/routing/cleanup source are unchanged. No descriptor padding, tensor buffer, layout, dispatch, weight storage or runtime is added. FP32 FMA streams and the final binary64 fold stay unchanged.'],'measurements':{'saved_control':a,'candidate':b},'single_sample_tok_s_change_percent':gain,'feeding_phase_seconds':phase,'verification':load(d/'candidate-integrity.json')|{'qualification':str((qd/'evidence.json').relative_to(r)),'exact_comparison':str((d/'exact-comparison.json').relative_to(r)),'metadata_equivalence':str((d/'index-equivalence.json').relative_to(r)),'real_generation':'Same 64-token digest as the saved native build; no new independent full-checkpoint conformance run.','restoration':restoration},'build':{'candidate_source_manifest':str((d/'candidate-source-sha256.json').relative_to(r)),'candidate_binary_manifest':str((d/'candidate-binary-sha256.json').relative_to(r)),'changed_inputs':changes,'patch':str((d/patchname).relative_to(r)),'recipe':'compile-shaders.sh','full_local_source_snapshots':[str((o/(label+'-source.tar.gz')).relative_to(r))for label in ['before','candidate']]},'selection_rule':'No minimum percentage cutoff. Report both rates and loading tradeoffs; retain qualified gains without presenting a single-run difference as repeatability.','limitations':['One internal warmup and one measured 2048/64 candidate pass against a saved control; no control rerun or confidence interval.','No fresh CPU, 16K/32K, full-release or autonomous coding benchmark. Prior CPU recommendation remains.','Host-offset cases test native slice/cache invariance; native placement normalizes those bases.','Prior failure and cleanup proofs were not rerun because their source is unchanged; this iteration verifies the modified shader and runs all81 focused checks.','Process RSS excludes some driver allocations on this shared-memory GPU.']}
save(r/'docs/inkling2-vulkan-indices-evidence.json',e)
report=f'''# Native IQ3_S index metadata reuse

Status: {'selected after the observed rate gain' if selected else 'not selected; previous qualified source and binaries retained'}.
The checkpoint remains GSQ-RCO IQ3_S, with Q4T and three-loop execution.

| Same 2,048-token prompt and 64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | {a['prefill_tok_s']:.2f} | {b['prefill_tok_s']:.2f} |
| Decode, tok/s | {a['decode_tok_s']:.2f} | {b['decode_tok_s']:.2f} |
| Prefill plus decode, s | {a['wall_s']:.3f} | {b['wall_s']:.3f} |
| Reported loading, s | {a['load_s']:.3f} | {b['load_s']:.3f} |

Observed changes: {gain['prefill_tok_s']:+.1f}% prefill and
{gain['decode_tok_s']:+.1f}% decode. Both output digests are `{b['digest']}`.
One measured candidate pass follows the internal warmup, against the saved
fixed-format result. The control was not rerun. Both use eight threads,
batch 128, integer activations, context 2304, a 12 GiB device budget and a
20 GiB process scope with swap disabled. Repacking, drafting and timeline
capture are off. Both rates and loading tradeoffs are reported without a
minimum percentage cutoff. One run does not establish repeatability.
Feed-forward phase accounting is {phase['saved_control']:.3f} versus
{phase['candidate']:.3f} s, including host and GPU work.

`PACKED_HIGH` reads the eight IQ3_S index-extension bytes as two words before
the block's eight groups. Each group selects its original byte from the held
words, then the unchanged decoder combines the same low index and high bit,
looks up the same grid and applies the same signs. Factors, scaling, FP32
FMA streams and the final binary64 fold keep their order. Compile-time guards
require fixed IQ3_S and packed block factors.

All 168 other SPIR-V variants remain byte-identical. No extra descriptor
padding, pipeline, tensor buffer, layout, dispatch geometry, weight expansion
or runtime was added. Initialization, routing and cleanup source hashes match
the qualified v29 build; its [failure and cleanup evidence](inkling2-vulkan-fixed-evidence.json)
is retained without rerunning unchanged probes. The earlier unrolling trials
remain saved separately and are not part of this candidate.

All 81 focused checks passed. Metadata checks cover 2,621,440 group-byte
comparisons across 327,680 patterns: every 16-bit pair in all four positions,
plus complementary mixed pairs across both words. Each group identity is
validated across all eight lanes. All four byte alignments touch exactly the
original containing words. The existing word-read helper is unchanged from
its prior bit/footprint qualification.

The live pipeline probe confirms the candidate shader loaded. All 3,240
fixture values match the retained build exactly, including independent goldens,
counts 1..9, all four formats, shifted host buffers and output guards. Host
offsets test cache/slice handling; their device bases are normalized. All 254
original fixtures and the protected CPU integer kernel remain unchanged.
No numerical tolerance changed.

Matching generation is not a new independent full-model conformance suite.
No fresh CPU, 16K/32K, full-release or autonomous coding benchmark is claimed.
Process RSS excludes some driver allocations. See
[the evidence](inkling2-vulkan-indices-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-indices/).
'''
(r/'docs/inkling2-vulkan-indices.md').write_text(report)
if selected:
 p=r/'docs/inference-api.md';s=p.read_text();key='[the fixed-format comparison](inkling2-vulkan-fixed.md).';assert key in s;s=s.replace(key,key+'\nThe fixed IQ3_S shader can reuse its contiguous index-extension bytes across\nthe block groups without changing decoded indices. See\n[the index-metadata comparison](inkling2-vulkan-indices.md).');p.write_text(s)
 p=r/'docs/inkling2-gsq-selected-evidence.json';v=load(p);v['schema']='model_runner.inkling2_gsq_selected.v30';v['status']='Native IQ3_S/Q4T release reuses index-extension bytes in the fixed IQ3_S pipeline. Generic fallback and all previous metadata, packed-dot/sign/read, subgroup attention, projection and residency improvements retained. CPU recommendation unchanged; PGO off.';v['vulkan_indices_evaluation']='docs/inkling2-vulkan-indices-evidence.json';v['current_vulkan_measurement']=b;v['current_native_build']|={'source_manifest':str((d/'candidate-source-sha256.json').relative_to(r)),'binary_manifest':str((d/'candidate-binary-sha256.json').relative_to(r)),'full_qualification':str((qd/'evidence.json').relative_to(r)),'qualified_cases':81,'gsq_shared_index_bytes':True};by={c['filter']:c for c in q['cases']};v['validation']['binary_sha256']=q['binary_sha256'];v['validation']['cases']=[by[c['filter']]for c in v['validation']['cases']];save(p,v)
save(o/'state.json',{'status':'complete; IQ3_S index metadata reuse selected' if selected else 'complete; candidate saved, qualified baseline retained','evidence':'docs/inkling2-vulkan-indices-evidence.json','qualified_candidate_cases':81,'output_digest_matches':True,'running_jobs':False})
manifest={str(p.relative_to(r)):sha(p)for p in sorted(d.rglob('*'))if p.is_file() and p.name!='sha256.json'};save(d/'sha256.json',manifest)
print(json.dumps({'status':'selected' if selected else 'baseline retained','candidate_prefill_tok_s':b['prefill_tok_s'],'candidate_decode_tok_s':b['decode_tok_s'],'selected_prefill_tok_s':b['prefill_tok_s']if selected else a['prefill_tok_s'],'selected_decode_tok_s':b['decode_tok_s']if selected else a['decode_tok_s'],'single_sample_change_percent':gain,'portable_artifact_files':len(manifest)}))
