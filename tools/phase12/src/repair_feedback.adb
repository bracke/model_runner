with Ada.Containers.Indefinite_Ordered_Sets;
with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with Ada.Text_IO; use Ada.Text_IO;
with Binary_Files; use Binary_Files;
with Driver_Support; use Driver_Support;
with GNAT.Regpat;

procedure Repair_Feedback is
   package Sets is new Ada.Containers.Indefinite_Ordered_Sets (String);
   use type Ada.Containers.Count_Type;
   Source : constant String := Ada.Environment_Variables.Value ("PHASE12_SOURCE", "");
   Tests : constant String := "/tmp/model_runner/tests";
   Dry : constant Boolean := Arg (1) in "--plan" | "--checkout-plan";
   Tool : constant String := Tests & "/bin/tests";
   Groups, Suites, Selected : Sets.Set;
   Container, Text_Fuzz : Boolean := False;
   Fuzz : constant Args := Words ("fuzz --seed 1 --cases 2000");
   Scratch : constant String := Temp;

   function Changes return Sets.Set is
      Result : Sets.Set;
      Git : constant Args := [U ("-C"), U (Source)];
      procedure Include_Files (Options : String) is
         Path : constant String := Scratch & "/names";
      begin
         Run ("git", Git & Words (Options), Path);
         for Name of Split (Str (Load (Path)), ASCII.NUL) loop
            if Name /= "" then
               Result.Include (Name);
            end if;
         end loop;
      end Include_Files;
   begin
      if Ada.Environment_Variables.Value ("PHASE12_PRODUCTION_MODE", "observe-v1") /= "observe-v1" then
         return Result;
      end if;
      Include_Files ("diff --no-ext-diff --no-renames --name-only -z HEAD --");
      Include_Files ("ls-files --others --exclude-standard -z -- . :(exclude)coverage/** " &
                     ":(exclude)tests/GNAT-TEMP-*.TMP");
      for Name of Result loop
         declare
            A : constant String := Source & "/" & Name;
            B : constant String :=
              (if Arg (1) = "--checkout-plan" then Arg (2) else "/tmp/model_runner") & "/" & Name;
         begin
            Require (Capture ("realpath", [U (A)]) = A and then Capture ("realpath", [U (B)]) = B and then
                     Status ("cmp", [U ("-s"), U (A), U (B)]) = 0 and then
                     Ada.Strings.Fixed.Index (Capture ("git", Git & Words ("ls-tree HEAD --") & U (Name)),
                                              "100644 blob ") = 1, "unverified change");
         end;
      end loop;
      return Result;
   end Changes;

   procedure Inventory (File : String) is
      Arches, Formats, Cases : Sets.Set;
      procedure Inspect (Line : String) is
         Pair : constant Strings.Vector := Split (Line, '/');
      begin
         Require (GNAT.Regpat.Match ("^[A-Z0-9_]+/[A-Z0-9_]+$", Line), "bad host case");
         Cases.Insert (Line);
         Arches.Include (Pair (1));
         Formats.Include (Pair (2));
         if Groups.Contains (Pair (1)) then
            Selected.Insert (Line);
         end if;
      end Inspect;
   begin
      Lines (File, Inspect'Access);
      Require (Arches.Length = 32 and then Formats.Length = 28 and then Cases.Length = 896 and then
               Selected.Length = Groups.Length * 28, "inventory incomplete");
   end Inventory;

   function Plan return Boolean is
      Paths : Sets.Set;
      procedure Add (S : String) is
      begin
         Paths.Include (S);
      end Add;
   begin
      if Arg (1) = "--plan" then
         Lines (Arg (2), Add'Access);
      else
         Paths := Changes;
      end if;
      for Path of Paths loop
         if Path = "src/library/model_runner-llama-mamba_batch.adb" then
            Groups.Include ("MAMBA");
            Groups.Include ("JAMBA");
         elsif Path = "src/library/model_runner-llama-mamba2_batch.adb" then
            Groups.Include ("MAMBA2");
         elsif Path = "src/library/model_runner-llama-rwkv6_batch.adb" then
            Groups.Include ("RWKV6");
         elsif Path = "src/library/model_runner-cli-choosers.adb" then
            Suites.Include ("command line and generation : " &
                            "the shared selector moves, filters, explains and fits its window");
            Suites.Include ("command line and generation : " &
                            "Tab at the prompt completes a command, its action and its arguments");
            Suites.Include ("command line and generation : " &
                            "the harness's screen takes keys and text whole");
            Suites.Include ("speech : what is heard goes in at the cursor, spaced, one line, never as a command");
         elsif Path = "tests/src/text_fuzzing.adb" then
            Text_Fuzz := True;
         elsif Path = "tests/src/fuzzing.adb" then
            Container := True;
         else
            return False;
         end if;
      end loop;
      if not Groups.Is_Empty then
         if Dry then
            Inventory (Arg (3));
         else
            Run (Tool, [U ("conformance-inventory")], Scratch & "/inventory");
            Inventory (Scratch & "/inventory");
         end if;
         Container := True;
      end if;
      if Container then
         Suites.Include ("gguf container : a mutation campaign produces only controlled outcomes");
      end if;
      return not Paths.Is_Empty;
   exception
      when others => return False;
   end Plan;

   procedure Execute (Params : Args) is
   begin
      Put ("repair feedback");
      for Param of Params loop
         Put (" " & Str (Param));
      end loop;
      New_Line;
      if Dry then
         return;
      elsif Str (Params (1)) = "conformance-case" then
         declare
            Path : constant String := Scratch & "/out";
            Id : constant String := Str (Params (2)) & (if Params'Length = 4 then " int8" else "");
         begin
            Run (Tool, Params, Path);
            Require (GNAT.Regpat.Match ("^host case " & Id & " sequences [1-9][0-9]*" & ASCII.LF & "$",
                                        Str (Load (Path))), "wrong or missing host comparison");
         end;
      else
         Run (Tool, Params);
      end if;
   end Execute;
begin
   Require (Source /= "" and then (Dry or else (D.Current_Directory = Tests and then
            Status ("mountpoint", Words ("-q /tmp")) = 0)), "use phase12-run");
   if not Plan then
      Execute ([U ("check")]);
      Execute (Fuzz);
   else
      for Name of Suites loop
         Execute ([U ("test"), U ("--only"), U (Name)]);
      end loop;
      if Container and Text_Fuzz then
         Execute (Fuzz);
      elsif Container or Text_Fuzz then
         Execute (Fuzz & U (if Container then "--container-only" else "--text-only"));
      end if;
      for Name of Selected loop
         Execute ([U ("conformance-case"), U (Name)]);
         Execute ([U ("conformance-case"), U (Name), U ("--arith"), U ("int8")]);
      end loop;
   end if;
   D.Delete_Tree (Scratch);
end Repair_Feedback;
