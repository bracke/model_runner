with Ada.Command_Line;
with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Exceptions;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada.Text_IO;
with Ada_Quality.Checks;
with Ada_Quality.Policy;
with Ada_Quality.Types;
with GNAT.SHA256;
with Improve.Incident_Planning;
with Project_Tools.Files;
with Quality_Manager.Integrations.Observations;
with Quality_Manager.Integrations.Processes;
with Quality_Manager.Production;
with Quality_Manager.Release_Policy;
with Repair_Projects;
with Repair_Scope;

--  Read-only diagnosis. Never check out a branch, run upstream code or
--  publish an assessment. Only the pinned scanner reads candidate bytes.
procedure QM_Incident_Plan is
   package C renames Ada.Command_Line;
   package F renames Ada.Directories;
   package Check renames Ada_Quality.Checks;
   package Plan renames Improve.Incident_Planning;
   package P renames Quality_Manager.Integrations.Processes;
   package Obs renames Quality_Manager.Integrations.Observations;
   package Prod renames Quality_Manager.Production;
   use type Ada_Quality.Types.Indicator_Id, Obs.Outcome;
   subtype U is Unbounded_String;
   function B (S : String) return U renames To_Unbounded_String;
   function T (S : U) return String renames To_String;
   function Arg (N : Positive) return String renames C.Argument;
   function Hash (S : String) return String is (GNAT.SHA256.Digest (S));
   function Read (Path : String) return String renames Quality_Manager.Release_Policy.Read_Regular_File;
   Temp : constant String := "/tmp/qm-incident-source";
   type Args is array (Positive range <>) of U;

   function Git (Params : Args) return String is
      Input : P.Request;
      Output : P.Execution_Result;
   begin
      Input.Executable := B ("/usr/bin/git");
      Input.Working_Directory := B (Arg (1));
      Input.Environment.Append (B ("PATH=/usr/bin:/bin"));
      Input.Environment.Append (B ("GIT_OPTIONAL_LOCKS=0"));
      Input.Environment.Append (B ("GIT_NO_LAZY_FETCH=1"));
      Input.Environment.Append (B ("GIT_ALLOW_PROTOCOL="));
      Input.Environment.Append (B ("GIT_CONFIG_NOSYSTEM=1"));
      Input.Arguments.Append (B ("--no-replace-objects"));
      for Param of Params loop Input.Arguments.Append (Param); end loop;
      P.Execute (Input, Output);
      if Obs.Inspect (Output, False).Kind /= Obs.Completed then return ""; end if;
      return T (Output.Standard_Output);
   end Git;

   --  An upstream refactoring can move an existing handler into a nested
   --  subprogram. For investigation only, compare the lines without leading
   --  spaces. Qualification still checks the exact original inventories.
   function Unindent (Data : String) return String is
      Result : U;
      Leading : Boolean := True;
   begin
      for Ch of Data loop
         if not Leading or else Ch /= ' ' then
            Append (Result, Ch);
            Leading := Ch = ASCII.LF;
         end if;
      end loop;
      return T (Result);
   end Unindent;

   function Investigate (Project : Positive) return Plan.Proposal is
      Root : constant String := Arg (1);
      Native : constant String := Repair_Projects.Native_Id (Root);
      Policy : constant Ada_Quality.Policy.Quality_Policy := Ada_Quality.Policy.Default;
      Baseline : constant Check.Source_Analysis := Check.Analyze_Source (Root, Policy);

      function Candidate (Path : String) return Plan.Proposal is
         Files : constant Project_Tools.Files.Path_List := [B (Path)];
         Before : constant Check.Source_Analysis := Check.Analyze_Changed_Sources (Root, Files, Policy);
         Current : constant String := Read (Root & "/" & Path);
         Revisions : constant String := Git
           ([B ("rev-list"), B ("--no-merges"), B ("HEAD..@{upstream}"), B ("--"), B (Path)]);
         Start : Positive := Revisions'First;
         Stop : Natural;
      begin
         while Start <= Revisions'Last loop
            Stop := Ada.Strings.Fixed.Index (Revisions, "" & ASCII.LF, Start);
            exit when Stop = 0;
            declare
               Id : constant String := Revisions (Start .. Stop - 1);
            begin
               if Prod.Hex (Id, 40)
                 and then Git ([B ("diff-tree"), B ("--no-commit-id"), B ("--name-only"), B ("-r"), B (Id)])
                   = Path & ASCII.LF
                 and then Git ([B ("cat-file"), B ("blob"), B (Id & "^:" & Path)]) = Current
               then
                  declare
                     Proposed : constant String := Git ([B ("cat-file"), B ("blob"), B (Id & ":" & Path)]);
                  begin
                     if Proposed /= "" and then Proposed /= Current
                       and then Repair_Scope.Same_Exemptions (Unindent (Current), Unindent (Proposed))
                     then
                        F.Create_Path (F.Containing_Directory (Temp & "/" & Path));
                        Project_Tools.Files.Write_Raw_File (Temp & "/" & Path, Proposed);
                        if Hash (Read (Temp & "/" & Path)) = Hash (Proposed)
                          and then Plan.Improves_Complexity
                            (Before, Check.Analyze_Changed_Sources (Temp, Files, Policy))
                        then
                           return Plan.Plan (Native, Arg (2), Arg (3), Path, Hash (Current), Id, Hash (Proposed));
                        end if;
                     end if;
                  end;
               end if;
            end;
            Start := Stop + 1;
         end loop;
         return Plan.Plan (Native, Arg (2), Arg (3), Path, Hash (Current));
      end Candidate;
   begin
      if Baseline.Complexity_Violations > 0 then
         for Finding of Baseline.Findings loop
            if Finding.Indicator = Ada_Quality.Types.SRC_03 and then Finding.Rule /= "review-waiver"
              and then Repair_Scope.Allowed (Project, T (Finding.Relative_Path), False)
            then
               return Candidate (T (Finding.Relative_Path));
            end if;
         end loop;
      end if;
      return Plan.Plan (Native, Arg (2), Arg (3));
   end Investigate;
begin
   C.Set_Exit_Status (C.Failure);
   if C.Argument_Count /= 3 or else F.Current_Directory /= "/tmp"
     or else not Ada.Environment_Variables.Exists ("PHASE12_SOURCE")
     or else F.Exists (Temp) or else Repair_Projects.Project_Number (Arg (1)) = 0
     or else not Prod.Hex (Arg (2), 16) or else not Prod.Hex (Arg (3))
     or else Check.Source_Fingerprint (Arg (1)) /= Arg (2)
   then raise Program_Error with "invalid or stale incident inputs"; end if;
   declare
      Draft : constant Plan.Proposal := Investigate (Repair_Projects.Project_Number (Arg (1)));
   begin
      if Check.Source_Fingerprint (Arg (1)) /= Arg (2) then raise Program_Error with "source drift"; end if;
      Ada.Text_IO.Put_Line ("proposal=" & T (Draft.Identity));
      Ada.Text_IO.Put_Line (Slice (Draft.Body_Text, 1, Length (Draft.Body_Text) - 1));
   end;
   C.Set_Exit_Status (C.Success);
exception
   when E : others => Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, Ada.Exceptions.Exception_Message (E));
end QM_Incident_Plan;
