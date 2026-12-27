with Ada.Directories;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada_Quality.Workspaces;
with GNAT.SHA256;
with Quality_Manager.Release_Policy;
with Ada.Text_IO;

package body Repair_Compiler is
   package E renames Ada_Quality.Execution;
   package W renames Ada_Quality.Workspaces;
   package Sources renames Ada_Quality.Candidate_Sources;
   package Diagnostics renames Quality_Manager.Compiler_Diagnostics;
   use type E.Run_Status;
   function B (S : String) return Unbounded_String renames To_Unbounded_String;

   function Compile_Unit (Directory, Project, Unit_Name : String; Timeout, Limit : Positive)
      return E.Run_Result is
      --  Clean snapshots omit generated config/*.gpr. A current lock file
      --  alone does not make alr exec regenerate the project files.
      Config : constant E.Run_Result := E.Run
        (Directory, "alr", [B ("-n"), B ("build"), B ("--stop-after=generation")], Timeout, Limit);
   begin
      if Config.Status /= E.Completed or else Config.Exit_Code /= 0 or else Config.Truncated then
         Ada.Text_IO.Put_Line ("Compiler configuration unavailable " & Config.Status'Image & Config.Exit_Code'Image);
         --  Never classify setup output as compiler diagnostics.
         return (others => <>);
      end if;
      return E.Run (Directory, "alr",
             [B ("-n"), B ("exec"), B ("--"), B ("gprbuild"), B ("-q"), B ("-p"), B ("-P"), B (Project),
              B ("-f"), B ("-c"), B ("-u"), B (Unit_Name), B ("-cargs:Ada"), B ("-gnatwe")],
             Timeout, Limit);
   end Compile_Unit;

   function Check (Subject : Quality_Manager.Candidates.Evidence;
                   Source : Sources.View; Path, Original_SHA : String;
                   Policy : Ada_Quality.Policy.Quality_Policy) return Diagnostics.Report is
      Root : constant String := Sources.Registered_Path (Source);
      Project : constant String := Ada.Directories.Simple_Name (Root) & ".gpr";
      Name : constant String := Ada.Directories.Simple_Name (Path);
      Empty : Diagnostics.Report;
      function Build (Proposed : Boolean) return E.Run_Result is
         Stage : W.Workspace;
         Result : E.Run_Result;
      begin
         if Proposed then
            W.Prepare_Candidate (Stage, Source, "repair-check");
         else
            W.Prepare (Stage, Root, "repair-reference");
            if GNAT.SHA256.Digest (Quality_Manager.Release_Policy.Read_Regular_File
              (W.Path (Stage) & "/" & Path)) /= Original_SHA
            then raise Constraint_Error with "reference unit changed"; end if;
         end if;
         Result := Compile_Unit (W.Path (Stage), Project, Name, Policy.Process_Timeout_Seconds,
                                 Policy.Maximum_Output_Bytes);
         if Proposed then Sources.Verify_Staged (Source, W.Path (Stage), Before_Tools => False); end if;
         W.Cleanup (Stage);
         return Result;
      exception
         when others =>
            if W.Is_Active (Stage) then W.Cleanup (Stage); end if;
            raise;
      end Build;
      Candidate, Reference : E.Run_Result;
   begin
      if not Ada.Directories.Exists (Root & "/" & Project) then return Empty; end if;
      Candidate := Build (True);
      if Candidate.Status = E.Completed and then Candidate.Exit_Code = 0 then return Empty; end if;
      if Candidate.Status /= E.Completed or else Candidate.Truncated or else Candidate.Exit_Code not in 1 | 4 then
         Ada.Text_IO.Put_Line ("Compiler check inconclusive " & Candidate.Status'Image & Candidate.Exit_Code'Image);
         return Empty;
      end if;
      Reference := Build (False);
      if Reference.Status /= E.Completed or else Reference.Exit_Code /= 0 or else Reference.Truncated then
         Ada.Text_IO.Put_Line ("Reference compile failed " & Reference.Status'Image & Reference.Exit_Code'Image);
         return Empty;
      end if;
      return Diagnostics.Inspect
        (Subject, Name, True, True, Candidate.Exit_Code, To_String (Candidate.Output));
   end Check;
end Repair_Compiler;
