from pathlib import Path
import json,hashlib,subprocess,time,datetime,os,tarfile
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/pgo-current';p=o/'generate';read=lambda p:json.loads(p.read_text());save=lambda p,v:p.write_text(json.dumps(v,indent=2)+'\n');now=lambda:datetime.datetime.now(datetime.timezone.utc).isoformat();h=lambda p:hashlib.sha256(p.read_bytes()).hexdigest()
q=read(p/'qualification/evidence.json');assert q['status']=='passed'and q['total']==96
assert q['binary_sha256']==h(r/'tests/bin/tests')
s=read(o/'previous-selection.json');args=s['latest_baseline_confirmation']['command'];args=args[args.index('speed'):]
args[args.index('--max-tokens')+1]='16';args[args.index('--context-size')+1]='2176';args+=['--turns',str(o/'training-turns')]
unit='inkling-pgo-current-training';cmd=['systemd-run','--user','--scope','--quiet','--unit',unit,'-p','MemoryMax=20G','-p','MemorySwapMax=0','/usr/bin/time','-v','-o',str(p/'training.time'),str(p/'tests/bin/tests')]+args
v={'status':'running','started_at':now(),'command':cmd,'binary_sha256':h(p/'tests/bin/tests'),'protocol':'Fresh current-source decoder/CPU PGO counters: 96 focused cases followed by one native 2048/16 DSpark turn. CPU8, batch128, int8, IQ3_S/Q4T, three loops, seven proposals, no repack/cache. No automatic inference warmup. Instrumented throughput is not a speed result.'};save(p/'training.json',v);print('Collecting current-source profiles from one 2048/16 turn.',flush=True)
with(p/'training.stdout').open('wb')as out,(p/'training.stderr').open('wb')as err:
 z=subprocess.run(cmd,cwd=r,stdout=out,stderr=err,timeout=1500)
log=(p/'training.stdout').read_text()+(p/'training.stderr').read_text()
import re
m=re.search(r'median of 1 runs:\s+(\d+) prompt tokens, (\d+) generated;.*?output ([0-9a-f]+), proposed (\d+) accepted (\d+)',log)
v.update(returncode=z.returncode,finished_at=now())
assert z.returncode==0 and m,log[-1800:]
v.update(prompt_tokens=int(m[1]),generated_tokens=int(m[2]),output_digest=m[3],proposed=int(m[4]),accepted=int(m[5]))
assert (v['prompt_tokens'],v['generated_tokens'],v['output_digest'])==(2048,16,'4f1d96c1112e7b25')
assert v['proposed']==v['accepted']==14
v['status']='passed';save(p/'training.json',v)
pins={str(f.relative_to(o/'pgo-data')):h(f)for f in(o/'pgo-data').rglob('*.gcda')};assert len(pins)==2,pins
save(o/'profile-sha256.json',pins)
with tarfile.open(o/'profiles.tar.gz','w:gz')as a:
 for f in pins:a.add(o/'pgo-data'/f,arcname=f)
print('Training passed: expected output,14/14 accepted; two fresh profile files archived.',flush=True)
