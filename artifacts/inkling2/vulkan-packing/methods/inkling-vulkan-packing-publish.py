from pathlib import Path
import json,hashlib,shutil,re,difflib,tarfile,datetime
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-packing';d=r/'artifacts/inkling2/vulkan-packing'
load=lambda p:json.loads(p.read_text());save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n');sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
a=load(o/'before/baseline-long.json');b=load(o/'candidate-long.json');q=load(o/'qualification/evidence.json');base=load(o/'before/source-sha256.json');cur=load(o/'candidate/source-sha256.json');bins=load(o/'candidate/binary-sha256.json')
assert a['status']==b['status']=='passed' and a['digest']==b['digest'] and q['status']=='passed' and q['total']==82 and q['binary_sha256']==b['binary_sha256']
assert a['command'][a['command'].index('speed'):]==b['command'][b['command'].index('speed'):]
assert all(sha(r/n)==h for n,h in cur.items()) and all(sha(r/n)==h for n,h in bins.items()) and bins['tests/bin/tests']==b['binary_sha256']
s=(o/'candidate-long.stderr').read_text();t=(o/'candidate-long.time').read_text();m=re.search(r'; ([0-9.]+) s wall -- ([0-9.]+) s evaluating.*? and ([0-9.]+) s generating',s);assert m
b.update(wall_s=float(m[1]),prefill_s=float(m[2]),decode_s=float(m[3]),load_s=float(re.search(r'loading took ([0-9.]+) s',s)[1]),peak_process_rss_bytes=int(re.search(r'Maximum resident set size \(kbytes\):\s+(\d+)',t)[1])*1024)
gain={k:100*(b[k]/a[k]-1)for k in ['prefill_tok_s','decode_tok_s']};selected=b['decode_tok_s']>a['decode_tok_s'] or b['prefill_tok_s']>a['prefill_tok_s']
changes=[n for n in cur if cur[n]!=base[n]];assert set(changes)=={'src/library/model_runner-platform-device-products-run.adb','tests/src/tests-inkling_cases.adb'}
patch=[]
for n in changes:
 p=o/'before'/n;assert sha(p)==base[n];patch.extend(difflib.unified_diff(p.read_text().splitlines(True),(r/n).read_text().splitlines(True),fromfile='a/'+n,tofile='b/'+n))
d.mkdir(exist_ok=True);patchname='candidate.patch' if selected else 'rejected-candidate.patch';(d/patchname).write_text(''.join(patch));save(d/'baseline-long.json',a);save(d/'candidate-long.json',b)
for src,dst in [('before/source-sha256.json','task-start-source-sha256.json'),('candidate/source-sha256.json','candidate-source-sha256.json'),('candidate/binary-sha256.json','candidate-binary-sha256.json'),('candidate/integrity.json','candidate-integrity.json'),('before/selected-evidence.json','previous-selected-evidence.json')]:shutil.copy2(o/src,d/dst)
for n in ['tests-build.log','tests-build-final.log','tests-build-qualified.log','root-build.log']:shutil.copy2(o/n,d/n)
for ext in ['stderr','stdout','time']:
 shutil.copy2(o/('candidate-long.'+ext),d/('candidate-long.'+ext));shutil.copy2(r/'artifacts/inkling2/vulkan-fixed'/('candidate-long.'+ext),d/('baseline-long.'+ext))
qd=d/'qualification';qd.mkdir(exist_ok=True)
for p in(o/'qualification').iterdir():shutil.copy2(p,qd/p.name)
for c in q['cases']:c['log']=str((qd/Path(c['log']).name).relative_to(r))
save(qd/'evidence.json',q)
methods=d/'methods';methods.mkdir(exist_ok=True)
for kind in ['qualify.py','measure.py','freeze.py','publish.py']:shutil.copy2(Path('/tmp')/('inkling-vulkan-packing-'+kind),methods/('inkling-vulkan-packing-'+kind))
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
reuse=[int(v)for v in re.findall(r'GPU packing reuses (\d+)',s)];assert len(reuse)==2 and reuse[1]>=reuse[0]
packing={'saved_control_cumulative_after_two_passes':24576,'candidate_after_warmup':reuse[0],'candidate_after_measured_pass':reuse[1],'saved_control_per_pass':12288,'candidate_measured_pass':reuse[1]-reuse[0]}
e={'schema':'model_runner.inkling2_vulkan_packing.v1','status':'selected' if selected else 'not selected; qualified baseline retained','finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'checkpoint':load(d/'previous-selected-evidence.json')['checkpoint'],'configuration':{'weights':'GSQ-RCO IQ3_S','kv_cache':'Q4T','loops':3,'backend':'native Vulkan/RADV','device_budget_bytes':12*2**30,'scope_memory_bytes':20*2**30,'swap_bytes':0,'threads':8,'batch':128,'context':2304,'arithmetic':'int8','repack':'none','pgo':'off'},'implementation':['Retain one repeated immutable caller input in the first half of the existing 4 MiB reference packing region; changing inputs use the second half. The normalizations region and total 8 MiB rounding allocation remain unchanged.','Enable only after existing reference-step validation, when every reference region fits a half and an intervening different reference input precedes reuse. Match caller source identity, vector offset, columns and quantization layout. Keep ordinary adjacent reuse and the original single-region path otherwise.','Validity is local to one Run. Fresh runs, failures and cancellation cannot retain a ready flag. No shader arithmetic, weight format, allocation, model cache, session ownership or public API changes. All 169 SPIR-V variants and protected CPU kernel remain unchanged.'],'measurements':{'saved_control':a,'candidate':b},'single_sample_tok_s_change_percent':gain,'feeding_phase_seconds':phase,'packing_reuse_counters':packing,'verification':load(d/'candidate-integrity.json')|{'qualification':str((qd/'evidence.json').relative_to(r)),'real_generation':'Same 64-token digest as the saved native build; no new independent full-checkpoint conformance run.','restoration':restoration},'build':{'candidate_source_manifest':str((d/'candidate-source-sha256.json').relative_to(r)),'candidate_binary_manifest':str((d/'candidate-binary-sha256.json').relative_to(r)),'changed_inputs':changes,'patch':str((d/patchname).relative_to(r)),'recipe':'existing Alire release build, MODEL_RUNNER_PGO=off','full_local_source_snapshots':[str((o/(label+'-source.tar.gz')).relative_to(r))for label in ['before','candidate']]},'selection_rule':'No minimum percentage cutoff. Assess both token rates and loading tradeoffs; a single measured difference is not a confidence interval.','limitations':['One internal warmup and one measured 2048/64 candidate pass against a saved control; no control rerun or confidence interval.','No fresh CPU, 16K/32K, full-release or autonomous coding benchmark. Prior CPU recommendation remains.','Cache tests compare interleaved results with isolated GPU products. Existing independent operator and mixture fixture checks also pass; no tolerance changed.','Process RSS excludes some driver allocations on this shared-memory GPU.']}
loading_inputs=['tests/src/speed_run.adb','src/library/model_runner-backend-device.adb','src/library/model_runner-platform-device-products-open.adb','src/library/model_runner-llama-prepare.adb']
assert all(cur[n]==base[n]for n in loading_inputs)
e['verification']['loading_phase_sources_unchanged']=loading_inputs
e['overall_assessment']='Retain validated GPU work reduction and the observed small decode gain. Prefill and total inference time are effectively flat/slightly worse in one run. Loading covers file/device/model preparation before the changed execution path; its sources and all shaders are unchanged. The higher loading sample is not attributed to this cache change, and its cause was not isolated.'
save(r/'docs/inkling2-vulkan-packing-evidence.json',e)
report=f'''# Native shared reference-input packing

Status: {'selected after the observed rate gain' if selected else 'not selected; qualified baseline retained'}.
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

Each eight-expert mixture originally packed the shared caller input again
after the preceding expert's down projection reused the packing region.
The engine now retains that immutable input in the first half of the existing
4 MiB reference region, with changing inputs in the second half. Both halves
must fit all reference products. Otherwise the original single-region path
remains. Ordinary adjacent reuse remains, and sequences with no intervening
input change retain their prior behavior. The normalization region and full
8 MiB allocation are unchanged; no new allocation is added.

The key includes caller source identity, vector offset, width and rounding
layout (small half-scaled blocks versus super-blocks). Chained or named step
outputs cannot stand in for the immutable caller. The selection and ready
flag belong to one Run, so resets, failed sequences and cancellation cannot
make another run's packed data valid. Existing reference eligibility, shape,
finite-value validation and barriers remain. Quantization, expert arithmetic,
route order, weights and every one of the 169 shader variants are unchanged.
No public API or session ownership change is introduced.

The reported loading timer covers file/device/model preparation, before the
changed execution path. The preparation sources and all shaders are unchanged.
The higher loading sample is retained in the table; its cause was not isolated
and is not attributed to this cache change. Decode shows a small observed
gain, while prefill and combined inference time are effectively flat/slightly
worse in this one run. The concrete retained result is fewer GPU packing
dispatches without extra allocation; no overall confidence claim is made.

Eight shared-input experts now reuse packing 15 times instead of 8. With
24 linear products, that means 9 pack dispatches instead of 16. Measured
production counters show {packing['candidate_measured_pass']:,} reuses in
the candidate pass versus {packing['saved_control_per_pass']:,} in the saved
control. Cumulative warmup plus measured totals are {reuse[1]:,} versus
24,576. These are existing runtime counters, not device-timeline captures.

All 82 focused cases passed. New tests exercise different vector offsets,
Q8_0/Q4_K layouts, an IQ3_S retained input, and valid chained width changes
at counts 1, 2, 4, 17 and 128. Interleaved results match isolated GPU products
bit-for-bit in 52,752 output comparisons across 61 successful cases. Twenty
cancelled runs preserve output guards and are followed by fresh successful
runs. Five malformed unchained-width cases remain rejected. A 128-by-16,384
input needing 2,359,296 bytes uses the original region instead of losing
capacity. The independent mixture fixture also checks exact output and all
15 reuses at five batch counts, including different shares per token.

All 254 original fixtures and the protected CPU integer kernel remain
unchanged. No numerical tolerance changed. Matching generation is not a new
independent full-model conformance suite. No fresh CPU, 16K/32K, full-release
or autonomous coding benchmark is claimed. Process RSS excludes some driver
allocations. See [the evidence](inkling2-vulkan-packing-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-packing/).
'''
(r/'docs/inkling2-vulkan-packing.md').write_text(report)
if selected:
 p=r/'docs/inference-api.md';s=p.read_text();key='[the fixed-format comparison](inkling2-vulkan-fixed.md).';assert key in s;s=s.replace(key,key+'\nValidated reference sequences can retain one immutable caller input in the\nexisting packing workspace across intervening expert products. See\n[the shared-input comparison](inkling2-vulkan-packing.md).');p.write_text(s)
 p=r/'docs/inkling2-gsq-selected-evidence.json';v=load(p);v['schema']='model_runner.inkling2_gsq_selected.v30';v['status']='Native IQ3_S/Q4T release retains shared caller-input packing across expert products within one sequence. Fixed IQ3_S, generic fallback and all previous quantization, subgroup attention, projection and residency improvements retained. CPU recommendation unchanged; PGO off.';v['vulkan_packing_evaluation']='docs/inkling2-vulkan-packing-evidence.json';v['current_vulkan_measurement']=b;v['current_native_build']|={'source_manifest':str((d/'candidate-source-sha256.json').relative_to(r)),'binary_manifest':str((d/'candidate-binary-sha256.json').relative_to(r)),'full_qualification':str((qd/'evidence.json').relative_to(r)),'qualified_cases':82,'shared_reference_input_packing':True};by={c['filter']:c for c in q['cases']};v['validation']['binary_sha256']=q['binary_sha256'];v['validation']['cases']=[by[c['filter']]for c in v['validation']['cases']];save(p,v)
save(o/'state.json',{'status':'complete; shared-input packing selected' if selected else 'complete; experiment saved, qualified baseline retained','evidence':'docs/inkling2-vulkan-packing-evidence.json','qualified_candidate_cases':82,'output_digest_matches':True,'running_jobs':False})
manifest={str(p.relative_to(r)):sha(p)for p in sorted(d.rglob('*'))if p.is_file() and p.name!='sha256.json'};save(d/'sha256.json',manifest)
print(json.dumps({'status':'selected' if selected else 'baseline retained','candidate_prefill_tok_s':b['prefill_tok_s'],'candidate_decode_tok_s':b['decode_tok_s'],'selected_prefill_tok_s':b['prefill_tok_s']if selected else a['prefill_tok_s'],'selected_decode_tok_s':b['decode_tok_s']if selected else a['decode_tok_s'],'single_sample_change_percent':gain,'packing_reuse_counters':packing,'portable_artifact_files':len(manifest)}))
