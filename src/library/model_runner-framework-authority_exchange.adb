with Ada.Directories;
with GNAT.OS_Lib;
with Hostkit.Fs;
with Hostkit.Private_Paths;
with Model_Runner.Framework.Candidates;
with Model_Runner.Framework.Configuration_Records;
with Model_Runner.Framework.Execution;
with Model_Runner.Framework.Files;

package body Model_Runner.Framework.Authority_Exchange is
   use Ada.Strings.Unbounded;
   use type Ada.Directories.File_Size;
   use type Authority_Contracts.Contract_Kind;
   package E renames Model_Runner.Errors;
   package D renames Ada.Directories;
   package R renames Records;
   package Cfg renames Configuration_Records;

   procedure Refuse (Detail : String; Status : out E.Error_Info) is
   begin
      Status := E.Make (E.Framework_Integration_Refused);
      E.Add_Text (Status, "detail", Detail);
   end Refuse;

   function Safe_Absolute (Path : String) return Boolean is
   begin
      return Path'Length in 2 .. 4_096 and then Files.Is_Absolute (Path)
        and then (for all Byte of Path => Byte >= ' ' and then Byte /= ASCII.DEL)
        and then Files.Same_Spelling (D.Full_Name (Path), Path)
        and then Files.Is_Without_Links (Path);
   end Safe_Absolute;

   function Within (Path, Root : String) return Boolean
   is (Path = Root or else
       (Path'Length > Root'Length and then Path (Path'First .. Path'First + Root'Length) = Root & "/"));

   procedure Run
     (Item : Stores.Store; Contract : Authority_Contracts.Contract_Kind; Binding : R.Item;
      Excluded_Roots : Name_Lists.Vector; Payload : out Unbounded_String; Status : out E.Error_Info)
   is
      Config : R.Item;
      Arguments : Name_Lists.Vector;
      Outcome : Execution.Outcome;
      Timeout : Positive := 30;
      Label : constant String := (if Contract = Authority_Contracts.Integration then "integration" else "recovery");

      function Outside (Path, Project : String) return Boolean is
      begin
         if Within (Path, Project) or else Excluded_Roots.Is_Empty then
            return False;
         end if;
         for Root of Excluded_Roots loop
            if not Safe_Absolute (Root) or else Within (Path, Root) then
               return False;
            end if;
         end loop;
         return True;
      end Outside;
   begin
      Payload := Null_Unbounded_String;
      if not Stores.Is_Open (Item) or else Stores.Is_Read_Only (Item) then
         Refuse ("independent authority requires an exclusive writable native store", Status);
         return;
      end if;
      Cfg.Read (Item, Config, Status);
      if E.Is_Error (Status) then
         return;
      end if;
      declare
         Project : constant String := D.Full_Name (D.Containing_Directory (Stores.Root (Item)));
         Program : constant String := R.Get (Config, "scalar.work.qualification_program");
         Database : constant String := R.Get (Config, "scalar.work.qualification_database");
         Home : constant String := Hostkit.Fs.Join (D.Full_Name (Stores.Root (Item)), "runtime/qualified-" & Label);
         Directory : constant String := Hostkit.Fs.Join
           (Home, Authority_Contracts.Request_SHA256 (Contract, Binding));
         Request_Path : constant String := Hostkit.Fs.Join (Directory, "request.json");
         Output_Path : constant String := Hostkit.Fs.Join (Directory, "reply.json");

         --  The first requirement the configured authority misses, or nothing.
         function Missed return String
         is (if R.Get (Binding, "project") /= Stores.Project_Id (Item) then "the project's identity differs"
             elsif R.Get (Binding, "project_directory") /= Project then "the project's folder differs"
             elsif not Safe_Absolute (Program) then "the verifier's path is not a plain absolute one"
             elsif not Safe_Absolute (Database) then "the authority store's path is not a plain absolute one"
             elsif not D.Exists (Database) then "the authority store is missing"
             elsif R.Get (Binding, "issuer") = ""
               or else R.Get (Binding, "issuer") /= R.Get (Config, "scalar.work.qualification_issuer")
             then "the issuer differs"
             elsif R.Get (Binding, "verifier_sha256") /= R.Get (Config, "scalar.work.qualification_program_sha256")
             then "the verifier's digest differs"
             elsif not Outside (Program, Project) then "the verifier is not outside every governed folder"
             elsif not Outside (Database, Project) then "the authority store is not outside every governed folder"
             else "");

         procedure Check_Program (Detail : String) is
            Digest : Unbounded_String;
            Size, Executable : Natural;
         begin
            Candidates.File_Hash (Program, Digest, Size, Executable, Status);
            if E.Is_Ok (Status) and then To_String (Digest) /= R.Get (Binding, "verifier_sha256") then
               Refuse (Detail, Status);
            end if;
         end Check_Program;

         --  Leave a file just written to its owner alone.
         function Restricted (Path : String) return Boolean is
            use type GNAT.OS_Lib.File_Descriptor;
            File : constant GNAT.OS_Lib.File_Descriptor := GNAT.OS_Lib.Open_Read_Write (Path, GNAT.OS_Lib.Binary);
         begin
            return Good : constant Boolean :=
              File /= GNAT.OS_Lib.Invalid_FD and then Hostkit.Private_Paths.Restrict_Open_File (Integer (File))
            do
               if File /= GNAT.OS_Lib.Invalid_FD then
                  GNAT.OS_Lib.Close (File);
               end if;
            end return;
         end Restricted;

         procedure Prepare_Exchange is
         begin
            if not Safe_Absolute (Directory) or else not Safe_Absolute (Request_Path)
              or else not Safe_Absolute (Output_Path) or else not Files.Make_Directory (Directory)
              or else not Hostkit.Private_Paths.Ensure_Directory (Home)
              or else not Hostkit.Private_Paths.Ensure_Directory (Directory)
            then
               Refuse ("independent authority exchange directory could not be kept private", Status);
               return;
            end if;
            Files.Write_Whole
              (Request_Path, Authority_Contracts.Encode_Request (Contract, Binding), Status);
            if E.Is_Error (Status) then
               return;
            elsif not Restricted (Request_Path) then
               Refuse ("independent authority request could not be kept private", Status);
            end if;
         end Prepare_Exchange;

         procedure Invoke_Authority is
         begin
            Arguments.Append ("authorize-" & Label);
            Arguments.Append ("--database");
            Arguments.Append (Database);
            Arguments.Append ("--request");
            Arguments.Append (Request_Path);
            Arguments.Append ("--format");
            Arguments.Append ("json");
            Execution.Run_Harness
              (Project, Program, Arguments, Directory, Output_Path, Timeout, Outcome, Empty_Environment => True);
            if not Outcome.Started or else Outcome.Timed_Out or else Outcome.Cancelled or else Outcome.Exit_Status /= 0
            then
               Refuse ("independent " & Label & " authority did not return a successful bounded decision", Status);
               return;
            elsif not D.Exists (Output_Path) or else D.Size (Output_Path) > 16_384 then
               Refuse ("independent " & Label & " authority reply is missing or exceeds its contract bound", Status);
               return;
            end if;
            Files.Read_Text (Output_Path, Payload, Status);
         end Invoke_Authority;
      begin
         if Missed /= "" then
            Refuse ("independent verifier and authority store must be pinned outside the governed project: "
                    & Missed, Status);
            return;
         end if;
         Check_Program ("independent verifier bytes differ from the operator's pinned digest");
         if E.Is_Error (Status) then
            return;
         end if;
         if R.Get (Config, "scalar.work.qualification_timeout") /= "" then
            Timeout := Positive'Min (30, Positive'Value (R.Get (Config, "scalar.work.qualification_timeout")));
         end if;
         Prepare_Exchange;
         if E.Is_Error (Status) then
            return;
         end if;
         Invoke_Authority;
         if E.Is_Error (Status) then
            Payload := Null_Unbounded_String;
            return;
         end if;
         Check_Program ("independent verifier changed during authorization");
         if E.Is_Error (Status) then
            Payload := Null_Unbounded_String;
         end if;
      end;
   exception
      when Constraint_Error | D.Name_Error | D.Use_Error =>
         Payload := Null_Unbounded_String;
         Refuse ("independent " & Label & " authority configuration or exchange is unavailable", Status);
   end Run;
end Model_Runner.Framework.Authority_Exchange;
