with Ada_Quality.Execution;
with Ada_Quality.Candidate_Sources;
with Ada_Quality.Policy;
with Quality_Manager.Compiler_Diagnostics;
with Quality_Manager.Candidates;

package Repair_Compiler is
   function Compile_Unit (Directory, Project, Unit_Name : String; Timeout, Limit : Positive)
      return Ada_Quality.Execution.Run_Result;
   --  Compile one unit with warnings as errors. Code generation detects
   --  definite runtime exceptions that semantic checks alone can miss.

   function Check (Subject : Quality_Manager.Candidates.Evidence;
                   Source : Ada_Quality.Candidate_Sources.View; Path, Original_SHA : String;
                   Policy : Ada_Quality.Policy.Quality_Policy)
      return Quality_Manager.Compiler_Diagnostics.Report;
   --  Only reject errors specific to the approved file. All other outcomes go to the full assessor.
end Repair_Compiler;
