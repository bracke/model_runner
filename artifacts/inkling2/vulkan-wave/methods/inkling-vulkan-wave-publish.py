from pathlib import Path
import json,hashlib,shutil,re,difflib,tarfile,datetime
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-wave';d=r/'artifacts/inkling2/vulkan-wave'
load=lambda p:json.loads(p.read_text());save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n');sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
a=load(o/'before/baseline-long.json');b=load(o/'candidate-long.json');q=load(o/'qualification/evidence.json');base=load(o/'before/source-sha256.json');cur=load(o/'candidate/source-sha256.json');bins=load(o/'candidate/binary-sha256.json')
assert a['status']==b['status']=='passed'and a['digest']==b['digest']and q['status']=='passed'and q['total']==81 and q['binary_sha256']==b['binary_sha256']
assert a['command'][a['command'].index('speed'):]==b['command'][b['command'].index('speed'):]
assert all(sha(r/n)==h for n,h in cur.items())and all(sha(r/n)==h for n,h in bins.items())and bins['tests/bin/tests']==b['binary_sha256']
s=(o/'candidate-long.stderr').read_text();t=(o/'candidate-long.time').read_text();m=re.search(r'; ([0-9.]+) s wall -- ([0-9.]+) s evaluating.*? and ([0-9.]+) s generating',s);assert m
b.update(wall_s=float(m[1]),prefill_s=float(m[2]),decode_s=float(m[3]),load_s=float(re.search(r'loading took ([0-9.]+) s',s)[1]),peak_process_rss_bytes=int(re.search(r'Maximum resident set size \(kbytes\):\s+(\d+)',t)[1])*1024)
gain={k:100*(b[k]/a[k]-1)for k in ['prefill_tok_s','decode_tok_s']};selected=b['prefill_tok_s']>a['prefill_tok_s']*1.01 and b['wall_s']<a['wall_s']
changes=[n for n in cur if cur[n]!=base[n]];assert len(changes)==11
proof=(o/'pipeline-proof.log').read_text();seen=[];assert 'suite: passed'in proof
for section in proof.split('SINGLE_WAVE_ATTENTION_CALL')[1:]:
 vals=re.findall(r'\$\d+ = ([^\n]+)',section);assert len(vals)>=7 and vals[:4]==['128','128','128','16000']
 handles=[int(re.search(r'0x([0-9a-f]+)',v)[1],16)for v in vals[4:7]];assert all(handles)and len(set(handles))==3
 seen.append({'positions':128,'head_size':128,'live_new_module_pipeline_and_distinct_legacy':True})
assert len(seen)==8
section=proof.split('FULL_SUBGROUP_PIPELINE_REQUEST')[1];v=re.findall(r'\$\d+ = ([^\n]+)',section)[:5];assert v[0:2]==['64','2']and int(v[2])!=0 and v[3:5]==['32','64']
fallback=(o/'fallback-proof.log').read_text();assert 'suite: passed'in fallback and 'SIMULATED_NO_FULL_64'in fallback
for section in fallback.split('FALLBACK_ATTENTION_CALL')[1:]:
 vals=re.findall(r'\$\d+ = ([^\n]+)',section);assert len(vals)>=7 and vals[:4]==['128','128','128','16000'];handles=[int(re.search(r'0x([0-9a-f]+)',v)[1],16)for v in vals[4:7]];assert handles[0]==handles[1]==0 and handles[2]!=0

patch=[]
for n in changes:
 p=o/'before'/n;assert sha(p)==base[n];patch.extend(difflib.unified_diff(p.read_text().splitlines(True),(r/n).read_text().splitlines(True),fromfile='a/'+n,tofile='b/'+n))
d.mkdir(exist_ok=True);patchname='candidate.patch'if selected else'rejected-candidate.patch';(d/patchname).write_text(''.join(patch));save(d/'baseline-long.json',a);save(d/'candidate-long.json',b);save(d/'pipeline-proof.json',{'status':'passed','native_cases':seen,'method':'Live GDB reads show required64/full flags2, supported range32..64 and a live new pipeline. Debugger-simulated unavailability leaves the new module/pipeline null and retains a live legacy pipeline; the same attention comparison passes.'})
for src,dst in [('before/source-sha256.json','task-start-source-sha256.json'),('candidate/source-sha256.json','candidate-source-sha256.json'),('candidate/binary-sha256.json','candidate-binary-sha256.json'),('candidate/integrity.json','candidate-integrity.json'),('before/selected-evidence.json','previous-selected-evidence.json'),('shaders/generation.json','shader-generation.json'),('shaders/compiler.json','shader-compiler.json')]:shutil.copy2(o/src,d/dst)
for n in ['attention-regression.log','pipeline-proof.log','fallback-proof.log','tests-build.log','root-build.log','shader-generation.log','driver-stats.log','subgroup-properties.txt','qualification-filter-error.log']:shutil.copy2(o/n,d/n)
for ext in ['stderr','stdout','time']:
 shutil.copy2(o/('candidate-long.'+ext),d/('candidate-long.'+ext));shutil.copy2(r/'artifacts/inkling2/vulkan-head'/('candidate-long.'+ext),d/('baseline-long.'+ext))
qd=d/'qualification';qd.mkdir(exist_ok=True)
for p in(o/'qualification').iterdir():shutil.copy2(p,qd/p.name)
for c in q['cases']:c['log']=str((qd/Path(c['log']).name).relative_to(r))
save(qd/'evidence.json',q)
methods=d/'methods';methods.mkdir(exist_ok=True)
for kind in ['shaders.py','qualify.py','measure.py','freeze.py','proof.gdb','publish.py','fallback.gdb']:shutil.copy2(Path('/tmp')/('inkling-vulkan-wave-'+kind),methods/('inkling-vulkan-wave-'+kind))
for label,manifest in [('before',base),('candidate',cur)]:
 with tarfile.open(o/(label+'-source.tar.gz'),'w:gz')as archive:
  for n,h in manifest.items():
   p=r/n
   if sha(p)!=h:p=o/'before'/n
   assert sha(p)==h,(label,n);archive.add(p,arcname=n,recursive=False)
phase={'saved_control':50.800,'candidate':float(re.search(r'ATTENDING\s+([0-9.]+) s',s)[1])}
restoration=None
if not selected:
 prior=r/'artifacts/inkling2/obj/gsq-vulkan-head/candidate';priorbins=load(prior/'binary-sha256.json')
 for n,h in priorbins.items():assert sha(prior/n)==h
 for n in changes:shutil.copy2(o/'before'/n,r/n)
 for n,h in priorbins.items():shutil.copy2(prior/n,r/n);assert sha(r/n)==h
 assert all(sha(r/n)==h for n,h in base.items())
 restoration={'status':'passed','source_inputs_restored':changes,'all_source_and_fixture_hashes_equal_task_start':True,'source_and_fixture_count':len(base),'restored_binary_sha256':priorbins,'canonical_selected_evidence_retained':sha(r/'docs/inkling2-gsq-selected-evidence.json')==sha(o/'before/selected-evidence.json')};save(d/'restoration.json',restoration)
e={'schema':'model_runner.inkling2_vulkan_wave.v1','status':'selected'if selected else'rejected; previous qualified source and binaries restored','finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'checkpoint':load(d/'previous-selected-evidence.json')['checkpoint'],'configuration':{'weights':'GSQ-RCO IQ3_S','kv_cache':'Q4T','loops':3,'backend':'native Vulkan/RADV','device_budget_bytes':12*2**30,'scope_memory_bytes':20*2**30,'swap_bytes':0,'threads':8,'batch':128,'context':2304,'arithmetic':'int8','repack':'none','pgo':'off'},'implementation':['Retain the enabled full-compute-subgroup range in the existing device context. Has_Full_Subgroups validates the range and power-of-two width and returnsFalse after close. Feature-disabled logical-device fallback leaves the range empty.','Add an optional fixed128-wide relative-attention variant using one full64-lane subgroup. Require both enabled capability and native pipeline availability, with the64-lane width and full-subgroup flags chained at pipeline creation.','Omit unused cross-subgroup shared arrays: declared workspace falls from10240to6144bytes. Preserve existing per-row subgroup reductions and attention equations. All165previous SPIR-V variants stay byte-identical.','Use the existing engine module/pipeline ownership and cleanup. Other dimensions, unavailable capabilities and failed optional allocation retain the original native kernels. Inkling single-query decode is unchanged.'],'measurements':{'saved_control':a,'candidate':b},'single_sample_tok_s_change_percent':gain,'attention_phase_seconds':phase,'verification':load(d/'candidate-integrity.json')|{'qualification':str((qd/'evidence.json').relative_to(r)),'pipeline_proof':str((d/'pipeline-proof.json').relative_to(r)),'fallback_proof':str((d/'fallback-proof.log').relative_to(r)),'real_generation':'Same64-token digest as the saved native build; no new independent full-checkpoint conformance run.','restoration':restoration},'build':{'candidate_source_manifest':str((d/'candidate-source-sha256.json').relative_to(r)),'candidate_binary_manifest':str((d/'candidate-binary-sha256.json').relative_to(r)),'changed_inputs':changes,'patch':str((d/patchname).relative_to(r)),'recipe':'compile-shaders.sh','full_local_source_snapshots':[str((o/(label+'-source.tar.gz')).relative_to(r))for label in ['before','candidate']]},'selection_rule':'Select only with matching generation digest, all focused checks passing, more than1%observed prefill gain and lower measured prefill-plus-decode time. Otherwise retain the previous build. This threshold is a selection policy, not a confidence interval.','limitations':['One warmup and one measured2048/64candidate pass against a saved control; no control rerun or confidence interval.','Single-token decode uses its unchanged kernel; its rate difference is an observed sample.','No fresh CPU,16K/32K,full-release or autonomous coding benchmark. Prior CPU recommendation remains.','Declared workspace sizes do not establish driver occupancy. Baseline driver statistics were collected in a separate untimed diagnostic; timing has no RADV_DEBUG option.','Native Linux/RADV tested; Windows/unsupported-host bodies keep the new query unavailable by default but were not executed on those hosts.']}
for key in ['implementation','limitations']:
 e[key]=[s.replace('returnsFalse','returns False').replace('fixed128','fixed 128').replace('full64','full 64').replace('the64','the 64').replace('from10240to6144bytes','from 10,240 to 6,144 bytes').replace('All165previous','All 165 previous').replace('measured2048/64candidate','measured 2048/64 candidate').replace('CPU,16K/32K,full-release','CPU, 16K/32K, full-release')for s in e[key]]
e['verification']['real_generation']=e['verification']['real_generation'].replace('Same64','Same 64');e['selection_rule']=e['selection_rule'].replace('than1%observed','than 1% observed');save(r/'docs/inkling2-vulkan-wave-evidence.json',e)
report=f'''# Native single-subgroup Vulkan attention

Status: {'selected after the observed prefill improvement'if selected else'not selected; previous qualified source and binaries restored'}.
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
compared with the saved fixed-head attention result. The control was not
rerun. Both use eight threads, batch 128, integer activations, context 2304,
a 12 GiB device budget and a 20 GiB process scope with swap disabled.
Repacking, drafting and timeline capture are off. No confidence interval or
repeatability claim is made. Selection requires more than 1% observed prefill
gain and lower prefill-plus-decode time; this is not a statistical test.
Inkling single-token decode uses its unchanged kernel. Existing phase
accounting reports {phase['saved_control']:.3f} s of attention in the control
and {phase['candidate']:.3f} s in the candidate. These include host work as
well as GPU execution; no extra device-timeline pass was started.

The optional variant reuses the existing128-wide relative-attention source,
but uses one full64-lane subgroup for its64-invocation workgroup. Each row
keeps its hardware max/add reductions. Removing unused cross-subgroup arrays
reduces declared shared workspace from10,240to6,144bytes. It adds no persistent
tensor buffer, floating weight expansion or host/device transfer. All165
previous SPIR-V variants remain byte-identical. Baseline driver statistics
reported10KiBof LDS for the old variant. That was a separate untimed diagnostic;
no RADV_DEBUG setting is active during timing. Driver occupancy changes are
not claimed from source declarations.

The platform context retains the reported full-subgroup range only after
size control and full subgroups were actually enabled. The GNATdoc-documented
`Has_Full_Subgroups` query rejects widths outside the range and non-powers
of two, and returns False after close. Logical-device feature fallback keeps
its range empty. Unsupported/Windows bodies report unavailable by default.
The existing32-lane capability query retains its behavior.

Module and pipeline creation require a full64-lane compute subgroup to be
available. Pipeline creation explicitly chains required width64 and sets the
full-subgroup stage flag, then clears these fields before creating unrelated
pipelines. The new pipeline is selected only for relative attention with
more than one workgroup row and128-wide query/value heads. Failed optional
creation or unsupported capabilities retain the old kernel. Existing engine
ownership releases both the new pipeline and module.

All81focused registered checks passed. The retained attention test compares
278,016values against single-row execution at counts2/3/7/8/9/17/128,
origins0/97 and windows0/65, with257cached cells and three GQA heads. Causal
cases compare every row; noncausal cases compare the final row. The maximum
difference is9.53674e-7within the unchanged1e-6bound. Recorded and direct
batches match exactly, and target tails stay untouched. The original scalar
equation and1,536comparisons pass. The added platform test checks unopened
and closed capability state and invalid subgroup widths.

GDB verifies physical default64, supported range32..64, required64/full flags2
and live new module/pipeline handles. A separate debugger run simulates an
unavailable64-lane full-subgroup capability; the new module/pipeline remain
null, the legacy pipeline is live and the same attention comparisons pass.
This is a simulated fallback on the same GPU, not a second hardware result.
The protected CPU integer kernel and254original fixture files are unchanged;
release binaries have no compiler coverage/profile runtime symbols.

The matching generation digest supplements focused checks; it is not a new
independent full-checkpoint conformance suite. Optional checkpoint tests keep
their existing environment requirements. No fresh CPU comparison,16K/32K,
full-release or autonomous coding benchmark is claimed. CPU remains the prior
recommendation. Linux/RADV was tested; the other platform bodies were not
executed on their respective hosts. Process RSS excludes some driver memory
on the shared-memory GPU.

The pipeline contract follows the official Vulkan documentation for
[required subgroup size](https://docs.vulkan.org/refpages/latest/refpages/source/VkPipelineShaderStageRequiredSubgroupSizeCreateInfo.html)
and [full subgroups](https://docs.vulkan.org/spec/latest/chapters/shaders.html).
See [the evidence](inkling2-vulkan-wave-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-wave/).
'''
for x,y in [('existing128','existing 128'),('full64','full 64'),('its64','its 64'),('from10,240to6,144bytes','from 10,240 to 6,144 bytes'),('All165','All 165'),('reported10KiBof','reported 10 KiB of'),('existing32','existing 32'),('width64','width 64'),('and128','and 128'),('All81focused','All 81 focused'),('278,016values','278,016 values'),('counts2/','counts 2/'),('origins0/97','origins 0/97'),('windows0/65','windows 0/65'),('with257cached','with 257 cached'),('is9.53674e-7within','is 9.53674e-7 within'),('unchanged1e-6bound','unchanged 1e-6 bound'),('and1,536comparisons','and 1,536 comparisons'),('default64','default 64'),('range32..64','range 32..64'),('required64/full flags2','required 64/full flags 2'),('unavailable64','unavailable 64'),('and254original','and 254 original'),('comparison,16K','comparison, 16K')]:report=report.replace(x,y)
(r/'docs/inkling2-vulkan-wave.md').write_text(report)
if selected:
 p=r/'docs/inference-api.md';s=p.read_text();key='[the 128-wide attention comparison](inkling2-vulkan-head.md).';assert key in s;s=s.replace(key,key+'\nOn devices supporting enabled full64-lane compute subgroups, an optional\nsingle-subgroup variant omits unused reduction workspace. The capability\nquery validates the width; unavailable pipelines keep the existing kernel.\nSee [the single-subgroup attention comparison](inkling2-vulkan-wave.md).'.replace('full64','full 64'));p.write_text(s)
 p=r/'docs/inkling2-gsq-selected-evidence.json';v=load(p);v['schema']='model_runner.inkling2_gsq_selected.v22';v['status']='Native IQ3_S/Q4T release adds 128-wide Vulkan relative attention using one guarded full 64-lane subgroup; prior projection batching, one-row decode attention and expert residency retained. CPU recommendation unchanged; PGO off.';v['vulkan_wave_evaluation']='docs/inkling2-vulkan-wave-evidence.json';v['current_vulkan_measurement']=b;v['current_native_build']={'source_manifest':str((d/'candidate-source-sha256.json').relative_to(r)),'binary_manifest':str((d/'candidate-binary-sha256.json').relative_to(r)),'full_qualification':str((qd/'evidence.json').relative_to(r)),'qualified_cases':81,'selected_query_tile':8,'native_reference_query_tile':4,'packed_relative_head_width':128,'packed_full_subgroup_width':64,'hashed_plain_interval_tokens':256,'additional_checkpoint_slots':0};by={c['filter']:c for c in q['cases']};v['validation']['binary_sha256']=q['binary_sha256'];v['validation']['cases']=[by[c['filter']]for c in v['validation']['cases']];save(p,v)
save(o/'state.json',{'status':'complete; single-subgroup attention selected'if selected else'complete; experiment rejected and previous qualified build restored','evidence':'docs/inkling2-vulkan-wave-evidence.json','qualified_candidate_cases':81,'output_digest_matches':True,'running_jobs':False})
print(json.dumps({'status':'selected'if selected else'rejected and restored','candidate_prefill_tok_s':b['prefill_tok_s'],'candidate_decode_tok_s':b['decode_tok_s'],'selected_prefill_tok_s':b['prefill_tok_s']if selected else a['prefill_tok_s'],'selected_decode_tok_s':b['decode_tok_s']if selected else a['decode_tok_s'],'single_sample_change_percent':gain}))
