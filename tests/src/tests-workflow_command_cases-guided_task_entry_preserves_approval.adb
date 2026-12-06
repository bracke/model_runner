with Ada.Real_Time;
with Ada.Streams;
with Child_Guards;
with Hostkit;
with Hostkit.Descriptors;
with Hostkit.Pty;
with Hostkit.Spawn;

separate (Tests.Workflow_Command_Cases)
procedure Guided_Task_Entry_Preserves_Approval (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   package Pty renames Hostkit.Pty;
   package Descriptors renames Hostkit.Descriptors;
   package Spawn renames Hostkit.Spawn;
   use type Ada.Real_Time.Time;
   use type Ada.Streams.Stream_Element_Offset;
   use type Descriptors.Transfer_Outcome;
   use type Spawn.Spawn_Outcome;
   use type Spawn.Wait_State;
   Root : constant String := Fresh ("guided-task-approval", Apart => False);
   --  The name the linker gives the suite's own program, which differs by host.
   Helper : constant String :=
     D.Full_Name (if D.Exists ("bin/tests") then "bin/tests" else "bin/tests.exe");
   Store : S.Store;
   Recovery : S.Recovery_Report;
   Status : E.Error_Info;
   Original_Config : Unbounded_String;
   type Title_Action is (Command_In_Value, Text_Value, Cancel_Form);

   procedure Form (Action : Title_Action) is
      Pair : Pty.Pair;
      Options : Spawn.Options;
      Child : Spawn.Process_Handle;
      Watcher : Child_Guards.Guard;
      Result : Spawn.Status;
      Arguments : Hostkit.String_Vectors.Vector;
      Said : Unbounded_String;
      Mark : Positive := 1;

      procedure Collect (Wait : Integer) is
         Buffer : Ada.Streams.Stream_Element_Array (1 .. 4096);
         Last : Ada.Streams.Stream_Element_Offset;
      begin
         if Descriptors.Wait_Readable (Pair.From_Child, Wait)
           and then Descriptors.Read (Pair.From_Child, Buffer, Last) = Descriptors.Transfer_Ok
           and then Last >= Buffer'First
         then
            for Value of Buffer (Buffer'First .. Last) loop
               Append (Said, Character'Val (Value));
            end loop;
            Assert (Length (Said) <= 256 * 1024, "the guided form exceeded its bounded transcript");
         end if;
      end Collect;

      procedure Await (Text : String) is
         Deadline : constant Ada.Real_Time.Time := Ada.Real_Time.Clock + Ada.Real_Time.Seconds (10);
      begin
         loop
            exit when Mark <= Length (Said)
              and then Ada.Strings.Fixed.Index (To_String (Said), Text, Mark) > 0;
            Assert (Ada.Real_Time.Clock < Deadline,
                    "the guided form did not ask for " & Text & LF & To_String (Said));
            Collect (50);
         end loop;
      end Await;

      procedure Send (Text : String) is
         Keys : Ada.Streams.Stream_Element_Array (1 .. Ada.Streams.Stream_Element_Offset (Text'Length));
         Last : Ada.Streams.Stream_Element_Offset;
      begin
         for Index in Text'Range loop
            Keys (Ada.Streams.Stream_Element_Offset (Index - Text'First + 1)) := Character'Pos (Text (Index));
         end loop;
         Mark := Length (Said) + 1;
         declare
            Transfer : constant Descriptors.Transfer_Outcome := Descriptors.Write (Pair.To_Child, Keys, Last);
            Whole : constant Boolean := Last = Keys'Last;
         begin
            Assert (Transfer = Descriptors.Transfer_Ok and then Whole,
                    "a guided-form answer was not written whole");
         end;
      end Send;

      Finished : Boolean := False;
   begin
      Assert (Pty.Open (Pair), "the guided form could not open a pseudo-terminal");
      Options.Working_Directory := To_Unbounded_String (Root);
      Options.Environment.Append (To_Unbounded_String ("TERM=xterm"));
      Assert (Pty.Set_Size (Pair, (Rows => 24, Columns => 80)) and then Pty.Attach (Pair, Options),
              "the guided form could not attach its terminal");
      Arguments.Append (To_Unbounded_String ("session-command"));
      Arguments.Append (To_Unbounded_String ("/task new"));
      Assert (Spawn.Start (Helper, Arguments, Options, Child) = Spawn.Spawn_Ok,
              "the native guided task command did not start");
      Child_Guards.Watch (Watcher, Child);
      Pty.Close_Device (Pair);
      Await ("Select the kind of task");
      Send (ASCII.ESC & "[B" & ASCII.CR);
      Await ("title");
      case Action is
         when Command_In_Value =>
            Send ("/task accept TASK-001" & ASCII.CR);
            Await ("command was not run");
         when Text_Value =>
            Send ("Inspect bounded input" & ASCII.CR);
            Await ("notes");
            Send ("Keep independent checks as the completion evidence." & ASCII.CR);
         when Cancel_Form =>
            Send ([1 => ASCII.ESC]);
      end case;
      for Turn in 1 .. 300 loop
         Collect (50);
         if Child_Guards.Wait (Watcher, 0.01, Result) then
            Finished := True;
            exit;
         end if;
      end loop;
      Assert (Finished and then Result.State = Spawn.Wait_Exited,
              "the guided task command did not finish within its bound: " & To_String (Said));
      Assert (Result.Exit_Code = (if Action = Text_Value then 0 else E.Exit_Cancelled),
              "the guided task command reported the wrong outcome: " & To_String (Said));
      Pty.Close (Pair);
   exception
      when others =>
         Pty.Close (Pair);
         raise;
   end Form;

   function Task_Count return Natural is
      Count : Natural;
   begin
      S.Open (Store, Root, Recovery, Status);
      Check (Status, "open guided task inventory");
      Count := Natural (Tk.List (Store).Length);
      S.Close (Store);
      return Count;
   end Task_Count;
begin
   if not Pty.Is_Supported then
      Ada.Text_IO.Put_Line ("note: guided task entry needs a host pseudo-terminal");
      return;
   end if;
   Say (Root, "/task new Existing candidate kind=analysis", "TASK-001");
   S.Open (Store, Root, Recovery, Status);
   Check (Status, "open guided configuration");
   Original_Config := To_Unbounded_String (R.Serialize (Cf.Required (Store)));
   S.Close (Store);
   Form (Command_In_Value);
   Assert (Task_Count = 1 and then Task_State (Root) = "candidate",
           "text entered into a field executed an approval command or created a task");
   Form (Cancel_Form);
   Assert (Task_Count = 1 and then Task_State (Root) = "candidate",
           "cancelling a required field created or approved work");
   Form (Text_Value);
   Assert (Task_Count = 2 and then Task_State (Root) = "candidate",
           "guided entry lost the new candidate or changed the existing candidate's approval");
   S.Open (Store, Root, Recovery, Status);
   Check (Status, "read guided task definition");
   for Id of Tk.List (Store) loop
      if Id /= "TASK-001" then
         declare
            Value : R.Item;
         begin
            Tk.Definition (Store, Id, Value, Status);
            Check (Status, "read the newly entered task");
            Assert (R.Get (Value, "title") = "Inspect bounded input" and then R.Get (Value, "kind") = "analysis"
                    and then R.Get (Value, "notes") = "Keep independent checks as the completion evidence."
                    and then Tk.State_Of (Store, Id) = "candidate",
                    "the guided form lost its chosen kind, title, notes or undecided standing");
         end;
      end if;
   end loop;
   Assert (R.Serialize (Cf.Required (Store)) = To_String (Original_Config),
           "guided entry changed configuration or execution permissions");
   for Name of S.Names (Store, F.Invocations_Area) loop
      Assert (Ada.Strings.Fixed.Index (Name, "INV-") /= Name'First,
              "guided task entry invented an inference invocation");
   end loop;
   S.Close (Store);
   Assert (Calls = 0 and then Read (Root & "/src/hello.adb") = Before_Body,
           "guided task entry ran an agent or rewrote source");
exception
   when others =>
      S.Close (Store);
      raise;
end Guided_Task_Entry_Preserves_Approval;
