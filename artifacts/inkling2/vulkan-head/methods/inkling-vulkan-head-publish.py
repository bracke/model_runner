from pathlib import Path
import json,hashlib,shutil,re,difflib,tarfile,datetime
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-vulkan-head';d=r/'artifacts/inkling2/vulkan-head'
load=lambda p:json.loads(p.read_text());save=lambda p,x:p.write_text(json.dumps(x,indent=2)+'\n');sha=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
a=load(o/'before/baseline-long.json');b=load(o/'candidate-long.json');q=load(o/'qualification/evidence.json');assert a['status']==b['status']=='passed'and a['digest']==b['digest'];assert a['prompt_tokens']==b['prompt_tokens']==2048 and a['generated_tokens']==b['generated_tokens']==64
assert a['command'][a['command'].index('speed'):]==b['command'][b['command'].index('speed'):];assert q['status']=='passed'and q['total']==80 and q['binary_sha256']==b['binary_sha256']
base=load(o/'before/source-sha256.json');cur=load(o/'candidate/source-sha256.json');bins=load(o/'candidate/binary-sha256.json');assert all(sha(r/n)==h for n,h in cur.items())and all(sha(r/n)==h for n,h in bins.items())and bins['tests/bin/tests']==b['binary_sha256']
s=(o/'candidate-long.stderr').read_text();t=(o/'candidate-long.time').read_text();m=re.search(r'; ([0-9.]+) s wall -- ([0-9.]+) s evaluating.*? and ([0-9.]+) s generating',s);assert m
b.update(wall_s=float(m[1]),prefill_s=float(m[2]),decode_s=float(m[3]),load_s=float(re.search(r'loading took ([0-9.]+) s',s)[1]),peak_process_rss_bytes=int(re.search(r'Maximum resident set size \(kbytes\):\s+(\d+)',t)[1])*1024)
assert b['prefill_tok_s']>a['prefill_tok_s']*1.01 and b['wall_s']<a['wall_s'],('Insufficient benefit to select extra complexity',a,b)
changes=[n for n in cur if cur[n]!=base[n]];assert len(changes)==9,changes
proof=(o/'pipeline-proof.log').read_text();seen=[];assert 'suite: passed'in proof
for section in proof.split('FIXED_HEAD_ATTENTION_CALL')[1:]:
 vals=re.findall(r'\$\d+ = ([^\n]+)',section)
 if len(vals)>=7:
  assert vals[:4]==['128','128','128','16000'];handles=[int(re.search(r'0x([0-9a-f]+)',v)[1],16)for v in vals[4:7]];assert all(handles)and len(set(handles))==3;seen.append({'positions':128,'head_size':128,'value_size':128,'relative_at':16000,'fixed_module_pipeline_nonnull_and_legacy_distinct':True})
assert len(seen)==8
patch=[]
for n in changes:
 p=o/'before'/n;assert sha(p)==base[n];patch.extend(difflib.unified_diff(p.read_text().splitlines(True),(r/n).read_text().splitlines(True),fromfile='a/'+n,tofile='b/'+n))
d.mkdir(exist_ok=True);(d/'candidate.patch').write_text(''.join(patch));save(d/'baseline-long.json',a);save(d/'candidate-long.json',b);save(d/'pipeline-proof.json',{'status':'passed','native_cases':seen,'method':'Live GDB reads of native128-wide module/pipeline and legacy pipeline at128-position API calls, with the expanded numerical test passing. The frozen selector uses this variant only for relative workgroups with more than one row and both head widths128.'})
for src,dst in [('before/source-sha256.json','task-start-source-sha256.json'),('candidate/source-sha256.json','source-sha256.json'),('candidate/binary-sha256.json','binary-sha256.json'),('candidate/integrity.json','integrity.json'),('before/selected-evidence.json','previous-selected-evidence.json'),('shaders/generation.json','shader-generation.json'),('shaders/compiler.json','shader-compiler.json')]:shutil.copy2(o/src,d/dst)
for n in ['relative-regression.log','fixed-relative-regression.log','pipeline-proof.log','tests-build.log','relative-tests-build.log','fixture-tests-build.log','root-build.log','shader-generation-relative.log']:shutil.copy2(o/n,d/n)
for ext in ['stderr','stdout','time']:
 shutil.copy2(o/('candidate-long.'+ext),d/('candidate-long.'+ext));shutil.copy2(r/'artifacts/inkling2/vulkan-query'/('candidate-long.'+ext),d/('baseline-long.'+ext))
qd=d/'qualification';qd.mkdir(exist_ok=True)
for p in(o/'qualification').iterdir():shutil.copy2(p,qd/p.name)
for c in q['cases']:c['log']=str((qd/Path(c['log']).name).relative_to(r))
save(qd/'evidence.json',q)
methods=d/'methods';methods.mkdir(exist_ok=True)
for kind in ['shaders.py','qualify.py','measure.py','freeze.py','proof.gdb','publish.py']:shutil.copy2(Path('/tmp')/('inkling-vulkan-head-'+kind),methods/('inkling-vulkan-head-'+kind))
for label,manifest in [('before',base),('candidate',cur)]:
 with tarfile.open(o/(label+'-source.tar.gz'),'w:gz')as archive:
  for n,h in manifest.items():
   p=r/n
   if sha(p)!=h:p=o/'before'/n
   assert sha(p)==h,(label,n);archive.add(p,arcname=n,recursive=False)
gain={k:100*(b[k]/a[k]-1)for k in ['prefill_tok_s','decode_tok_s']};integrity=load(d/'integrity.json')
e={'schema':'model_runner.inkling2_vulkan_head.v1','status':'qualified; fixed 128-wide relative attention selected','finished_at':datetime.datetime.now(datetime.timezone.utc).isoformat(),'checkpoint':load(d/'previous-selected-evidence.json')['checkpoint'],'configuration':{'weights':'GSQ-RCO IQ3_S','kv_cache':'Q4T','loops':3,'backend':'native Vulkan/RADV','device_budget_bytes':12*2**30,'scope_memory_bytes':20*2**30,'swap_bytes':0,'threads':8,'batch':128,'context':2304,'arithmetic':'int8','repack':'none','pgo':'off'},'implementation':['Compile the existing packed attention source with fixed128-wide query/value heads and relative attention. Retain the existing equations, masking and ordered folds.','Shared query/reduction workspace falls from14KiB to10KiB. Private value arrays keep two components per lane instead of four. A constant relative branch lets the driver remove unused non-relative query-transform scratch. Driver register counts and occupancy are not measured.','Select only relative workgroups with more than one row and query/value head widths128, and an available optional pipeline. Standalone and recorded dispatch share the selector; plain, generic and single-row fallbacks remain.','Use the existing module/pipeline ownership and cleanup, without new tensor buffers or floating weight expansion. All164oldSPIR-V variants remain byte-identical.'],'measurements':{'saved_control':a,'candidate':b},'single_sample_tok_s_change_percent':gain,'attention_phase_seconds':{'saved_control':57.514,'candidate':50.800},'verification':integrity|{'qualification':str((qd/'evidence.json').relative_to(r)),'pipeline_proof':str((d/'pipeline-proof.json').relative_to(r)),'numerical_cases':'278016values compared with retained single-row execution at counts2/3/7/8/9/17/128, origins0/97 and windows0/65. Causal cases compare every row; noncausal cases compare the final row because their asking positions differ from standalone controls. Recorded and standalone batches are bit-exact and output tails stay untouched.','real_generation':'Same64-token digest as saved native build; no new independent full-checkpoint conformance run.'},'build':{'source_manifest':str((d/'source-sha256.json').relative_to(r)),'binary_manifest':str((d/'binary-sha256.json').relative_to(r)),'changed_inputs':changes,'patch':str((d/'candidate.patch').relative_to(r)),'recipe':'compile-shaders.sh','full_local_source_snapshots':[str((o/(label+'-source.tar.gz')).relative_to(r))for label in ['before','candidate']]},'selection':'Retain the measured native GPU prefill improvement. CPU recommendation is unchanged.','limitations':['One candidate warmup and one measured2048/64pass against a saved control, without a control rerun, repeatability claim or confidence interval.','Inkling single-token decode keeps its previous pipeline. A decode rate difference is an observed sample, not evidence of a decode-kernel improvement.','Shared-workspace sizes are source declarations; driver register usage and occupancy were not profiled.','No newCPU comparison,16K/32K/full-release or autonomous coding benchmark. Process RSS does not include all driver memory on the shared-memory GPU.']}
for key in ['implementation','limitations']:
 e[key]=[s.replace('fixed128','fixed 128').replace('from14KiB to10KiB','from 14 KiB to 10 KiB').replace('widths128','widths 128').replace('All164oldSPIR-V','All 164 old SPIR-V').replace('measured2048/64pass','measured 2048/64 pass').replace('newCPU comparison,16K','new CPU comparison, 16K')for s in e[key]]
e['verification']['real_generation']=e['verification']['real_generation'].replace('Same64','Same 64');e['verification']['numerical_cases']=e['verification']['numerical_cases'].replace('278016values','278,016 values').replace('counts2/','counts 2/').replace('origins0/97','origins 0/97').replace('windows0/65','windows 0/65');save(r/'docs/inkling2-vulkan-head-evidence.json',e)
report=f'''# Native 128-wide Vulkan relative attention

Inkling's batched relative attention can use a fixed128-wide compilation of
the existing packed kernel. It keeps IQ3_S weights, Q4T and three loops.

| Same 2,048-token prompt and64 output tokens | Saved control | Candidate |
| --- | ---: | ---: |
| Prefill, tok/s | {a['prefill_tok_s']:.2f} | {b['prefill_tok_s']:.2f} |
| Decode, tok/s | {a['decode_tok_s']:.2f} | {b['decode_tok_s']:.2f} |
| Prefill plus decode, s | {a['wall_s']:.3f} | {b['wall_s']:.3f} |
| Reported loading, s | {a['load_s']:.3f} | {b['load_s']:.3f} |

The observed changes are {gain['prefill_tok_s']:+.1f}% prefill and
{gain['decode_tok_s']:+.1f}% decode. Both outputs have digest `{b['digest']}`.
This is one measured candidate pass after the existing internal warmup,
compared with the saved four-query projection result. The control was not
rerun. Both use eight threads, batch128, integer activations, context2304,
a12GiB device budget and20GiB process scope with swap disabled. Repacking,
drafting and timeline capture are off. No confidence interval is claimed.
The existing phase accounting reports57.514s of attention in the saved control
and50.800s in the candidate. This includes host work as well as device execution;
no extra device-timeline pass was run.
The single-token pipeline is unchanged for Inkling; its observed decode-rate
difference does not establish a separate decode optimization.

The generic kernel reserves256 query coordinates per row and four private
value components per lane. The fixed variant reserves128 coordinates and
two value components, retaining the same mathematical loops, relative bias,
softmax sinks, masking, chronological folds and output layout. Declared shared
workspace falls from14KiB to10KiB per workgroup. Compile-time relative mode
also lets the driver eliminate unused non-relative query-transform scratch.
Driver register counts and occupancy were not measured.

Selection requires valid relative metadata, query/value widths exactly128,
more than one workgroup row and an available optional pipeline. Direct and
recorded dispatch use the same selector. Plain, generic and single-row paths
remain available. Existing native module/pipeline ownership handles creation
and cleanup. No persistent tensor buffer or floating weight expansion is
added, and all164 previous SPIR-V variants remain byte-identical.

All80focused registered checks passed. The expanded test compares278,016
values against retained single-row execution at counts2/3/7/8/9/17/128,
origins0/97 and windows0/65, with257cached cells and three GQA heads. Causal
cases compare every row; noncausal cases compare the final row because its
asking position agrees with the single-query control. The maximum absolute
difference is9.53674e-7, within the unchanged1e-6bound. Different window/tile
folds need not be bit-identical. Recorded and direct batches match exactly;
output tails remain untouched. The prior scalar equation and1,536existing
comparisons pass. Live GDB inspection confirms the new module and pipeline.
The protected CPU integer kernel and254original fixture files are unchanged.
Release binaries have no compiler coverage/profile runtime symbols.

A test-only metadata-address typo initially stopped the expanded fixture
before the new kernel. It was corrected before qualification or timing;
no mathematical acceptance bound changed.

The matching generation digest supplements focused checks; it is not a new
independent full-checkpoint conformance run. Optional checkpoint tests retain
their existing environment requirements. CPU remains the prior recommendation;
no fresh CPU,16K/32K,full-release or autonomous coding benchmark is claimed.
Process RSS excludes some driver allocations on the shared-memory GPU.
See [the evidence](inkling2-vulkan-head-evidence.json) and
[patch, logs and methods](../artifacts/inkling2/vulkan-head/).
'''
for x,y in [('Native128','Native 128'),('fixed128','fixed 128'),('and64','and 64'),('batch128','batch 128'),('context2304','context 2304'),('a12GiB','a 12 GiB'),('and20GiB','and 20 GiB'),('reserves256','reserves 256'),('reserves128','reserves 128'),('from14KiB to10KiB','from 14 KiB to 10 KiB'),('exactly128','exactly 128'),('all164','all 164'),('All80focused','All 80 focused'),('compares278,016','compares 278,016'),('counts2/','counts 2/'),('origins0/97','origins 0/97'),('windows0/65','windows 0/65'),('with257cached','with 257 cached'),('is9.53674e-7','is 9.53674e-7'),('unchanged1e-6bound','unchanged 1e-6 bound'),('and1,536existing','and 1,536 existing'),('and254original','and 254 original'),('CPU,16K/32K,full-release','CPU, 16K/32K, full-release'),('reports57.514s','reports 57.514 s'),('and50.800s','and 50.800 s')]:report=report.replace(x,y)
(r/'docs/inkling2-vulkan-head.md').write_text(report)
p=r/'docs/inference-api.md';s=p.read_text();key='[the GPU projection batching comparison](inkling2-vulkan-query.md).';assert key in s;s=s.replace(key,key+'\nRelative packed attention with multiple workgroup rows and128-wide query/value\nheads can use a fixed kernel with smaller shared and private workspaces. Direct\nand recorded dispatch share the guarded selection and retain existing fallbacks.\nSee [the128-wide attention comparison](inkling2-vulkan-head.md).'.replace('and128','and 128').replace('[the128','[the 128'));p.write_text(s)
p=r/'docs/inkling2-gsq-selected-evidence.json';v=load(p);v['schema']='model_runner.inkling2_gsq_selected.v21';v['status']='Native IQ3_S/Q4T release adds fixed128-wide Vulkan relative attention for multiple workgroup rows; prior projection batching, one-row decode attention and expert residency retained. CPU recommendation unchanged; PGO off.';v['vulkan_head_evaluation']='docs/inkling2-vulkan-head-evidence.json';v['current_vulkan_measurement']=b;v['current_native_build']={'source_manifest':str((d/'source-sha256.json').relative_to(r)),'binary_manifest':str((d/'binary-sha256.json').relative_to(r)),'full_qualification':str((qd/'evidence.json').relative_to(r)),'qualified_cases':80,'selected_query_tile':8,'native_reference_query_tile':4,'packed_relative_head_width':128,'hashed_plain_interval_tokens':256,'additional_checkpoint_slots':0};by={c['filter']:c for c in q['cases']};v['validation']['binary_sha256']=q['binary_sha256'];v['validation']['cases']=[by[c['filter']]for c in v['validation']['cases']];save(p,v)
save(o/'state.json',{'status':'complete; fixed128-wide native GPU relative attention selected','evidence':'docs/inkling2-vulkan-head-evidence.json','qualified_cases':80,'output_digest_matches':True,'running_jobs':False})
print(json.dumps({'status':'published','prefill_tok_s':b['prefill_tok_s'],'decode_tok_s':b['decode_tok_s'],'single_sample_change_percent':gain,'digest':b['digest']}))
