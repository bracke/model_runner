from pathlib import Path
import json,hashlib,shutil,re,difflib,tarfile,datetime
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-factors';d=r/'artifacts/inkling2/vulkan-factors'
load=lambda p:json.loads(p.read_text());save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n');sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
a=load(o/'before/baseline-long.json');b=load(o/'candidate-long.json');q=load(o/'qualification/evidence.json');base=load(o/'before/source-sha256.json');cur=load(o/'candidate/source-sha256.json');bins=load(o/'candidate/binary-sha256.json')
assert a['status']==b['status']=='passed' and a['digest']==b['digest'] and q['status']=='passed' and q['total']==81 and q['binary_sha256']==b['binary_sha256']
assert a['command'][a['command'].index('speed'):]==b['command'][b['command'].index('speed'):]
assert all(sha(r/n)==h for n,h in cur.items()) and all(sha(r/n)==h for n,h in bins.items()) and bins['tests/bin/tests']==b['binary_sha256']
s=(o/'candidate-long.stderr').read_text();t=(o/'candidate-long.time').read_text();m=re.search(r'; ([0-9.]+) s wall -- ([0-9.]+) s evaluating.*? and ([0-9.]+) s generating',s);assert m
b.update(wall_s=float(m[1]),prefill_s=float(m[2]),decode_s=float(m[3]),load_s=float(re.search(r'loading took ([0-9.]+) s',s)[1]),peak_process_rss_bytes=int(re.search(r'Maximum resident set size \(kbytes\):\s+(\d+)',t)[1])*1024)
gain={k:100*(b[k]/a[k]-1)for k in ['prefill_tok_s','decode_tok_s']};selected=b['decode_tok_s']>a['decode_tok_s'] or b['prefill_tok_s']>a['prefill_tok_s']
changes=[n for n in cur if cur[n]!=base[n]];assert set(changes)=={'src/shaders/row_product_gsq_reference.comp','src/library/model_runner-shaders.ads','compile-shaders.sh'}
exact=load(o/'exact-comparison.json');bits=load(o/'factor-equivalence.json');assert exact['status']=='passed' and exact['total_exact_values']==3240 and bits['status']=='passed' and bits['iq3_s_factors']==1572864 and bits['iq3_xxs_aux_cases']==8192
patch=[]
for n in changes:
 p=o/'before'/n;assert sha(p)==base[n];patch.extend(difflib.unified_diff(p.read_text().splitlines(True),(r/n).read_text().splitlines(True),fromfile='a/'+n,tofile='b/'+n))
d.mkdir(exist_ok=True);patchname='candidate.patch' if selected else 'rejected-candidate.patch';(d/patchname).write_text(''.join(patch));save(d/'baseline-long.json',a);save(d/'candidate-long.json',b)
for src,dst in [('before/source-sha256.json','task-start-source-sha256.json'),('candidate/source-sha256.json','candidate-source-sha256.json'),('candidate/binary-sha256.json','candidate-binary-sha256.json'),('candidate/integrity.json','candidate-integrity.json'),('before/selected-evidence.json','previous-selected-evidence.json'),('shaders/generation.json','shader-generation.json'),('shaders/compiler.json','shader-compiler.json')]:shutil.copy2(o/src,d/dst)
for n in ['packed-proof.log','exact-comparison.json','factor-equivalence.json','tests-build.log','root-build.log','shader-generation.log']:shutil.copy2(o/n,d/n)
for ext in ['stderr','stdout','time']:
 shutil.copy2(o/('candidate-long.'+ext),d/('candidate-long.'+ext));shutil.copy2(r/'artifacts/inkling2/vulkan-shuffle'/('candidate-long.'+ext),d/('baseline-long.'+ext))
qd=d/'qualification';qd.mkdir(exist_ok=True)
for p in(o/'qualification').iterdir():shutil.copy2(p,qd/p.name)
for c in q['cases']:c['log']=str((qd/Path(c['log']).name).relative_to(r))
save(qd/'evidence.json',q)
methods=d/'methods';methods.mkdir(exist_ok=True)
for kind in ['shaders.py','qualify.py','measure.py','freeze.py','equivalence.py','compare.py','proof.gdb','publish.py']:shutil.copy2(Path('/tmp')/('inkling-vulkan-factors-'+kind),methods/('inkling-vulkan-factors-'+kind))
for label,manifest in [('before',base),('candidate',cur)]:
 if(o/(label+'-source.tar.gz')).exists():continue
 with tarfile.open(o/(label+'-source.tar.gz'),'w:gz')as archive:
  for n,h in manifest.items():
   p=r/n
   if sha(p)!=h:p=o/'before'/n
   assert sha(p)==h,(label,n);archive.add(p,arcname=n,recursive=False)
phase={'saved_control':38.857,'candidate':float(re.search(r'FEEDING\s+([0-9.]+) s',s)[1])}
restoration=None
if not selected:
 prior=r/'artifacts/inkling2/obj/gsq-vulkan-shuffle/candidate';priorbins=load(prior/'binary-sha256.json')
 for n,h in priorbins.items():assert sha(prior/n)==h
 for n in changes:shutil.copy2(o/'before'/n,r/n)
 for n,h in priorbins.items():shutil.copy2(prior/n,r/n);assert sha(r/n)==h
 assert all(sha(r/n)==h for n,h in base.items())
 restoration={'status':'passed','source_inputs_restored':changes,'all_source_and_fixture_hashes_equal_task_start':True,'source_and_fixture_count':len(base),'restored_binary_sha256':priorbins,'canonical_selected_evidence_retained':sha(r/'docs/inkling2-gsq-selected-evidence.json')==sha(o/'before/selected-evidence.json')};save(d/'restoration.json',restoration)
e={'schema':'model_runner.inkling2_vulkan_factors.v1','status':'selected' if selected else 'no observed rate gain; previous qualified source and binaries restored','finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'checkpoint':load(d/'previous-selected-evidence.json')['checkpoint'],'configuration':{'weights':'GSQ-RCO IQ3_S','kv_cache':'Q4T','loops':3,'backend':'native Vulkan/RADV','device_budget_bytes':12*2**30,'scope_memory_bytes':20*2**30,'swap_bytes':0,'threads':8,'batch':128,'context':2304,'arithmetic':'int8','repack':'none','pgo':'off'},'implementation':['The optional packed-dot GSQ shader loads the four IQ3_S block-scale bytes together outside the eight-subgroup loop. Each nibble is extracted at its original subgroup position.','IQ3_XXS passes its original auxiliary word into grid decoding and reuses that same word for the scale, instead of expressing a second word read. Small formats never read grid-only metadata.','Integer products, factors, parity, scales, FP32 FMA streams and final folds are unchanged. All 167 other SPIR-V variants are byte-identical. Existing scalar fallback and attention improvements remain; no persistent tensor buffer, layout, dispatch or runtime is added.'],'measurements':{'saved_control':a,'candidate':b},'single_sample_tok_s_change_percent':gain,'feeding_phase_seconds':phase,'verification':load(d/'candidate-integrity.json')|{'qualification':str((qd/'evidence.json').relative_to(r)),'exact_comparison':str((d/'exact-comparison.json').relative_to(r)),'factor_equivalence':str((d/'factor-equivalence.json').relative_to(r)),'real_generation':'Same 64-token digest as the saved native build; no new independent full-checkpoint conformance run.','restoration':restoration},'build':{'candidate_source_manifest':str((d/'candidate-source-sha256.json').relative_to(r)),'candidate_binary_manifest':str((d/'candidate-binary-sha256.json').relative_to(r)),'changed_inputs':changes,'patch':str((d/patchname).relative_to(r)),'recipe':'compile-shaders.sh','full_local_source_snapshots':[str((o/(label+'-source.tar.gz')).relative_to(r))for label in ['before','candidate']]},'selection_rule':'Retain correctness-qualified observed gains without a minimum percentage cutoff. Report both rates and any tradeoff. A single-run change is not a confidence interval.','limitations':['One internal warmup and one measured 2048/64 candidate pass against a saved control; no control rerun or confidence interval.','No fresh CPU, 16K/32K, full-release or autonomous coding benchmark. Prior CPU recommendation remains.','Host-offset cases test native slice/cache invariance; prior GDB proof shows device placement normalizes these host slices to base zero.','Exact native outputs are compared with saved retained-build results whose GSQ source matches task start; independent fixture checks and protected CPU source remain unchanged.','Process RSS excludes some driver allocations on this shared-memory GPU.']}
save(r/'docs/inkling2-vulkan-factors-evidence.json',e)
report=f'''# Native GSQ block metadata reuse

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
with the saved attention lane-exchange result. The control was not rerun.
Both use eight threads, batch 128, integer activations, context 2304, a 12 GiB
device budget and a 20 GiB process scope with swap disabled. Repacking,
drafting and timeline capture are off. Correct observed gains have no minimum
percentage cutoff. Both rates and any tradeoff are reported; one run does
not establish repeatability. Existing feed-forward phase accounting is
{phase['saved_control']:.3f} s versus {phase['candidate']:.3f} s, including
host and GPU execution.

`PACKED_FACTORS` loads IQ3_S's four scale bytes together outside the eight
subgroups of each physical block, then extracts each original nibble. For
IQ3_XXS it reads the auxiliary word once per subgroup and passes the same
word to sign decoding and scale extraction. Small formats never read
this grid-only metadata. Integer products, factors and parity are identical;
scale conversion, FP32 FMA streams and final folds retain their order.

All 167 other shader variants stay byte-identical. The original scalar
shader, capability/failure fallback, subgroup attention and prior GSQ
improvements remain. No tensor buffer, dispatch geometry, memory allocation,
weight expansion, public API or second runtime was added.

All 81 focused registered checks passed. Scale extraction checks cover
1,572,864 factor positions from 196,608 word patterns: every low/high 16-bit
half and complementary mixed halves. The auxiliary checks exhaust all
16 scales and 128 sign fields for each of four lanes (8,192 cases), including
parity. All four scale-word alignments touch exactly the original containing
uint words, requiring no extra descriptor padding.

All 3,240 native fixture results match exactly: 810 baseline values and
2,430 values for shifted host buffers. The saved retained GSQ source matches
task start. Independent goldens, counts 1..9, all four formats and output
guards pass. Host offsets test native slice/cache handling; device placement
normalizes their bases. All 254 original fixtures and the protected CPU
integer kernel remain unchanged. No numerical acceptance bound changed.

Matching generation supplements focused checks; it is not a new independent
full-checkpoint conformance run. Optional checkpoint tests retain their
existing environment requirements. No fresh CPU, 16K/32K, full-release or
autonomous coding benchmark is claimed. Process RSS excludes some driver
allocations. See [the evidence](inkling2-vulkan-factors-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-factors/).
'''
(r/'docs/inkling2-vulkan-factors.md').write_text(report)
if selected:
 p=r/'docs/inference-api.md';s=p.read_text();key='[the lane-exchange comparison](inkling2-vulkan-shuffle.md).';assert key in s;s=s.replace(key,key+'\nThe optional GSQ shader also shares block-scale and auxiliary-word reads\nwithout changing factors or accumulation order. See\n[the metadata-reuse comparison](inkling2-vulkan-factors.md).');p.write_text(s)
 p=r/'docs/inkling2-gsq-selected-evidence.json';v=load(p);v['schema']='model_runner.inkling2_gsq_selected.v28';v['status']='Native IQ3_S/Q4T release reuses GSQ block-scale and auxiliary metadata. Prior packed dots/signs/reads, scalar fallback, subgroup attention, projection batching and expert residency retained. CPU recommendation unchanged; PGO off.';v['vulkan_factors_evaluation']='docs/inkling2-vulkan-factors-evidence.json';v['current_vulkan_measurement']=b;v['current_native_build']|={'source_manifest':str((d/'candidate-source-sha256.json').relative_to(r)),'binary_manifest':str((d/'candidate-binary-sha256.json').relative_to(r)),'full_qualification':str((qd/'evidence.json').relative_to(r)),'qualified_cases':81,'gsq_shared_block_metadata':True};by={c['filter']:c for c in q['cases']};v['validation']['binary_sha256']=q['binary_sha256'];v['validation']['cases']=[by[c['filter']]for c in v['validation']['cases']];save(p,v)
save(o/'state.json',{'status':'complete; block metadata reuse selected' if selected else 'complete; no observed gain, previous qualified build restored','evidence':'docs/inkling2-vulkan-factors-evidence.json','qualified_candidate_cases':81,'output_digest_matches':True,'running_jobs':False})
manifest={str(p.relative_to(r)):sha(p)for p in sorted(d.rglob('*'))if p.is_file() and p.name!='sha256.json'};save(d/'sha256.json',manifest)
print(json.dumps({'status':'selected' if selected else 'restored; no observed rate gain','candidate_prefill_tok_s':b['prefill_tok_s'],'candidate_decode_tok_s':b['decode_tok_s'],'selected_prefill_tok_s':b['prefill_tok_s']if selected else a['prefill_tok_s'],'selected_decode_tok_s':b['decode_tok_s']if selected else a['decode_tok_s'],'single_sample_change_percent':gain,'portable_artifact_files':len(manifest)}))
