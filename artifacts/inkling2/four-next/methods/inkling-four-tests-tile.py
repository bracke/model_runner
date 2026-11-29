from pathlib import Path
import shutil
r=Path.cwd();o=r/'artifacts/inkling2/obj/gsq-four-next'
for n in ['tests/src/tiny_model.ads','tests/src/tiny_model.adb','tests/src/tiny_model-build_inkling.adb']:
 p=o/'before'/n;p.parent.mkdir(parents=True,exist_ok=True);shutil.copy2(r/n,p)
# Default bytes are preserved; the optional shape is generated only by the new test.
for n in ['tests/src/tiny_model.ads','tests/src/tiny_model.adb','tests/src/tiny_model-build_inkling.adb']:
 p=r/n;s=p.read_text();s=s.replace('Down_Format : Model_Runner.GGUF.Tensor_Type := Model_Runner.GGUF.Type_Q8_0)','Down_Format : Model_Runner.GGUF.Tensor_Type := Model_Runner.GGUF.Type_Q8_0;\n      Head_Width : Positive := 32)');s=s.replace('if Fault = Inkling_Aligned_Heads then 32 else 4','if Fault = Inkling_Aligned_Heads then Head_Width else 4');
 if n.endswith('.ads'):s=s.replace('   --  @param Down_Format Native quantization for synthetic expert down weights.','   --  @param Down_Format Native quantization for synthetic expert down weights.\n   --  @param Head_Width Aligned synthetic attention width; the default preserves existing fixture bytes.')
 p.write_text(s)
p=r/'src/library/model_runner-llama-inkling_evaluate.adb';s=p.read_text();a=s.index('                     if Query_Count = 8 then\n                        Score_Packed_Eight');s=s[:a]+s[a:].replace('                     if Query_Count = 8 then\n                        Score_Packed_Eight','                     if Query_Count = 16 then\n                        for Member in Addresses\'Range loop\n                           Read_Key (Keys_At (Item, State)\n                             + Cell_Of (Item, State, Past + Element_Count (Member)) * KV * D + Work * D,\n                             Key_Tile (Element_Count (Member) * D .. (Element_Count (Member) + 1) * D - 1));\n                           Addresses (Member) := Key_Tile (Element_Count (Member) * D)\'Address;\n                        end loop;\n                        for Which in Firsts\'Range loop\n                           Score_Heads_Eight\n                             (Queries ((Token + Which) * Q * D + Head * D)\'Address, Addresses,\n                              Pair_Dots (Which * 24 .. Which * 24 + 23));\n                        end loop;\n                     elsif Query_Count = 8 then\n                        Score_Packed_Eight',1)
s=s.replace('if Item.Held_Values /= Fourth then Read_Value (At_Value, Value); end if;','if Item.Held_Values /= Fourth or else Query_Count = 16 then Read_Value (At_Value, Value); end if;',1)
needle='                        if Item.Held_Values = Fourth then\n                           Packed_Group_Values (At_Value, P, Acc (Which * 3 * D .. (Which + 1) * 3 * D - 1));';s=s.replace(needle,'                        if Item.Held_Values = Fourth and then Query_Count /= 16 then\n                           Packed_Group_Values (At_Value, P, Acc (Which * 3 * D .. (Which + 1) * 3 * D - 1));',1)
needle='                     if Workers_CPU.Byte_Products then\n                        while Token + 7 < Batch_Count loop';s=s.replace(needle,'                     if Workers_CPU.Byte_Products then\n                        while Token + 15 < Batch_Count loop\n                           if C.Is_Cancelled (Cancel) then return; end if;\n                           Group_Of_Queries (Work, Token, 16);\n                           Token := Token + 16;\n                        end loop;\n                        while Token + 7 < Batch_Count loop',1);p.write_text(s)
p=r/'tests/src/tests-inkling_cases.adb';s=p.read_text();a=s.index('   procedure Prefix_And_Drafting (');test='''   procedure Earlier_Prefix_And_Tile (T : in out AUnit.Test_Cases.Test_Case'Class) is
      pragma Unreferenced (T);
      package G renames Model_Runner.Generation;
      package CPU renames Model_Runner.Backend.CPU;
      Image : B.Byte_Array_Access := null;
      Status : E.Error_Info;
      type Modes is array (Positive range <>) of L.Cache_Precision;
   begin
      Tiny_Model.Build_Inkling (Image, Fault => Tiny_Model.Inkling_Aligned_Heads,
                                Quantized => True, Room => 512, Head_Width => 128);
      CPU.Use_Integer_Activations (True);
      declare
         Held : aliased constant B.Byte_Array := Image.all;
         Source : Model_Runner.Byte_Sources.Memory.Buffer_Source (Held'Access);
         Descriptor : C.Container;
         Engine : aliased L.Model;
         Live, Fresh, Small : L.Session;
         Team : aliased CPU.Pool (1);
         Request : G.Request;
         Ends : Model_Runner.Stops.Set;
         Outcome : G.Result;
         Prompt : constant String (1 .. 192) := [others => 'a'];
         Changed : constant String := Prompt (1 .. 145) & "b" & Prompt (147 .. Prompt'Last);
         Row, Expected : L.Real_Array (0 .. 15);
         Before : Interfaces.Unsigned_64;
         Tokens : constant Model_Runner.Tokenizer.Token_Array (1 .. 32) :=
           [for I in 1 .. 32 => (if I mod 3 = 0 then 4 else 3)];
      begin
         C.Reader.Parse (Descriptor, Source, Status => Status);
         Assert (E.Is_Ok (Status), "earlier prefix parse");
         L.Prepare (Engine, Descriptor, Source, Context => 512, Status => Status);
         Assert (E.Is_Ok (Status), "earlier prefix prepare");
         Model_Runner.Stops.Open (Ends);
         Request.Max_Tokens := 0; Request.Batch_Size := 16;
         Request.Add_Beginning := False; Request.Ignore_End := True;
         Request.Sampling.Temperature := 0.0; Request.Sampling.Repeat_Penalty := 1.0;
         for Cache of Modes'[L.Exact, L.Transformed_Fourth] loop
            L.Open (Live, Engine, Context => 512, Cache => Cache, Workers => Team'Unchecked_Access, Status => Status);
            Assert (E.Is_Ok (Status), "earlier prefix live open");
            L.Open (Fresh, Engine, Context => 512, Cache => Cache, Workers => Team'Unchecked_Access, Status => Status);
            Assert (E.Is_Ok (Status), "earlier prefix control open");
            L.Open (Small, Engine, Context => 512, Cache => Cache, Workers => Team'Unchecked_Access, Status => Status);
            Assert (E.Is_Ok (Status), "tile control open");
            L.Evaluate_Batch (Live, Engine, Tokens, Row, Status => Status);
            Assert (E.Is_Ok (Status), "wide query tile evaluate");
            for I in 0 .. 3 loop
               L.Evaluate_Batch (Small, Engine, Tokens (I * 8 + 1 .. I * 8 + 8), Expected, Status => Status);
               Assert (E.Is_Ok (Status), "eight-query control evaluate");
            end loop;
            Assert (Row = Expected, "sixteen-query tile changed exact logits");
            L.Reset (Live);
            Request.Reuse_Committed_Prefix := True;
            for Turn in 1 .. 3 loop
               G.Generate (Engine, Live, Prompt, Request, Ends, Sink => null, Observer => null,
                 Time => null, Seeds => null, Cancel => null, Outcome => Outcome);
               Assert (E.Is_Ok (Outcome.Error), "original/repeated prefix failed");
               G.Release (Outcome);
            end loop;
            Before := L.Expert_Cache_Stats (Live).Replayed_Tokens;
            G.Generate (Engine, Live, Changed, Request, Ends, Sink => null, Observer => null,
              Time => null, Seeds => null, Cancel => null, Outcome => Outcome);
            Assert (E.Is_Ok (Outcome.Error) and then Outcome.Reused_Tokens = 145,
                    "changed prefix did not reach its actual shared boundary");
            Assert (L.Expert_Cache_Stats (Live).Replayed_Tokens - Before = 49,
                    "earlier checkpoint was lost or prefix was reconstructed from zero");
            G.Release (Outcome);
            Request.Reuse_Committed_Prefix := False;
            G.Generate (Engine, Fresh, Changed, Request, Ends, Sink => null, Observer => null,
              Time => null, Seeds => null, Cancel => null, Outcome => Outcome);
            Assert (E.Is_Ok (Outcome.Error), "fresh changed prefix failed");
            G.Release (Outcome);
            L.Evaluate (Live, Engine, 3, Row, Status => Status);
            Assert (E.Is_Ok (Status), "earlier checkpoint continuation failed");
            L.Evaluate (Fresh, Engine, 3, Expected, Status => Status);
            Assert (E.Is_Ok (Status) and then Row = Expected, "earlier checkpoint changed continuation");
            L.Reset (Live);
            Assert (L.Expert_Cache_Stats (Live).Replayed_Tokens = 0, "reset retained replay accounting");
            L.Close (Live); L.Close (Fresh); L.Close (Small);
         end loop;
         Model_Runner.Stops.Close (Ends); L.Close (Engine, Status); C.Close (Descriptor); CPU.Close (Team);
      exception
         when others => G.Release (Outcome); Model_Runner.Stops.Close (Ends);
            L.Close (Live); L.Close (Fresh); L.Close (Small); L.Close (Engine, Status);
            C.Close (Descriptor); CPU.Close (Team); raise;
      end;
      B.Free (Image); CPU.Use_Integer_Activations (False);
   exception
      when others => B.Free (Image); CPU.Use_Integer_Activations (False); raise;
   end Earlier_Prefix_And_Tile;

''';s=s[:a]+test+s[a:];needle='      Register_Routine (T, Checkpoint\'Access,';assert needle in s;s=s.replace(needle,'      Register_Routine (T, Earlier_Prefix_And_Tile\'Access, "earlier prefix fallback and sixteen-query Q4T tiling");\n'+needle,1);p.write_text(s)
print('Added bounded16-query candidate and exact D128/rewind regression.')
