from pathlib import Path
r=Path.cwd();p=r/'src/library/model_runner-llama.adb';s=p.read_text();needle='   function Runtime_Layers (Settings : Configuration) return Natural';a=s.index(needle)if needle in s else s.index('   function Windowed_Layer')
helper='''   --  Shared by planning and allocation; ordinary sessions retain eight rows.
   function Inkling_Query_Rows return Positive is
     (if Ada.Environment_Variables.Exists ("MODEL_RUNNER_INKLING_QUERY_TILE")
        and then Ada.Environment_Variables.Value ("MODEL_RUNNER_INKLING_QUERY_TILE") = "16"
      then 16 else 8);

''';s=s[:a]+helper+s[a:];s=s.replace('--  Seven extra query rows for eight-query compressed attention.','--  Extra score rows for the selected bounded compressed-attention tile.').replace('+ Interfaces.Unsigned_64 (Settings.Heads) * Interfaces.Unsigned_64 (Capacity) * 28','+ Interfaces.Unsigned_64 (Settings.Heads) * Interfaces.Unsigned_64 (Capacity)\n             * Interfaces.Unsigned_64 ((Inkling_Query_Rows - 1) * 4)',1);p.write_text(s)
p=r/'src/library/model_runner-llama-open.adb';s=p.read_text();a=s.index('      Item.Inkling_Query_Tile :=');b=s.index('      Item.Score_Room :=',a);s=s[:a]+'      Item.Inkling_Query_Tile := Inkling_Query_Rows;\n'+s[b:];p.write_text(s)
