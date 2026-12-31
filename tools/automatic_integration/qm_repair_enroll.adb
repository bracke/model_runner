with Ada.Command_Line;
with Ada.Containers.Indefinite_Ordered_Sets;
with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Streams.Stream_IO;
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
      Digest : constant String := "47c7cd2d3fcd188df347d0d5307e984510fa89d7301534dad519a869805f30e0";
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
   if C.Argument_Count /= 2 or else C.Argument (1) not in "--preview" | "--check" | "--enroll" or else
     Repair_Projects.Project_Number (C.Argument (2)) = 0 then raise Program_Error with "invalid enrollment"; end if;
   declare
      Root : constant String := C.Argument (2);
      Apply : constant Boolean := C.Argument (1) = "--enroll";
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
      Add ("profile." & Kind, "build[timeout=1800, keep=summary]: alr -n build");
      Add ("set.task.gates." & Kind, "children" & ASCII.LF & "implementation_present" & ASCII.LF &
           "integration" & ASCII.LF & "no_blocking_issue" & ASCII.LF & "verification");
      Add (Prefix & "read_source", "roots=src/");
      if Project = 1 and then R.Has (Existing, Prefix & "write_source")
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
