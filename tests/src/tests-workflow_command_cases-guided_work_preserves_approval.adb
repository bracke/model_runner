with Ada.Environment_Variables;
with Ada.Real_Time;
with Ada.Streams;
with Child_Guards;
with Hostkit;
with Hostkit.Descriptors;
with Hostkit.Fs;
with Hostkit.Host;
with Hostkit.Pty;
with Hostkit.Spawn;

separate (Tests.Workflow_Command_Cases)
procedure Guided_Work_Preserves_Approval (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Pty renames Hostkit.Pty;
   package Ds renames Hostkit.Descriptors;
   package Sp renames Hostkit.Spawn;
   use type Ada.Real_Time.Time;
   use type Ada.Streams.Stream_Element_Offset;
   use type Ds.Transfer_Outcome;
   use type Sp.Spawn_Outcome;
   use type Sp.Wait_State;
   Root : constant String := Fresh
     ("guided-work-authority", Apart => False,
      Policy => "map model.default = context=32768,reserve=1024" & LF
        & "scalar agents.max_steps = 3" & LF & "scalar task.max_steps.implementation = 2" & LF
        & "scalar agents.max_seconds = 10" & LF & "scalar task.max_seconds.implementation = 5" & LF);
   Model : constant String := D.Full_Name
     ("obj/guided-work-model-"
      & Ada.Strings.Fixed.Trim (Hostkit.Host.Own_Process_Id'Image, Ada.Strings.Both)
      & "/simulated-work-model.gguf");
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;
   Before : Unbounded_String;
   Static_Before : Unbounded_String;

   function Id_For (Title : String) return String is
      Found : Unbounded_String;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open guided work task identities");
      for Id of Tk.List (Store) loop
         declare
            Definition : R.Item;
         begin
            Tk.Definition (Store, Id, Definition, Status);
            Check (Status, "read guided work task identity");
            if R.Get (Definition, "title") = Title then
               Assert (Length (Found) = 0, "guided work fixture has ambiguous task titles");
               Found := To_Unbounded_String (Id);
            end if;
         end;
      end loop;
      S.Close (Store);
      Assert (Length (Found) > 0, "guided work fixture lost its created task");
      return To_String (Found);
   end Id_For;

   function Authority (Runtime_Too : Boolean := True; Require_No_Invocations : Boolean := True) return String is
      Result : Unbounded_String;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open guided work authority");
      Append (Result, R.Serialize (Cf.Required (Store)) & LF);
      for Id of Tk.List (Store) loop
         declare
            Definition, Runtime : R.Item;
         begin
            Tk.Definition (Store, Id, Definition, Status);
            Check (Status, "read guided work definition");
            S.Read (Store, F.Tasks_Area, Id & ".state", Runtime, Status);
            Check (Status, "read guided work standing");
            Append (Result, R.Serialize (Definition) & LF);
            if Runtime_Too then
               Append (Result, R.Serialize (Runtime) & LF);
            end if;
         end;
      end loop;
      if Require_No_Invocations then
         Assert (S.Names (Store, F.Invocations_Area).Is_Empty, "browsing work invoked an agent");
      end if;
      S.Close (Store);
      return To_String (Result);
   end Authority;

   procedure Check_Independent_Failure is
      First : constant String := Id_For ("First ready review");
      Second : constant String := Id_For ("Second ready review");
      Candidate : constant String := Id_For ("Waiting candidate");
      Dependent : constant String := Id_For ("Waiting dependency");
      Invocations, Verifications : Natural := 0;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open explicitly selected work outcomes");
      Assert (Tk.State_Of (Store, First) = "failed" and then Tk.State_Of (Store, Second) = "failed",
              "a provider's done answer bypassed independent failing checks or stopped the remaining ready work");
      Assert (Tk.State_Of (Store, Candidate) = "candidate" and then Tk.State_Of (Store, Dependent) = "accepted"
              and then not Tk.Ready (Store, Dependent).Ready,
              "explicit work selection accepted a candidate or bypassed its dependent's readiness");
      for Name of S.Names (Store, F.Invocations_Area) loop
         if Ada.Strings.Fixed.Index (Name, "INV-") = Name'First then
            Invocations := Invocations + 1;
         end if;
      end loop;
      for Name of S.Names (Store, F.Verification_Area) loop
         if Ada.Strings.Fixed.Index (Name, "VER-") = Name'First then
            Verifications := Verifications + 1;
         end if;
      end loop;
      Assert (Invocations = 2 and then Verifications = 2, "selected work lost its invocation or independent evidence");
      for Number in 1 .. 2 loop
         declare
            Verification, Invocation : R.Item;
         begin
            S.Read (Store, F.Verification_Area,
                    (if Number = 1 then "VER-000001" else "VER-000002"), Verification, Status);
            Check (Status, "read independently failed verification");
            Assert (R.Get (Verification, "passed") = "false", "provider output certified its own result");
            S.Read (Store, F.Invocations_Area,
                    (if Number = 1 then "INV-000001" else "INV-000002"), Invocation, Status);
            Check (Status, "read resolved invocation budget");
            Assert (R.Get (Invocation, "resolved.max_steps") = (if Number = 1 then "2" else "3"),
                    "requested steps exceeded the task-kind or project ceiling");
         end;
      end loop;
      S.Close (Store);
   end Check_Independent_Failure;

   procedure Browse
     (Filter : String; Resize : Boolean; Choose_All : Boolean := False; Modelled : Boolean := False)
   is
      Pair : Pty.Pair;
      Options : Sp.Options;
      Child : Sp.Process_Handle;
      Guard : Child_Guards.Guard;
      Result : Sp.Status;
      Args : Hostkit.String_Vectors.Vector;
      Output : Unbounded_String;
      Finished : Boolean := False;
      Mark : Positive := 1;

      procedure Collect (Wait : Integer) is
         Buffer : Ada.Streams.Stream_Element_Array (1 .. 4096);
         Last : Ada.Streams.Stream_Element_Offset;
      begin
         if Ds.Wait_Readable (Pair.From_Child, Wait)
           and then Ds.Read (Pair.From_Child, Buffer, Last) = Ds.Transfer_Ok
         then
            for Byte of Buffer (Buffer'First .. Last) loop
               Append (Output, Character'Val (Byte));
            end loop;
            Assert (Length (Output) <= 256 * 1024, "work chooser exceeded its transcript bound");
         end if;
      end Collect;

      procedure Await (Text : String) is
         Deadline : constant Ada.Real_Time.Time := Ada.Real_Time.Clock + Ada.Real_Time.Seconds (10);
      begin
         loop
            exit when Mark <= Length (Output)
              and then Ada.Strings.Fixed.Index (To_String (Output), Text, Mark) > 0;
            Assert (Ada.Real_Time.Clock < Deadline,
                    "work chooser did not show " & Text & LF & To_String (Output));
            Collect (50);
         end loop;
      end Await;

      procedure Send (Text : String) is
         Keys : Ada.Streams.Stream_Element_Array (1 .. Ada.Streams.Stream_Element_Offset (Text'Length));
         Last : Ada.Streams.Stream_Element_Offset;
         Outcome : Ds.Transfer_Outcome;
      begin
         for Index in Text'Range loop
            Keys (Ada.Streams.Stream_Element_Offset (Index - Text'First + 1)) := Character'Pos (Text (Index));
         end loop;
         Outcome := Ds.Write (Pair.To_Child, Keys, Last);
         Assert (Outcome = Ds.Transfer_Ok and then Last = Keys'Last, "work chooser input was not written whole");
      end Send;
   begin
      Assert (Pty.Open (Pair), "open work chooser pseudo-terminal");
      Options.Working_Directory := To_Unbounded_String (Root);
      Options.Replace_Environment := True;
      Options.Environment.Append (To_Unbounded_String ("PATH=" & Ada.Environment_Variables.Value ("PATH")));
      Options.Environment.Append (To_Unbounded_String ("TERM=xterm"));
      Options.Environment.Append
        (To_Unbounded_String ("MODEL_RUNNER_TEST_CATALOG=" & D.Full_Name ("../resources/messages/catalog.txt")));
      for Name of F.Name_Lists.Vector'(["GCOV_PREFIX", "GCOV_PREFIX_STRIP"]) loop
         if Ada.Environment_Variables.Exists (Name) then
            Options.Environment.Append
              (To_Unbounded_String (Name & "=" & Ada.Environment_Variables.Value (Name)));
         end if;
      end loop;
      Assert (Pty.Set_Size (Pair, (Rows => 24, Columns => 80)) and then Pty.Attach (Pair, Options),
              "attach work chooser pseudo-terminal");
      Args.Append (To_Unbounded_String ("session-command"));
      Args.Append (To_Unbounded_String ("/work" & (if Modelled then " model=" & Model & " steps=9" else "")));
      Assert (Sp.Start (Hostkit.Fs.Own_Executable, Args, Options, Child) = Sp.Spawn_Ok,
              "start native work chooser");
      Child_Guards.Watch (Guard, Child);
      Pty.Close_Device (Pair);
      Await ("Select work:");
      Await ("First ready review");
      Await ("Second ready review");
      Await ("Waiting candidate");
      if Choose_All then
         --  Explicitly select the offered ready batch; check its execution
         --  binding and independent outcome after it returns.
         Send ([1 => ASCII.CR]);
      else
         if Resize then
            Assert (Pty.Set_Size (Pair, (Rows => 12, Columns => 48)), "resize the open work chooser");
         end if;
         if Filter /= "" then
            Send (Filter);
            Send ([1 => ASCII.CR, 2 => ASCII.CR]);
            Collect (100);
            Assert (not Child_Guards.Wait (Guard, 0.01, Result),
                    "a filtered unready or absent task was dispatched instead of remaining unselectable");
         end if;
         --  Navigation and filtering are inspection, including when a filter
         --  names an unselectable candidate. Escape must leave all authority.
         Send (ASCII.ESC & "[B" & ASCII.ESC & "[A");
         Mark := Length (Output) + 1;
         Send ([1 => ASCII.ESC]);
         if Filter /= "" then
            --  Escape first clears a narrowing filter; it is not acceptance
            --  or cancellation. The next Escape explicitly leaves the chooser.
            Await ("Select work:");
            Assert (not Child_Guards.Wait (Guard, 0.01, Result), "clearing a filter unexpectedly dispatched work");
            --  Clearing a filter may retain the inspected row and viewport.
            --  Home makes the ready choices visible again without selecting.
            Send (ASCII.ESC & "[H");
            Await ("First ready review");
            Send ([1 => ASCII.ESC]);
         end if;
      end if;
      for Turn in 1 .. 300 loop
         Collect (50);
         if Child_Guards.Wait (Guard, 0.01, Result) then
            Finished := True;
            exit;
         end if;
      end loop;
      Collect (0);
      Assert (Finished and then Result.State = Sp.Wait_Exited
              and then (if Choose_All then Result.Exit_Code /= 0 else Result.Exit_Code = E.Exit_Cancelled),
              "work chooser did not stop as requested: " & To_String (Output));
      if Choose_All and then not Modelled then
         Assert (Ada.Strings.Fixed.Index (To_String (Output), E.Diagnostic_Code (E.Framework_Input_Missing)) > 0,
                 "work without a model did not report its missing execution binding: " & To_String (Output));
      end if;
      Pty.Close (Pair);
      if Modelled then
         Put (Root & "-selected-work.txt", To_String (Output));
         Assert (Ada.Strings.Fixed.Index (To_String (Output), "task.max_steps.implementation") > 0
                 and then Ada.Strings.Fixed.Index (To_String (Output), "agents.max_steps") > 0,
                 "the explicit run did not explain both enforced step ceilings");
         Assert (Authority (False, False) = To_String (Static_Before), "selected work changed persistent authority");
         Check_Independent_Failure;
      else
         Assert (Authority = To_String (Before), "work browsing changed configuration, definitions or standing");
      end if;
      Assert (Read (Root & "/src/hello.adb") = Before_Body, "work browsing rewrote project source");
   exception
      when others =>
         Pty.Close (Pair);
         raise;
   end Browse;
begin
   Assert (Pty.Is_Supported, "guided work checks require Linux pseudo-terminals");
   Say (Root, "/req new Preserve bytes text=The checked source SHALL preserve bytes");
   Say (Root, "/req accept REQ-001");
   Say (Root, "/req new Bound input text=The checked source SHALL bound input");
   Say (Root, "/req accept REQ-002");
   Say (Root, "/task new First ready review kind=implementation component=core requirements=REQ-001,REQ-002");
   Say (Root, "/task accept " & Id_For ("First ready review"));
   Say (Root, "/task new Second ready review kind=analysis");
   Say (Root, "/task accept " & Id_For ("Second ready review"));
   Say (Root, "/task new Waiting candidate kind=analysis");
   Say (Root, "/task new Waiting dependency kind=analysis depends_on=" & Id_For ("Waiting candidate"));
   Say (Root, "/task accept " & Id_For ("Waiting dependency"));
   Before := To_Unbounded_String (Authority);
   Browse ("", False);
   Browse ("Waiting candidate", True);
   Browse ("not-a-task", False);
   Browse ("", False, Choose_All => True);
   --  Reuse the existing deterministic provider protocol fixture solely
   --  to test dispatch and independent evidence, not model correctness.
   D.Create_Path (D.Containing_Directory (Model));
   Put (Model, "GGUF existing deterministic provider fixture" & LF);
   Static_Before := To_Unbounded_String (Authority (Runtime_Too => False));
   Browse ("", False, Choose_All => True, Modelled => True);
exception
   when others =>
      S.Close (Store);
      raise;
end Guided_Work_Preserves_Approval;
