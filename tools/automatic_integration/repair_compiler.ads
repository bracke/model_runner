with Ada_Quality.Execution;
with Ada_Quality.Candidate_Sources;
with Ada_Quality.Policy;
with Quality_Manager.Compiler_Diagnostics;
with Quality_Manager.Candidates;

package Repair_Compiler is
   function Compile_Unit (Directory, Project, Unit_Name : String; Timeout, Limit : Positive)
      return Ada_Quality.Execution.Run_Result;
   --  Force a semantic check of the selected unit without linking or running project code.

   function Check (Subject : Quality_Manager.Candidates.Evidence;
                   Source : Ada_Quality.Candidate_Sources.View; Path, Original_SHA : String;
                   Policy : Ada_Quality.Policy.Quality_Policy)
      return Quality_Manager.Compiler_Diagnostics.Report;
   --  Only reject errors specific to the approved file. All other outcomes go to the full assessor.
end Repair_Compiler;
