with Ada.Command_Line;
with Ada.Containers.Indefinite_Ordered_Sets;
with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Streams.Stream_IO;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded;
with GNAT.OS_Lib;
with GNAT.SHA256;
with Jsonlib.Documents;
with Jsonlib.Errors;
with Jsonlib.Parsers;
with Ada.Exceptions;
with Ada.Text_IO;
with Model_Runner.Errors;
with Model_Runner.Framework.Configurations;
with Model_Runner.Framework.Records;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Verification;
with Repair_Projects;

--  No changes to existing task kinds, verification gates or global permissions.
procedure QM_Repair_Enroll is
   package C renames Ada.Command_Line;
   package F renames Model_Runner.Framework;
   package E renames Model_Runner.Errors;
   package R renames F.Records;
   package Config renames F.Configurations;
   Kind : constant String := "phase12_source_repair";
   Prefix : constant String := "map.permission.kind." & Kind & ".";
   Native : F.Stores.Store;
   Status : E.Error_Info;
   Existing : R.Item;
   Changes : Config.Value_Maps.Map;
   Planned : Config.Change_Plan;
   Revision : Natural;
   Recovery : F.Stores.Recovery_Report;

   --  Run_Headless reads scalar.work.model, independently of the model
   --  profile used to specify the task's context and tool budget.
   function Enrolled_Model return String is
      package IO renames Ada.Streams.Stream_IO;
      use type IO.Count;
      Digest : constant String := "3f31a8e8a7e6029d317fd27b1b7f6e6436ce14a18957ae51a77bb3078047e360";
      Path : constant String := Ada.Environment_Variables.Value ("HOME")
        & "/.config/quality-manager/automatic/profile-" & Digest (1 .. 12) & ".json";
      File : IO.File_Type;
      Doc : Jsonlib.Documents.Document;
      Error : Jsonlib.Errors.Error_Info;
   begin
      IO.Open (File, IO.In_File, Path);
      if IO.Size (File) not in 1 .. 65_536 then raise Program_Error with "invalid health profile size"; end if;
      declare
         Data : String (1 .. Natural (IO.Size (File)));
      begin
         String'Read (IO.Stream (File), Data);
         IO.Close (File);
         if GNAT.SHA256.Digest (Data) /= Digest then raise Program_Error with "health profile differs"; end if;
         Jsonlib.Parsers.Parse (Data, Doc, Error);
         if Jsonlib.Errors.Failed (Error) then raise Program_Error with "invalid health profile"; end if;
         return Doc.As_String (Doc.Member (Doc.Root, "model"));
      end;
   end Enrolled_Model;

   procedure Check is
   begin
      if not E.Is_Ok (Status) then
         raise Program_Error with E.Diagnostic_Code (Status.Code) & " " &
           E.Text_Of (Status, "name") & " " & E.Text_Of (Status, "detail");
      end if;
   end Check;
   function Source_Roots (Root : String) return String is
      package D renames Ada.Directories;
      package Sets is new Ada.Containers.Indefinite_Ordered_Sets (String);
      use Ada.Strings.Unbounded;
      Files : Sets.Set;
      Result : Unbounded_String := To_Unbounded_String ("roots=");
      procedure Collect (Item : D.Directory_Entry_Type) is
         Name : constant String := "src/" & D.Simple_Name (Item);
      begin
         if Repair_Projects.Quality_Source (Name, True) or else Repair_Projects.Quality_Source (Name, False) then
            if GNAT.OS_Lib.Is_Symbolic_Link (D.Full_Name (Item)) then raise Program_Error with "linked unit"; end if;
            Files.Include (Name);
         end if;
      end Collect;
   begin
      if GNAT.OS_Lib.Is_Symbolic_Link (Root & "/src") then raise Program_Error with "linked source root"; end if;
      D.Search (Root & "/src", "*", [D.Ordinary_File => True, others => False], Collect'Access);
      if Files.Is_Empty then raise Program_Error with "no Ada Quality units"; end if;
      for Name of Files loop
         if Length (Result) > 6 then Append (Result, '|'); end if;
         Append (Result, Name);
      end loop;
      return To_String (Result);
   end Source_Roots;

   procedure Add (Name, Value : String) is
   begin
      if R.Has (Existing, Name) then
         if R.Get (Existing, Name) /= Value then raise Program_Error with "conflicting " & Name; end if;
      else
         Changes.Include (Name, Value);
      end if;
   end Add;
begin
   if C.Argument_Count = 1 and then C.Argument (1) = "--self-test" then
      declare
         use Repair_Projects;
         package V renames Model_Runner.Framework.Verification;
         use type V.Check;
         Old : V.Check := V.Element (V.Parse_Profile (Summary_Check), 1);
         Current : constant V.Check_List := V.Parse_Profile (Complete_Check);
      begin
         if not Upgrade_Check (Summary_Check, "--preview") or else not Upgrade_Check (Summary_Check, "--enroll")
           or else Upgrade_Check (Summary_Check, "--check") or else Upgrade_Check (Summary_Check, "--retire-missing")
           or else Upgrade_Check (Complete_Check, "--enroll") or else Upgrade_Check (Summary_Check & " -f", "--enroll")
           or else Old.Keep_Whole or else not Old.Required or else Old.Timeout /= 1800
           or else Ada.Strings.Unbounded.To_String (Old.Command) /= "alr -n build"
         then raise Program_Error with "repair build retention migration"; end if;
         Old.Keep_Whole := True;
         if V.Length (Current) /= 1 or else V.Element (Current, 1) /= Old then
            raise Program_Error with "retention changed build policy";
         end if;
      end;
      Ada.Text_IO.Put_Line ("Repair profile retention tests passed");
      return;
   end if;
   if not ((C.Argument_Count = 2 and then C.Argument (1) in "--preview" | "--check" | "--enroll")
           or else (C.Argument_Count = 3 and then C.Argument (1) = "--retire-missing"
                    and then Repair_Projects.Project_Number (C.Argument (2)) = 1))
     or else Repair_Projects.Project_Number (C.Argument (2)) = 0
   then raise Program_Error with "invalid enrollment"; end if;
   declare
      Root : constant String := C.Argument (2);
      Retire : constant Boolean := C.Argument (1) = "--retire-missing";
      Apply : constant Boolean := Retire or else C.Argument (1) = "--enroll";
      Project : constant Positive := Repair_Projects.Project_Number (Root);
      Original : constant String := Repair_Projects.Write_Roots (Project);
      Paths : constant String := (if Project = 1 then Source_Roots (Root) else Original);
   begin
      if Apply then F.Stores.Open (Native, Root, Recovery, Status);
      else F.Stores.Open_To_Read (Native, Root, Status); end if;
      Check;
      Config.Read (Native, Existing, Status);
      Check;
      if F.Stores.Project_Id (Native) /= Repair_Projects.Native_Id (Root)
        or else R.Get (Existing, "scalar.work.integrate") /= "qualified"
        or else R.Get (Existing, "scalar.work.isolation") /= "workspace"
        or else R.Get (Existing, "scalar.execution.confine_writes") /= "true"
        or else R.Get (Existing, "scalar.work.qualification_issuer") /= "a6a3cc32-de5e-4dc7-ab31-0839379645c5"
      then raise Program_Error with "native enrollment differs"; end if;
      Add ("task_kind." & Kind, "notes?");
      Add ("scalar.task.isolation." & Kind, "workspace");
      Add ("scalar.task.max_seconds." & Kind, "5400");
      Add ("map.model." & Kind, "context=16384,reserve=8192,overhead=4096,tools=true");
      Add ("scalar.work.model", Enrolled_Model);
      if Project = 5 and then R.Get (Existing, "scalar.work.profile") = "phase12_baseline_audit" then
         Add ("map.model.phase12_baseline_audit", "context=16384,reserve=8192,overhead=4096,tools=true");
      else
         Add ("scalar.work.profile", Kind);
      end if;
      Add ("scalar.task.profile." & Kind, Kind);
      --  Qualification needs the complete output. Retain it when the
      --  original confined build runs, before sealing the workspace.
      declare
         Name : constant String := "profile." & Kind;
         Before : constant String := R.Get (Existing, Name);
      begin
         if Repair_Projects.Upgrade_Check (Before, C.Argument (1)) then
            Changes.Include (Name, Repair_Projects.Complete_Check);
         elsif Before = Repair_Projects.Summary_Check then
            Ada.Text_IO.Put_Line ("Legacy repair profile requires independent full-log recheck");
         else
            Add (Name, Repair_Projects.Complete_Check);
         end if;
      end;
      Add ("set.task.gates." & Kind, "children" & ASCII.LF & "implementation_present" & ASCII.LF &
           "integration" & ASCII.LF & "no_blocking_issue" & ASCII.LF & "verification");
      Add (Prefix & "read_source", "roots=src/");
      if Retire then
         declare
            Name : constant String := C.Argument (3);
            Before : constant String := R.Get (Existing, Prefix & "write_source");
            use Ada.Strings.Unbounded;
            After : Unbounded_String := To_Unbounded_String ("roots=");
            Start : Positive := Before'First + 6;
            Removed : Natural := 0;
         begin
            if not Repair_Projects.Includes_Unit (Before, Name) or else Ada.Directories.Exists (Root & "/" & Name)
              or else GNAT.OS_Lib.Is_Symbolic_Link (Root & "/" & Name)
            then raise Program_Error with "expected an enrolled, absent Ada Quality unit"; end if;
            while Start <= Before'Last loop
               declare
                  Stop : constant Natural := Ada.Strings.Fixed.Index (Before, "|", Start);
                  Unit : constant String := Before (Start .. (if Stop = 0 then Before'Last else Stop - 1));
               begin
                  if Unit = Name then
                     Removed := Removed + 1;
                  else
                     if Length (After) > 6 then Append (After, '|'); end if;
                     Append (After, Unit);
                  end if;
                  exit when Stop = 0;
                  Start := Stop + 1;
               end;
            end loop;
            if Removed /= 1 or else Before (Before'Last) = '|'
              or else not Repair_Projects.Quality_Subset (To_String (After), Paths)
              or else Length (After) + Name'Length + 1 /= Before'Length
            then raise Program_Error with "cannot retire exactly one source permission"; end if;
            Changes.Include (Prefix & "write_source", To_String (After));
         end;
      elsif Project = 1 and then R.Has (Existing, Prefix & "write_source")
        and then R.Get (Existing, Prefix & "write_source") = Original
      then
         Changes.Include (Prefix & "write_source", Paths);
      elsif Project = 1 and then C.Argument (1) = "--check"
        and then Repair_Projects.Quality_Subset (R.Get (Existing, Prefix & "write_source"), Paths)
      then
         --  A new source file does not invalidate existing grants or acquire a grant itself.
         null;
      else
         Add (Prefix & "write_source", Paths);
      end if;
      Add (Prefix & "run_tests", "profiles=" & Kind);
      for Capability of F.Name_Lists.Vector'
        (["read_specs", "write_specs", "run_build", "run_static_analysis", "execute_external_process",
          "create_children", "request_integration", "use_network", "propose_tasks"])
      loop
         Add (Prefix & Capability, "off");
      end loop;
      if Retire and then (Natural (Changes.Length) /= 1 or else Ada.Directories.Exists (Root & "/" & C.Argument (3))
                          or else GNAT.OS_Lib.Is_Symbolic_Link (Root & "/" & C.Argument (3))) then
         raise Program_Error with "retirement must only remove an absent unit";
      end if;
      if C.Argument (1) = "--check" and then not Changes.Is_Empty then
         raise Program_Error with "native repair kind not enrolled";
      end if;
      if not Changes.Is_Empty then
         Config.Plan_Change (Native, Changes, Planned, Status);
         Check;
         --  Validate every permission after normalization, before committing.
         for Cursor in Changes.Iterate loop
            declare
               Name : constant String := Config.Value_Maps.Key (Cursor);
            begin
               if R.Get (Planned.After, Name) /= Config.Value_Maps.Element (Cursor) then
                  raise Program_Error with "normalized repair setting differs " & Name;
               end if;
            end;
         end loop;
         if Apply then
            Config.Reconfigure (Native, Planned, Revision, Status);
            Check;
            Ada.Text_IO.Put_Line ("Recorded native repair configuration" & Revision'Image);
         else Ada.Text_IO.Put_Line ("Preview only, proposed fields" & Changes.Length'Image); end if;
      else Ada.Text_IO.Put_Line ("Repair kind current"); end if;
      F.Stores.Close (Native);
   end;
exception
   when Ex : others =>
      F.Stores.Close (Native);
      Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, Ada.Exceptions.Exception_Message (Ex));
      C.Set_Exit_Status (C.Failure);
end QM_Repair_Enroll;
