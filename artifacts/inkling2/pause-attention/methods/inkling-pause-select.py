from pathlib import Path
import tarfile,sys,shutil,json
r=Path('/home/bent/Projekte/Ada/model_runner');o=r/'artifacts/inkling2/obj/gsq-pause-attention';retain=sys.argv[1]=='attention'
paths=['src/library/model_runner-generation.adb','src/library/model_runner-llama.ads','src/library/model_runner-llama.adb','src/library/model_runner-llama-inject_draft_context.adb','src/library/model_runner-llama-propose_draft_block.adb','tests/src/tests-inkling_cases.adb']
p=r/'tests/src/tests-inkling_cases.adb';tests=p.read_text();a=tests.index('   procedure Earlier_Prefix_And_Tile (');b=tests.index('   end Earlier_Prefix_And_Tile;',a)+len('   end Earlier_Prefix_And_Tile;');tile_test=tests[a:b]
for n in paths:shutil.copy2(o/'before'/n,r/n)
with tarfile.open(r/'artifacts/inkling2/obj/gsq-four-next/candidate/source.tar')as a:
 n='src/library/model_runner-llama-open.adb';content=a.extractfile(n).read();(r/n).write_bytes(content)
if retain:
 p=r/'src/library/model_runner-llama.ads';s=p.read_text().replace('      Inkling_Query_Tile : Positive := 8;','      Inkling_Query_Tile : Positive := 8;\n      Inkling_Value_Tile : Positive := 1;');p.write_text(s)
 p=r/'src/library/model_runner-llama-open.adb';s=p.read_text().replace('      Item.Inkling_Query_Tile := Inkling_Query_Rows;','''      Item.Inkling_Query_Tile := Inkling_Query_Rows;
      Item.Inkling_Value_Tile :=
        (if Ada.Environment_Variables.Value ("MODEL_RUNNER_INKLING_VALUE_TILE", "8") = "8" then 8 else 1);''');p.write_text(s)
 p=r/'tests/src/tests-inkling_cases.adb';s=p.read_text();a=s.index('   procedure Earlier_Prefix_And_Tile (');b=s.index('   end Earlier_Prefix_And_Tile;',a)+len('   end Earlier_Prefix_And_Tile;');p.write_text(s[:a]+tile_test+s[b:])
else:
 n='src/library/model_runner-llama-inkling_evaluate.adb';shutil.copy2(o/'before'/n,r/n)
 for n in ['bin/model_runner','tests/bin/tests']:shutil.copy2(o/'before'/n,r/n)
# Remove public API documentation for the rejected deferred queue.
p=r/'docs/inference-api.md';s=p.read_text();a=s.index('\n\nTimed DSpark pauses may retain');b=s.index('\n\nGreedy native DSpark verification',a);p.write_text(s[:a]+s[b:])
(o/'selection.json').write_text(json.dumps({'deferred_dspark':'rejected: no measured decode gain','attention_retained':retain,'attention_default':8 if retain else 1},indent=2)+'\n')
print('Restored previous DSpark execution; '+('selected tiled attention for full-checkpoint measurement.'if retain else'restored all preceding inference source and profiled binaries.'))
