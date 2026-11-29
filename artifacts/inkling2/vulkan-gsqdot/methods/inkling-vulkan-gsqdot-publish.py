from pathlib import Path
import json,hashlib,shutil,re,difflib,tarfile,datetime
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-gsqdot';d=r/'artifacts/inkling2/vulkan-gsqdot'
load=lambda p:json.loads(p.read_text());save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n');sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
a=load(o/'before/baseline-long.json');b=load(o/'candidate-long.json');q=load(o/'qualification/evidence.json');base=load(o/'before/source-sha256.json');cur=load(o/'candidate/source-sha256.json');bins=load(o/'candidate/binary-sha256.json')
assert a['status']==b['status']=='passed'and a['digest']==b['digest']and q['status']=='passed'and q['total']==81 and q['binary_sha256']==b['binary_sha256']
assert a['command'][a['command'].index('speed'):]==b['command'][b['command'].index('speed'):]
assert all(sha(r/n)==h for n,h in cur.items())and all(sha(r/n)==h for n,h in bins.items())and bins['tests/bin/tests']==b['binary_sha256']
s=(o/'candidate-long.stderr').read_text();t=(o/'candidate-long.time').read_text();m=re.search(r'; ([0-9.]+) s wall -- ([0-9.]+) s evaluating.*? and ([0-9.]+) s generating',s);assert m
b.update(wall_s=float(m[1]),prefill_s=float(m[2]),decode_s=float(m[3]),load_s=float(re.search(r'loading took ([0-9.]+) s',s)[1]),peak_process_rss_bytes=int(re.search(r'Maximum resident set size \(kbytes\):\s+(\d+)',t)[1])*1024)
gain={k:100*(b[k]/a[k]-1)for k in ['prefill_tok_s','decode_tok_s']};selected=b['decode_tok_s']>a['decode_tok_s'] and b['prefill_tok_s']>=a['prefill_tok_s']
changes=[n for n in cur if cur[n]!=base[n]];assert len(changes)==5
exact=load(o/'exact-comparison.json');assert exact['status']=='passed'and exact['exact_float_rows']==810 and exact['optional_pipeline_failure_recovery']['status']=='passed'
proof=(o/'packed-proof.log').read_text();scalar=(o/'scalar-proof.log').read_text();failure=(o/'failure-proof.log').read_text()
results=lambda t:[v for v in t.splitlines()if v.startswith('GSQ_BITS ')]
assert all('suite: passed'in t for t in [proof,scalar,failure]);assert results(proof)==results(scalar)==results(failure)and len(results(proof))==810
assert 'INJECTED_OPTIONAL_PIPELINE_ALLOCATION_FAILURE'in failure and 'FAILED_MODULE_RELEASE'in failure and 'SCALAR_PIPELINE_RECOVERY'in failure
seen={'packed_module_bytes':exact['packed_module_bytes'],'scalar_module_bytes':exact['scalar_module_bytes'],'exact_values':810,'simulated_failure_cleanup_and_scalar_recovery':True}

patch=[]
for n in changes:
 p=o/'before'/n;assert sha(p)==base[n];patch.extend(difflib.unified_diff(p.read_text().splitlines(True),(r/n).read_text().splitlines(True),fromfile='a/'+n,tofile='b/'+n))
d.mkdir(exist_ok=True);patchname='candidate.patch'if selected else'rejected-candidate.patch';(d/patchname).write_text(''.join(patch));save(d/'baseline-long.json',a);save(d/'candidate-long.json',b);save(d/'pipeline-proof.json',{'status':'passed','native_cases':seen,'method':'Live GDB module sizes and non-null pipeline handles distinguish the new packed-dot variant and the unchanged scalar module. All810values match in both selections and after an injected optional pipeline-creation failure.'})
for src,dst in [('before/source-sha256.json','task-start-source-sha256.json'),('candidate/source-sha256.json','candidate-source-sha256.json'),('candidate/binary-sha256.json','candidate-binary-sha256.json'),('candidate/integrity.json','candidate-integrity.json'),('before/selected-evidence.json','previous-selected-evidence.json'),('shaders/generation.json','shader-generation.json'),('shaders/compiler.json','shader-compiler.json')]:shutil.copy2(o/src,d/dst)
for n in ['packed-proof.log','scalar-proof.log','failure-proof.log','exact-comparison.json','tests-build.log','root-build.log','shader-generation.log']:shutil.copy2(o/n,d/n)
for ext in ['stderr','stdout','time']:
 shutil.copy2(o/('candidate-long.'+ext),d/('candidate-long.'+ext));shutil.copy2(r/'artifacts/inkling2/vulkan-wave'/('candidate-long.'+ext),d/('baseline-long.'+ext))
qd=d/'qualification';qd.mkdir(exist_ok=True)
for p in(o/'qualification').iterdir():shutil.copy2(p,qd/p.name)
for c in q['cases']:c['log']=str((qd/Path(c['log']).name).relative_to(r))
save(qd/'evidence.json',q)
methods=d/'methods';methods.mkdir(exist_ok=True)
for kind in ['shaders.py','qualify.py','measure.py','freeze.py','proof.gdb','scalar.gdb','failure.gdb','publish.py']:shutil.copy2(Path('/tmp')/('inkling-vulkan-gsqdot-'+kind),methods/('inkling-vulkan-gsqdot-'+kind))
for label,manifest in [('before',base),('candidate',cur)]:
 if (o/(label+'-source.tar.gz')).exists():continue
 with tarfile.open(o/(label+'-source.tar.gz'),'w:gz')as archive:
  for n,h in manifest.items():
   p=r/n
   if sha(p)!=h:p=o/'before'/n
   assert sha(p)==h,(label,n);archive.add(p,arcname=n,recursive=False)
phase={'saved_control':39.844,'candidate':float(re.search(r'FEEDING\s+([0-9.]+) s',s)[1])}
restoration=None
if not selected:
 prior=r/'artifacts/inkling2/obj/gsq-vulkan-wave/candidate';priorbins=load(prior/'binary-sha256.json')
 for n,h in priorbins.items():assert sha(prior/n)==h
 for n in changes:shutil.copy2(o/'before'/n,r/n)
 for n,h in priorbins.items():shutil.copy2(prior/n,r/n);assert sha(r/n)==h
 assert all(sha(r/n)==h for n,h in base.items())
 restoration={'status':'passed','source_inputs_restored':changes,'all_source_and_fixture_hashes_equal_task_start':True,'source_and_fixture_count':len(base),'restored_binary_sha256':priorbins,'canonical_selected_evidence_retained':sha(r/'docs/inkling2-gsq-selected-evidence.json')==sha(o/'before/selected-evidence.json')};save(d/'restoration.json',restoration)
e={'schema':'model_runner.inkling2_vulkan_gsqdot.v1','status':'selected'if selected else'rejected; previous qualified source and binaries restored','finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'checkpoint':load(d/'previous-selected-evidence.json')['checkpoint'],'configuration':{'weights':'GSQ-RCO IQ3_S','kv_cache':'Q4T','loops':3,'backend':'native Vulkan/RADV','device_budget_bytes':12*2**30,'scope_memory_bytes':20*2**30,'swap_bytes':0,'threads':8,'batch':128,'context':2304,'arithmetic':'int8','repack':'none','pgo':'off'},'implementation':['Compile an optional PACKED_DOTS variant of the existing GSQ reference product source. IQ3_S/IQ3_XXS replace four signed-byte scalar products with a native packed four-byte integer dot. IQ4_NL/Q2_0 retain their previous code.','Keep the same integer factors, scales, ordered FP32 FMA streams and binary64 grid final fold. Weight bytes, activation layout, cache keys and tensor buffers are unchanged. All166previous SPIR-V variants remain byte-identical.','Create the optional variant only with enabled integer-dot capability. If its module/pipeline cannot be created, release the attempted shader module and build the unchanged scalar variant in the same engine-owned handles.'],'measurements':{'saved_control':a,'candidate':b},'single_sample_tok_s_change_percent':gain,'feeding_phase_seconds':phase,'verification':load(d/'candidate-integrity.json')|{'qualification':str((qd/'evidence.json').relative_to(r)),'exact_comparison':str((d/'exact-comparison.json').relative_to(r)),'real_generation':'Same64-token digest as the saved native build; no new independent full-checkpoint conformance run.','restoration':restoration},'build':{'candidate_source_manifest':str((d/'candidate-source-sha256.json').relative_to(r)),'candidate_binary_manifest':str((d/'candidate-binary-sha256.json').relative_to(r)),'changed_inputs':changes,'patch':str((d/patchname).relative_to(r)),'recipe':'compile-shaders.sh','full_local_source_snapshots':[str((o/(label+'-source.tar.gz')).relative_to(r))for label in ['before','candidate']]},'selection_rule':'Retain a correctness-qualified candidate with matching generation digest, an observed decode gain and no observed prefill regression. No minimum percentage cutoff. Measurements remain a single-run observation against a saved control, not a confidence interval.','limitations':['One warmup and one measured2048/64candidate pass against a saved control; no control rerun or confidence interval.','No fresh CPU,16K/32K,full-release or autonomous coding benchmark. Prior CPU recommendation remains.','Fallback and pipeline-allocation failure are debugger simulations on the same native GPU. The independent fixtures and protected CPU kernel are unchanged.','Process RSS excludes some driver allocations on this shared-memory GPU. No driver occupancy claim.']}
for key in ['implementation','limitations']:
 e[key]=[s.replace('All166previous','All 166 previous').replace('measured2048/64candidate','measured 2048/64 candidate').replace('CPU,16K/32K,full-release','CPU, 16K/32K, full-release')for s in e[key]]
e['verification']['real_generation']=e['verification']['real_generation'].replace('Same64','Same 64');e['selection_rule']=e['selection_rule'].replace('than2%observed','than 2% observed').replace('than98%of','than 98% of');save(r/'docs/inkling2-vulkan-gsqdot-evidence.json',e)
report=f'''# Native Vulkan packed-dot GSQ products

Status: {'selected after the observed decode improvement'if selected else'not selected; previous qualified source and binaries restored'}.
IQ3_S weights, Q4T and three-loop execution are preserved.

| Same 2,048-token prompt and 64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | {a['prefill_tok_s']:.2f} | {b['prefill_tok_s']:.2f} |
| Decode, tok/s | {a['decode_tok_s']:.2f} | {b['decode_tok_s']:.2f} |
| Prefill plus decode, s | {a['wall_s']:.3f} | {b['wall_s']:.3f} |
| Reported loading, s | {a['load_s']:.3f} | {b['load_s']:.3f} |

Observed rate differences are {gain['prefill_tok_s']:+.1f}% prefill and
{gain['decode_tok_s']:+.1f}% decode. Both outputs have digest `{b['digest']}`.
This is one measured candidate pass after the existing internal warmup,
compared with the saved single-subgroup attention result. The control was
not rerun. Both use eight threads, batch 128, integer activations, context
2304, a 12 GiB device budget and a 20 GiB process scope with swap disabled.
Repacking, drafting and timeline capture are off. No confidence interval or
repeatability claim is made. Selection retains correctness-qualified observed
decode gains without a minimum percentage cutoff, provided prefill does not
regress in the measured comparison. This is not a statistical test. Existing phase accounting reports
{phase['saved_control']:.3f} s of feed-forward work in the control and
{phase['candidate']:.3f} s in the candidate, including host and GPU work.

The optional `PACKED_DOTS` compilation reuses the GSQ reference-product source.
IQ3_S and IQ3_XXS already decode four signed grid weights into one packed word.
Instead of extracting four pairs of signed bytes and multiplying them one at
a time, the new variant uses `dotPacked4x8EXT`. Compiled SPIR-V contains a
signed packed-four-byte `OpSDot`. Integer factors, half scales, activation
layout, ordered FP32 FMA streams and the binary64 grid fold remain unchanged.
IQ4_NL and Q2_0 keep their previous arithmetic. All166previous SPIR-V variants
remain byte-identical; one optional variant is added. No weights are expanded
to floating point, no tensor buffer is added and no second runtime is used.

The native device must have enabled integer-dot capability before attempting
the new module and pipeline. A failed optional attempt releases its module
before building the original scalar variant. Both use the existing GSQ handles,
dispatch layout and engine cleanup. Devices without the capability retain the
original scalar module. Existing expert ownership, physical cache keys,
routing, attention and session semantics are unchanged.

All81focused registered checks passed on the final build. A diagnostic native
test compares810result values across IQ4_NL/Q2_0/IQ3_S/IQ3_XXS, counts1..9,
against independent fixtures and untouched output guards. GDB selects the
unchanged scalar module after the ordinary reference pipeline is created;
every result bit matches the packed-dot variant. A second debugger run returns
an allocation error from just the optional GSQ pipeline-creation call. Execution
releases that attempted module, creates the scalar pipeline and returns the
same810result bits. These are debugger controls on the same GPU, not claims
of a second hardware test or actual memory exhaustion.

The original grid fixture tolerance is unchanged. Exact packed/scalar equality
is an additional comparison, not a replacement reference fixture. All254
original fixture files and the protected CPU integer kernel are unchanged.
Release binaries have no compiler coverage/profile runtime symbols. Shader
commands, installed compiler hash, source manifests and binary hashes are
recorded. The existing build and shader writer remain in use.

The matching generation digest supplements focused checks; it is not a new
independent full-checkpoint conformance suite. Optional checkpoint tests keep
their existing environment requirements. No fresh CPU comparison,16K/32K,
full-release or autonomous coding benchmark is claimed. CPU remains the prior
recommendation. Process RSS excludes some driver allocations on the shared
memory GPU. No driver occupancy change is claimed.

See [the evidence](inkling2-vulkan-gsqdot-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-gsqdot/).
'''
for x,y in [('All166previous','All 166 previous'),('All81focused','All 81 focused'),('compares810result','compares 810 result'),('counts1..9','counts 1..9'),('same810result','same 810 result'),('All254','All 254'),('comparison,16K','comparison, 16K')]:report=report.replace(x,y)
(r/'docs/inkling2-vulkan-gsqdot.md').write_text(report)
if selected:
 p=r/'docs/inference-api.md';s=p.read_text();key='[the single-subgroup attention comparison](inkling2-vulkan-wave.md).';assert key in s;s=s.replace(key,key+'\nNative GSQ grid products can use an optional packed signed-byte dot kernel\nwhen the device enables it. Ordered scales and floating folds stay unchanged;\nfailed optional creation retains the scalar variant. See\n[the GSQ packed-dot comparison](inkling2-vulkan-gsqdot.md).');p.write_text(s)
 p=r/'docs/inkling2-gsq-selected-evidence.json';v=load(p);v['schema']='model_runner.inkling2_gsq_selected.v23';v['status']='Native IQ3_S/Q4T release adds optional packed signed-byte dots for GSQ grid products, with scalar fallback. Prior single-subgroup attention, projection batching and expert residency retained. CPU recommendation unchanged; PGO off.';v['vulkan_gsqdot_evaluation']='docs/inkling2-vulkan-gsqdot-evidence.json';v['current_vulkan_measurement']=b;v['current_native_build']={'source_manifest':str((d/'candidate-source-sha256.json').relative_to(r)),'binary_manifest':str((d/'candidate-binary-sha256.json').relative_to(r)),'full_qualification':str((qd/'evidence.json').relative_to(r)),'qualified_cases':81,'selected_query_tile':8,'native_reference_query_tile':4,'packed_relative_head_width':128,'packed_full_subgroup_width':64,'gsq_grid_packed_dots':True,'hashed_plain_interval_tokens':256,'additional_checkpoint_slots':0};by={c['filter']:c for c in q['cases']};v['validation']['binary_sha256']=q['binary_sha256'];v['validation']['cases']=[by[c['filter']]for c in v['validation']['cases']];save(p,v)
save(o/'state.json',{'status':'complete; GSQ packed dots selected'if selected else'complete; experiment rejected and previous qualified build restored','evidence':'docs/inkling2-vulkan-gsqdot-evidence.json','qualified_candidate_cases':81,'output_digest_matches':True,'running_jobs':False})
print(json.dumps({'status':'selected'if selected else'rejected and restored','candidate_prefill_tok_s':b['prefill_tok_s'],'candidate_decode_tok_s':b['decode_tok_s'],'selected_prefill_tok_s':b['prefill_tok_s']if selected else a['prefill_tok_s'],'selected_decode_tok_s':b['decode_tok_s']if selected else a['decode_tok_s'],'single_sample_change_percent':gain}))
