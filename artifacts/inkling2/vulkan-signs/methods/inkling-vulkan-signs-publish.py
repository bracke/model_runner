from pathlib import Path
import json,hashlib,shutil,re,difflib,tarfile,datetime
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-signs';d=r/'artifacts/inkling2/vulkan-signs'
load=lambda p:json.loads(p.read_text());save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n');sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
a=load(o/'before/baseline-long.json');b=load(o/'candidate-long.json');q=load(o/'qualification/evidence.json');base=load(o/'before/source-sha256.json');cur=load(o/'candidate/source-sha256.json');bins=load(o/'candidate/binary-sha256.json')
assert a['status']==b['status']=='passed'and a['digest']==b['digest']and q['status']=='passed'and q['total']==81 and q['binary_sha256']==b['binary_sha256']
assert a['command'][a['command'].index('speed'):]==b['command'][b['command'].index('speed'):]
assert all(sha(r/n)==h for n,h in cur.items())and all(sha(r/n)==h for n,h in bins.items())and bins['tests/bin/tests']==b['binary_sha256']
s=(o/'candidate-long.stderr').read_text();t=(o/'candidate-long.time').read_text();m=re.search(r'; ([0-9.]+) s wall -- ([0-9.]+) s evaluating.*? and ([0-9.]+) s generating',s);assert m
b.update(wall_s=float(m[1]),prefill_s=float(m[2]),decode_s=float(m[3]),load_s=float(re.search(r'loading took ([0-9.]+) s',s)[1]),peak_process_rss_bytes=int(re.search(r'Maximum resident set size \(kbytes\):\s+(\d+)',t)[1])*1024)
gain={k:100*(b[k]/a[k]-1)for k in ['prefill_tok_s','decode_tok_s']};selected=b['decode_tok_s']>a['decode_tok_s'] or b['prefill_tok_s']>a['prefill_tok_s']
changes=[n for n in cur if cur[n]!=base[n]];assert len(changes)==3
exact=load(o/'exact-comparison.json');bits=load(o/'packed-sign-equivalence.json');assert exact['status']=='passed'and exact['exact_float_rows']==810 and bits['status']=='passed'and bits['quad_cases']==393216
proof=(o/'packed-proof.log').read_text();control=(r/'artifacts/inkling2/vulkan-gsqdot/packed-proof.log').read_text();rows=lambda t:[v for v in t.splitlines()if v.startswith('GSQ_BITS ')]
assert 'suite: passed'in proof and rows(proof)==rows(control)and len(rows(proof))==810
seen={'module_bytes':exact['module_bytes'],'exact_values_against_saved_packed_dot_build':810,'exhaustive_sign_quad_cases':393216,'weight_cases':1572864}

patch=[]
for n in changes:
 p=o/'before'/n;assert sha(p)==base[n];patch.extend(difflib.unified_diff(p.read_text().splitlines(True),(r/n).read_text().splitlines(True),fromfile='a/'+n,tofile='b/'+n))
d.mkdir(exist_ok=True);patchname='candidate.patch'if selected else'rejected-candidate.patch';(d/patchname).write_text(''.join(patch));save(d/'baseline-long.json',a);save(d/'candidate-long.json',b);save(d/'pipeline-proof.json',{'status':'passed','native_cases':seen,'method':'Live GDB module size and pipeline handle identify the new packed-sign code. All810fixture result bits match the saved retained packed-dot build; the control was not rerun.'})
for src,dst in [('before/source-sha256.json','task-start-source-sha256.json'),('candidate/source-sha256.json','candidate-source-sha256.json'),('candidate/binary-sha256.json','candidate-binary-sha256.json'),('candidate/integrity.json','candidate-integrity.json'),('before/selected-evidence.json','previous-selected-evidence.json'),('shaders/generation.json','shader-generation.json'),('shaders/compiler.json','shader-compiler.json')]:shutil.copy2(o/src,d/dst)
for n in ['packed-proof.log','exact-comparison.json','packed-sign-equivalence.json','tests-build.log','final-tests-build.log','root-build.log','shader-generation-fixed.log']:shutil.copy2(o/n,d/n)
for ext in ['stderr','stdout','time']:
 shutil.copy2(o/('candidate-long.'+ext),d/('candidate-long.'+ext));shutil.copy2(r/'artifacts/inkling2/vulkan-gsqdot'/('candidate-long.'+ext),d/('baseline-long.'+ext))
qd=d/'qualification';qd.mkdir(exist_ok=True)
for p in(o/'qualification').iterdir():shutil.copy2(p,qd/p.name)
for c in q['cases']:c['log']=str((qd/Path(c['log']).name).relative_to(r))
save(qd/'evidence.json',q)
methods=d/'methods';methods.mkdir(exist_ok=True)
for kind in ['shaders.py','qualify.py','measure.py','freeze.py','proof.gdb','equivalence.py','publish.py']:shutil.copy2(Path('/tmp')/('inkling-vulkan-signs-'+kind),methods/('inkling-vulkan-signs-'+kind))
for label,manifest in [('before',base),('candidate',cur)]:
 if (o/(label+'-source.tar.gz')).exists():continue
 with tarfile.open(o/(label+'-source.tar.gz'),'w:gz')as archive:
  for n,h in manifest.items():
   p=r/n
   if sha(p)!=h:p=o/'before'/n
   assert sha(p)==h,(label,n);archive.add(p,arcname=n,recursive=False)
phase={'saved_control':39.513,'candidate':float(re.search(r'FEEDING\s+([0-9.]+) s',s)[1])}
restoration=None
if not selected:
 prior=r/'artifacts/inkling2/obj/gsq-vulkan-gsqdot/candidate';priorbins=load(prior/'binary-sha256.json')
 for n,h in priorbins.items():assert sha(prior/n)==h
 for n in changes:shutil.copy2(o/'before'/n,r/n)
 for n,h in priorbins.items():shutil.copy2(prior/n,r/n);assert sha(r/n)==h
 assert all(sha(r/n)==h for n,h in base.items())
 restoration={'status':'passed','source_inputs_restored':changes,'all_source_and_fixture_hashes_equal_task_start':True,'source_and_fixture_count':len(base),'restored_binary_sha256':priorbins,'canonical_selected_evidence_retained':sha(r/'docs/inkling2-gsq-selected-evidence.json')==sha(o/'before/selected-evidence.json')};save(d/'restoration.json',restoration)
e={'schema':'model_runner.inkling2_vulkan_signs.v1','status':'selected'if selected else'no observed rate gain; previous qualified source and binaries restored','finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'checkpoint':load(d/'previous-selected-evidence.json')['checkpoint'],'configuration':{'weights':'GSQ-RCO IQ3_S','kv_cache':'Q4T','loops':3,'backend':'native Vulkan/RADV','device_budget_bytes':12*2**30,'scope_memory_bytes':20*2**30,'swap_bytes':0,'threads':8,'batch':128,'context':2304,'arithmetic':'int8','repack':'none','pgo':'off'},'implementation':['The existing optional packed-dot GSQ variant uses multiply-spread sign masks: expand the four-bit nibble to byte starts with(selected*0x00204081)&0x01010101, multiply by255for the byte mask, and reuse the spaced bits for signed-byte correction.','IQ3_S/IQ3_XXS grid words and every resulting weight byte are unchanged. Integer factors, scales, activation layout, ordered FP32 FMA streams and binary64 fold stay unchanged. All166other SPIR-V variants remain byte-identical.','No new capability, API, tensor buffer, dispatch geometry or initialization/cleanup path. The original scalar variant and existing dot-pipeline fallback remain.'],'measurements':{'saved_control':a,'candidate':b},'single_sample_tok_s_change_percent':gain,'feeding_phase_seconds':phase,'verification':load(d/'candidate-integrity.json')|{'qualification':str((qd/'evidence.json').relative_to(r)),'exact_comparison':str((d/'exact-comparison.json').relative_to(r)),'exhaustive_sign_equivalence':str((d/'packed-sign-equivalence.json').relative_to(r)),'real_generation':'Same64-token digest as the saved native build; no new independent full-checkpoint conformance run.','restoration':restoration},'build':{'candidate_source_manifest':str((d/'candidate-source-sha256.json').relative_to(r)),'candidate_binary_manifest':str((d/'candidate-binary-sha256.json').relative_to(r)),'changed_inputs':changes,'patch':str((d/patchname).relative_to(r)),'recipe':'compile-shaders.sh','full_local_source_snapshots':[str((o/(label+'-source.tar.gz')).relative_to(r))for label in ['before','candidate']]},'selection_rule':'Retain correctness-qualified observed gains without a minimum percentage cutoff. Report both rates and any tradeoff. A single-run change is not a confidence interval.','limitations':['One warmup and one measured2048/64candidate pass against a saved control; no control rerun or confidence interval.','No fresh CPU,16K/32K,full-release or autonomous coding benchmark. Prior CPU recommendation remains.','Current shader result bits are compared with saved retained-build outputs as an additional equality check; independent fixtures and protected CPU source remain unchanged.','Process RSS excludes some driver allocations on this shared-memory GPU. No driver occupancy claim.']}
for key in ['implementation','limitations']:
 e[key]=[s.replace('with(selected','with (selected').replace('by255for','by 255 for').replace('All166other','All 166 other').replace('measured2048/64candidate','measured 2048/64 candidate').replace('CPU,16K/32K,full-release','CPU, 16K/32K, full-release')for s in e[key]]
e['verification']['real_generation']=e['verification']['real_generation'].replace('Same64','Same 64');save(r/'docs/inkling2-vulkan-signs-evidence.json',e)
report=f'''# Native GSQ packed sign masks

Status: {'selected after the observed rate gain'if selected else'no observed rate gain; previous qualified source and binaries restored'}.
IQ3_S weights, Q4T and three-loop execution are preserved.

| Same 2,048-token prompt and 64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | {a['prefill_tok_s']:.2f} | {b['prefill_tok_s']:.2f} |
| Decode, tok/s | {a['decode_tok_s']:.2f} | {b['decode_tok_s']:.2f} |
| Prefill plus decode, s | {a['wall_s']:.3f} | {b['wall_s']:.3f} |
| Reported loading, s | {a['load_s']:.3f} | {b['load_s']:.3f} |

Observed changes are {gain['prefill_tok_s']:+.1f}% prefill and
{gain['decode_tok_s']:+.1f}% decode. Both outputs have digest `{b['digest']}`.
One measured candidate pass follows the existing internal warmup and is
compared with the saved retained packed-dot result. The control was not rerun.
Both use eight threads, batch 128, integer activations, context 2304, a 12 GiB
device budget and a 20 GiB process scope with swap disabled. Repacking,
drafting and timeline capture are off. There is no minimum percentage cutoff
for a correctness-qualified observed gain. Both rates and any tradeoff are
reported; one run does not establish repeatability or a confidence interval.
Existing feed-forward phase accounting reports {phase['saved_control']:.3f} s
in the control and {phase['candidate']:.3f} s in the candidate, including host
and GPU execution.

The optional packed-dot GSQ variant expands its four-bit sign nibble with:

```glsl
uint sign_bits = (selected * 0x00204081u) & 0x01010101u;
uint mask = sign_bits * 255u;
return (grid ^ mask) + sign_bits;
```

The first multiply copies the nibble at offsets 0/7/14/21. Its four source
bits land at byte starts 0/8/16/24 without overlapping. Multiplying the
spaced bits by 255 produces each byte's zero-or-255 mask. Those same spaced
bits supply the existing signed-byte correction. This replaces four
separate byte-mask constructions. Every decoded byte, integer factor,
activation word, scale, FP32 FMA stream and final binary64 fold is unchanged.

Only the existing packed-dot variant enables `PACKED_SIGNS`. The original
scalar variant and host capability/failure fallback remain. All166other
SPIR-V variants are byte-identical. No API, tensor buffer, persistent memory,
weight expansion, dispatch geometry or second runtime is added.

All81focused registered checks passed. An exhaustive independent per-byte
comparison covers393,216quad cases and1,572,864decoded weights across both
complete IQ3 grid tables, all256sign bytes and both four-byte halves. All16
nibble patterns are included. The native test's810fixture output values
match the saved retained packed-dot build bit for bit, across four formats
and counts1..9. Independent golden checks and output guards also pass. The
control fixture run was not repeated. All254original fixture files and the
protected CPU integer kernel are unchanged; no acceptance tolerance changed.

The first generation-helper attempt compiled the shader but missed the old
constant due to Ada identifier capitalization. The helper was corrected to
match names without case before generating and qualifying the native build.
It records the task-start shader hash for the modified variant.

The matching generation digest supplements focused checks; it is not a new
independent full-checkpoint conformance suite. Optional checkpoint tests
retain their existing environment requirements. No fresh CPU comparison,
16K/32K, full-release or autonomous coding benchmark is claimed. CPU remains
the prior recommendation. Process RSS excludes some driver allocations on
the shared-memory GPU. Driver occupancy was not measured.

See [the evidence](inkling2-vulkan-signs-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-signs/).
'''
for x,y in [('All166other','All 166 other'),('All81focused','All 81 focused'),('covers393,216quad','covers 393,216 quad'),('and1,572,864decoded','and 1,572,864 decoded'),('all256sign','all 256 sign'),('All16','All 16'),("test's810fixture","test's 810 fixture"),('counts1..9','counts 1..9'),('All254original','All 254 original')]:report=report.replace(x,y)
(r/'docs/inkling2-vulkan-signs.md').write_text(report)
if selected:
 p=r/'docs/inference-api.md';s=p.read_text();key='[the GSQ packed-dot comparison](inkling2-vulkan-gsqdot.md).';assert key in s;s=s.replace(key,key+'\nThe packed-dot variant can use equivalent multiply-spread IQ3 sign masks,\npreserving decoded bytes and arithmetic order. See\n[the packed-sign comparison](inkling2-vulkan-signs.md).');p.write_text(s)
 p=r/'docs/inkling2-gsq-selected-evidence.json';v=load(p);v['schema']='model_runner.inkling2_gsq_selected.v24';v['status']='Native IQ3_S/Q4T release uses equivalent multiply-spread sign masks in the packed-dot GSQ kernel. Prior packed dots, scalar fallback, single-subgroup attention, projection batching and expert residency retained. CPU recommendation unchanged; PGO off.';v['vulkan_signs_evaluation']='docs/inkling2-vulkan-signs-evidence.json';v['current_vulkan_measurement']=b;v['current_native_build']={'source_manifest':str((d/'candidate-source-sha256.json').relative_to(r)),'binary_manifest':str((d/'candidate-binary-sha256.json').relative_to(r)),'full_qualification':str((qd/'evidence.json').relative_to(r)),'qualified_cases':81,'selected_query_tile':8,'native_reference_query_tile':4,'packed_relative_head_width':128,'packed_full_subgroup_width':64,'gsq_grid_packed_dots':True,'gsq_packed_signs':True,'hashed_plain_interval_tokens':256,'additional_checkpoint_slots':0};by={c['filter']:c for c in q['cases']};v['validation']['binary_sha256']=q['binary_sha256'];v['validation']['cases']=[by[c['filter']]for c in v['validation']['cases']];save(p,v)
save(o/'state.json',{'status':'complete; packed signs selected'if selected else'complete; no observed gain, previous qualified build restored','evidence':'docs/inkling2-vulkan-signs-evidence.json','qualified_candidate_cases':81,'output_digest_matches':True,'running_jobs':False})
print(json.dumps({'status':'selected'if selected else'restored; no observed rate gain','candidate_prefill_tok_s':b['prefill_tok_s'],'candidate_decode_tok_s':b['decode_tok_s'],'selected_prefill_tok_s':b['prefill_tok_s']if selected else a['prefill_tok_s'],'selected_decode_tok_s':b['decode_tok_s']if selected else a['decode_tok_s'],'single_sample_change_percent':gain}))
