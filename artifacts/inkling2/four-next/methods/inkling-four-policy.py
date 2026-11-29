from pathlib import Path
r=Path.cwd();o=r/'artifacts/inkling2/obj/gsq-four-next'
p=r/'src/library/model_runner-llama.ads';s=p.read_text();needle='      Rounds : Draft_Memo_Times := [others => 0.0];';s=s.replace(needle,needle+'\n      --  Last timed Inkling decision, bounded to the same draft source and nearby prefix.\n      Cost_Source : Natural := 0; --  1: DSpark, 2: hashed context.\n      Cost_Position : Natural := 0;\n      Cost_Plain_Hold : Natural := 0;',1);p.write_text(s)
p=r/'src/library/model_runner-generation.ads';s=p.read_text();needle='      Cache_Event      : Prefix_Cache_Event := No_Cache_Event;';assert needle in s;s=s.replace(needle,needle+'\n      --  A nearby retained prefix supplied a timed plain/draft decision.\n      Reused_Draft_Policy : Boolean := False;');p.write_text(s)
p=r/'src/library/model_runner-generation.adb';s=p.read_text().replace('Memo : L.Draft_Memo := (Base => Base_Length, others => <>);','Memo : L.Draft_Memo := L.Draft_Memo_Of (Session);');s=s.replace('            for At_Length in 1 .. Natural\'Min (Largest_Draft, L.Draft_Memo_Lengths) loop','            Memo.Base := Base_Length;\n            for At_Length in 1 .. Natural\'Min (Largest_Draft, L.Draft_Memo_Lengths) loop',1)
needle='      Untimed : Natural := 8;';assert needle in s;s=s.replace(needle,'      Native_Cost_Source : constant Natural :=\n        (if not L."=" (Settings.Kind, L.Inkling2_Loop) then 0\n         elsif By_DSpark then 1 elsif Item.Draft_Ngram then 2 else 0);\n      Remembered_Cost : Boolean := False;\n      Untimed : Natural := (if Native_Cost_Source = 2 then 0 else 8);',1)
s=s.replace('is (Timed\n          and then Drafting_Watched','is (Timed\n          and then (Remembered_Cost or else Native_Cost_Source = 2 or else Drafting_Watched',1);s=s.replace('(L.Position (Session), Outcome.Drafted, Outcome.Accepted));','(L.Position (Session), Outcome.Drafted, Outcome.Accepted)));',1)
needle='            Decode_Loop :';insert='''            if Native_Cost_Source > 0 and then Timed and then Outcome.Reused_Tokens > 0 then
               declare
                  Memo : constant L.Draft_Memo := L.Draft_Memo_Of (Session);
               begin
                  if Memo.Cost_Source = Native_Cost_Source and then Memo.Cost_Plain_Hold in 1 .. Plain_Most
                    and then abs (Long_Long_Integer (Outcome.Prompt_Tokens)
                                  - Long_Long_Integer (Memo.Cost_Position)) <= 2048
                  then
                     Paused := True; Remembered_Cost := True; Untimed := 0;
                     Phase_Left := Memo.Cost_Plain_Hold;
                     Plain_Hold := Natural'Min (2 * Phase_Left, Plain_Most);
                     Outcome.Reused_Draft_Policy := True;
                  end if;
               end;
            end if;

''';assert needle in s;s=s.replace(needle,insert+needle,1)
s=s.replace('                           elsif Paused then\n                              Plain_Ns :=','                           elsif Paused or else (Native_Cost_Source = 2 and then Checked = 1) then\n                              Plain_Ns :=',1)
s=s.replace('                                 if Drafted_Made >= Draft_Window then\n                                    Paused := True;\n                                    Probing := True;\n                                    Phase_Left := Probe_Window;','                                 if Drafted_Made >= Draft_Window\n                                   or else (Native_Cost_Source = 2 and then Drafted_Made > 0)\n                                 then\n                                    Paused := True;\n                                    Probing := True;\n                                    Phase_Left := Probe_Window - Natural\'Min (Plain_Made, Probe_Window);',1)
needle='                                    Plain_Hold :=\n                                      (if Plain_Wins';insert='''                                    if Native_Cost_Source > 0 then
                                       declare
                                          Memo : L.Draft_Memo := L.Draft_Memo_Of (Session);
                                       begin
                                          Memo.Cost_Source := Native_Cost_Source;
                                          Memo.Cost_Position := Outcome.Prompt_Tokens;
                                          Memo.Cost_Plain_Hold := (if Plain_Wins then Phase_Left else 0);
                                          L.Keep_Draft_Memo (Session, Memo);
                                       end;
                                    end if;
''';assert needle in s;s=s.replace(needle,insert+needle,1);p.write_text(s)
p=r/'tests/src/speed_run.adb';s=p.read_text().replace('& " cache=" & Outcome.Cache_Event\'Image);','& " cache=" & Outcome.Cache_Event\'Image\n                          & " policy_reused=" & Outcome.Reused_Draft_Policy\'Image);');p.write_text(s)
p=r/'tests/src/tests-inkling_cases.adb';s=p.read_text();needle='            L.Reset (Live);\n            Assert (L.Expert_Cache_Stats (Live).Replayed_Tokens = 0,';test='''            declare
               Memo : L.Draft_Memo := L.Draft_Memo_Of (Live);
               Plain, Adaptive : G.Result;
            begin
               Memo.Cost_Source := 2; Memo.Cost_Position := 192; Memo.Cost_Plain_Hold := 64;
               L.Keep_Draft_Memo (Live, Memo);
               Request.Max_Tokens := 16; Request.Reuse_Committed_Prefix := True;
               Request.Retain_Text := True;
               G.Generate (Engine, Fresh, Changed, Request, Ends, Sink => null, Observer => null,
                 Time => null, Seeds => null, Cancel => null, Outcome => Plain);
               Request.Draft_Ngram := True; Request.Draft_From_Context := True; Request.Draft_Tokens := 64;
               G.Generate (Engine, Live, Changed, Request, Ends, Sink => null, Observer => null,
                 Time => null, Seeds => null, Cancel => null, Outcome => Adaptive);
               Assert (E.Is_Ok (Adaptive.Error) and then Adaptive.Reused_Draft_Policy
                       and then Adaptive.Drafted = 0 and then G.Generated_Text (Plain) = G.Generated_Text (Adaptive),
                       "timed pause memo was ignored or changed the target continuation");
               G.Release (Plain); G.Release (Adaptive);
               Request.Has_Seed := True; Request.Seed := 42; Request.Sampling.Temperature := 0.8;
               G.Generate (Engine, Live, Changed, Request, Ends, Sink => null, Observer => null,
                 Time => null, Seeds => null, Cancel => null, Outcome => Adaptive);
               Assert (E.Is_Ok (Adaptive.Error) and then not Adaptive.Reused_Draft_Policy,
                       "seeded sampled generation used a clock-dependent pause memo");
               G.Release (Adaptive);
               Request := (others => <>); Request.Max_Tokens := 0; Request.Batch_Size := 16;
               Request.Add_Beginning := False; Request.Ignore_End := True;
               Request.Sampling.Temperature := 0.0; Request.Sampling.Repeat_Penalty := 1.0;
            end;
''';assert needle in s;s=s.replace(needle,test+needle,1);p.write_text(s)
print('Existing timed controller now retains bounded source-specific pause decisions; seeded sampling excluded.')
