with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Numerics.Long_Elementary_Functions;
with Ada.Real_Time;
with Ada.Streams;
with Ada.Streams.Stream_IO;
with Ada.Strings.Unbounded;
with AUnit.Assertions;
with Child_Guards;
with Ada.Text_IO;
with Hostkit;
with Hostkit.Descriptors;
with Hostkit.Process;
with Hostkit.Pty;
with Hostkit.Spawn;
with Project_Tools.Files;
with Project_Tools.Text;
with Tiny_Model;
with GNAT.SHA256;
with Model_Runner.Errors;
with Model_Runner.Framework.Configurations;
with Model_Runner.Framework.Context;
with Model_Runner.Framework.Records;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Tasks;
with Model_Runner.Framework.Templates;
with Model_Runner.Framework.Work;
with Model_Runner.Framework.Workspaces;
with Version.Init;

package body Tests.Interactive_Command is
   use AUnit.Assertions;
   function Text_Of (Path : String) return String renames Project_Tools.Files.Read_Raw_File;
   procedure Native_Project
     (Root, Authority, Program : String;
      Ready, Candidate, Pending, Workspace : out Ada.Strings.Unbounded.Unbounded_String) is separate;
   procedure File_Commands (Home, Binary : String) is separate;
   procedure Check (Restore_Settings : not null access procedure) is separate;
end Tests.Interactive_Command;
