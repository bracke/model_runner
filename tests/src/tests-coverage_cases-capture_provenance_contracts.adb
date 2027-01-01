with Ada.Environment_Variables;
with GNAT.SHA256;
with Hostkit.Descriptors;
with Jsonlib.Documents;
with Jsonlib.Errors;
with Jsonlib.Parsers;
with Model_Runner.CLI.Options;
with Model_Runner.CLI.Run_Settings;
with Model_Runner.Agent;
with Model_Runner.GGUF.Containers;
with Model_Runner.GGUF.Shards;
with Model_Runner.Generation;
with Model_Runner.Llama;
with Model_Runner.Templates;
with Model_Runner.Text;
with Model_Runner.Trajectories;
with Tiny_Model;

separate (Tests.Coverage_Cases)
procedure Capture_Provenance_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Env renames Ada.Environment_Variables;
   package Rs renames Model_Runner.CLI.Run_Settings;
   package Opt renames Model_Runner.CLI.Options;
   package L renames Model_Runner.Llama;
   package G renames Model_Runner.GGUF;
   package Gen renames Model_Runner.Generation;
   package Tpl renames Model_Runner.Templates;
   package Mt renames Model_Runner.Text;
   package Tr renames Model_Runner.Trajectories;
   Root : constant String := Fresh ("capture-provenance-contracts");
   Path : constant String := Root & "/model.gguf";
   Keys : constant F.Name_Lists.Vector :=
     ["MODEL_RUNNER_CAPTURE_DIR", "MODEL_RUNNER_CAPTURE_MAX_BYTES", "MODEL_RUNNER_CAPTURE_MAX_EPISODES",
      "MODEL_RUNNER_REPORT_SETTINGS"];
   Was : F.Name_Lists.Vector;
   Had : array (1 .. 4) of Boolean;
   Set : G.Shards.Shard_Set;
   Parsed : G.Containers.Container;
   Model : L.Model;
   Live : L.Session;
   Status : E.Error_Info;
   Item : Opt.Command;
   Request : Gen.Request;
   Settings : Tr.Options;

   procedure Restore is
   begin
      for Index in 1 .. 4 loop
         if Had (Index) then
            Env.Set (Keys (Index), Was (Index));
         else
            Env.Clear (Keys (Index));
         end if;
      end loop;
      L.Close (Live);
      L.Close (Model, Status);
      G.Containers.Close (Parsed);
      G.Shards.Close (Set);
   end Restore;

   function Capture return Tr.Options is
     (Rs.Capture (Item, Model, Live, Request, Tpl.Thinking_Unstated, Tpl.Effort_Unstated,
                  Invocation => "INV-owned", Task_Id => "TASK-owned", Project_Revision => "revision-owned",
                  Parent_Invocation => "INV-parent"));

   procedure Valid (Context : String) is
      Doc : Jsonlib.Documents.Document;
      Error : Jsonlib.Errors.Error_Info;
   begin
      Assert (not Settings.Invalid and then To_String (Settings.Directory) = Root & "/captures",
              Context & " did not preserve the bounded capture configuration");
      Jsonlib.Parsers.Parse (To_String (Settings.Provenance), Doc, Error);
      Assert (not Jsonlib.Errors.Failed (Error), Context & " did not produce valid provenance JSON");
      Says (To_String (Settings.Provenance), "INV-owned");
      Says (To_String (Settings.Provenance), "TASK-owned");
      Says (To_String (Settings.Provenance), "revision-owned");
      Says (To_String (Settings.Provenance), "INV-parent");
   end Valid;
begin
   for Index in 1 .. 4 loop
      Had (Index) := Env.Exists (Keys (Index));
      Was.Append (Env.Value (Keys (Index), ""));
      Env.Clear (Keys (Index));
   end loop;
   Tiny_Model.Write (Path);
   G.Shards.Open_Model (Set, Parsed, Path, Status => Status);
   Must (Status, "open provenance model fixture");
   L.Prepare (Model, Parsed, Set, Status => Status);
   Must (Status, "prepare provenance model fixture");
   L.Open (Live, Model, Context => 16, Status => Status);
   Must (Status, "open provenance model session");
   Must (L.Template_Condition (Model), "inspect the prepared fixture's template condition");
   Assert (not L.Holds_Seat (Live) and then L.Seats_Held = 0,
           "CPU-only provenance inspection acquired a device state seat");
   Item.Model_Path := Mt.To_Bounded (Path);

   Settings := Capture;
   Assert (Length (Settings.Directory) = 0 and then Length (Settings.Provenance) = 0,
           "capture performed artifact collection while disabled");
   Env.Set (Keys (1), Root & "/captures");
   Env.Set (Keys (2), "1048576");
   Env.Set (Keys (3), "5");
   Settings := Capture;
   Valid ("single-model provenance");
   Assert (Settings.Max_Bytes = 1_048_576 and then Settings.Max_Episodes = 5,
           "capture did not preserve independently configured retention bounds");
   Says (To_String (Settings.Provenance), Tr.Quote (Path));

   --  Auxiliary and adapter inputs are content-bound separately, so a
   --  side input cannot silently stand under only the primary model hash.
   Put (Root & "/auxiliary.gguf", "owned auxiliary bytes");
   Put (Root & "/adapter.gguf", "owned adapter bytes");
   Item.Auxiliary_Count := 1;
   Item.Auxiliary_Shards (1) := Mt.To_Bounded (Root & "/auxiliary.gguf");
   Item.Adapter_Count := 1;
   Item.Adapters (1) := Mt.To_Bounded (Root & "/adapter.gguf");
   Item.Adapter_Scales (1) := 0.5;
   Settings := Capture;
   Valid ("side-input provenance");
   Says (To_String (Settings.Provenance), GNAT.SHA256.Digest ("owned auxiliary bytes" & LF));
   Says (To_String (Settings.Provenance), GNAT.SHA256.Digest ("owned adapter bytes" & LF));
   Says (To_String (Settings.Provenance), "auxiliary");
   Says (To_String (Settings.Provenance), "adapter");
   Item.Adapter_Runtime := True;
   Settings := Capture;
   Valid ("runtime adapter provenance");
   Says (To_String (Settings.Provenance), "runtime");
   Remove (Root & "/adapter.gguf");
   Settings := Capture;
   Assert (Settings.Invalid, "a missing adapter was certified under incomplete provenance");
   Put (Root & "/adapter.gguf", "owned replacement adapter");
   Settings := Capture;
   Valid ("replaced adapter provenance");
   Says (To_String (Settings.Provenance), GNAT.SHA256.Digest ("owned replacement adapter" & LF));

   --  A sharded primary binds every numbered file. Missing shards and a
   --  count beyond the declared contract remain invalid capture options.
   Dirs.Copy_File (Path, Root & "/split-00001-of-00002.gguf");
   Put (Root & "/split-00002-of-00002.gguf", "owned second shard");
   Item.Model_Path := Mt.To_Bounded (Root & "/split-00001-of-00002.gguf");
   Settings := Capture;
   Valid ("two-shard provenance");
   Says (To_String (Settings.Provenance), "model_shard");
   Says (To_String (Settings.Provenance), GNAT.SHA256.Digest ("owned second shard" & LF));
   Remove (Root & "/split-00002-of-00002.gguf");
   Settings := Capture;
   Assert (Settings.Invalid, "a missing numbered shard retained valid provenance");
   Dirs.Copy_File (Path, Root & "/split-00001-of-99999.gguf");
   Item.Model_Path := Mt.To_Bounded (Root & "/split-00001-of-99999.gguf");
   Settings := Capture;
   Assert (Settings.Invalid, "an oversized shard inventory retained valid provenance");
   Item.Model_Path := Mt.To_Bounded (Root & "/absent.gguf");
   Settings := Capture;
   Assert (Settings.Invalid, "a missing primary model retained valid provenance");

   --  Reporting serializes the supplied result; it performs no generation
   --  and does not create an invocation or a capture episode of its own.
   declare
      Result : Gen.Result;
      Prompt : constant String := "owned prompt" & LF & "second line";
      Log : constant String := Root & "/metrics.txt";
      package Ds renames Hostkit.Descriptors;
      Saved, Target : Ds.Descriptor := Ds.Invalid;
      Local_Catalog : aliased Model_Runner.Localization.Catalog;
      Screen : Model_Runner.Presentation.Console;
      Agent_Result : Model_Runner.Agent.Outcome;
      procedure End_Capture is
      begin
         Ada.Text_IO.Flush (Ada.Text_IO.Standard_Error);
         if Ds.Is_Valid (Saved) then
            Assert (Ds.Assign (Saved, Ds.Stream_Error), "restore native metrics error stream");
         end if;
         Ds.Close (Saved);
         Ds.Close (Target);
      end End_Capture;
   begin
      Result.Prompt_Tokens := 12;
      Result.Reused_Tokens := 2;
      Result.Generated_Tokens := 0;
      Saved := Ds.Duplicate (Ds.Standard_Error);
      Assert (Ds.Open_File (Log, Ds.Open_Write_Truncate, Target), "open native metrics capture");
      Assert (Ds.Is_Valid (Saved) and then Ds.Is_Valid (Target)
              and then Ds.Assign (Target, Ds.Stream_Error), "capture explicit native standard error");
      Env.Set (Keys (4), "1");
      Rs.Report_Generation ("session-owned", False, Prompt, Result);
      Rs.Report_Generation ("session-owned", True, Prompt, Result);
      Model_Runner.Localization.Open
        (Local_Catalog, Dirs.Full_Name ("../resources/messages/catalog.txt"), "en");
      Model_Runner.Presentation.Open
        (Screen, Local_Catalog'Unchecked_Access, Opt.Color_Never,
         (Input_Is_Terminal => False, Output_Is_Terminal => False,
          Error_Is_Terminal => False, Colour_Suppressed => True), Opt.Normal);
      Agent_Result.Capture_Path := To_Unbounded_String (Root & "/missing-episode");
      Agent_Result.Capture_Error := E.Make (E.IO_Open_Failed);
      Rs.Report_Capture (Screen, Agent_Result);
      Assert (E."=" (Agent_Result.Capture_Error.Code, E.IO_Open_Failed),
              "reporting a capture error replaced its original diagnostic");
      Env.Clear (Keys (4));
      Rs.Report_Generation ("disabled-owned", False, Prompt, Result);
      End_Capture;
      declare
         Text : constant String := Read (Log);
      begin
         Says (Text, "MODEL_RUNNER_GENERATION_METRICS");
         Says (Text, GNAT.SHA256.Digest (Prompt));
         Says (Text, GNAT.SHA256.Digest (""));
         Says (Text, """continuation"":false");
         Says (Text, """continuation"":true");
         Assert (Ada.Strings.Fixed.Index (Text, "disabled-owned") = 0,
                 "disabled reporting emitted generation metrics");
      end;
   exception
      when others =>
         End_Capture;
         raise;
   end;
   Assert (not Dirs.Exists (Root & "/captures"), "describing capture provenance created an episode");
   Restore;
exception
   when others =>
      Restore;
      raise;
end Capture_Provenance_Contracts;
