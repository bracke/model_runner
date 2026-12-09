with Ada.Directories;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada.Text_IO;
with AUnit.Assertions; use AUnit.Assertions;
with AUnit.Test_Cases;
with Hostkit.Fs;
with Model_Runner.CLI.Options;
with Model_Runner.CLI.Project_Commands;
with Model_Runner.Errors;
with Model_Runner.Framework;
with Model_Runner.Framework.Bootstrap;
with Model_Runner.Framework.Configurations;
with Model_Runner.Framework.Intent;
with Model_Runner.Framework.Records;
with Model_Runner.Framework.Stores;
with Model_Runner.Framework.Tasks;
with Model_Runner.Framework.Templates;
with Model_Runner.Framework.Work;
with Model_Runner.Localization;
with Model_Runner.Platform;
with Model_Runner.Presentation;
with Version.Init;

package body Tests.Coverage_Cases is
   package Dirs renames Ada.Directories;
   package E renames Model_Runner.Errors;
   package F renames Model_Runner.Framework;
   package S renames F.Stores;
   package R renames F.Records;
   package Nt renames F.Intent;
   package Tk renames F.Tasks;
   package Tp renames F.Templates;
   package Cf renames F.Configurations;
   package Bs renames F.Bootstrap;
   package Wk renames F.Work;
   use type Nt.Entity;
   LF : constant Character := ASCII.LF;
   Catalog : aliased Model_Runner.Localization.Catalog;
   Catalog_Open : Boolean := False;

   procedure Put (Path, Value : String) is
      File : Ada.Text_IO.File_Type;
   begin
      Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Path);
      Ada.Text_IO.Put (File, Value);
      Ada.Text_IO.Close (File);
   exception
      when others =>
         if Ada.Text_IO.Is_Open (File) then
            Ada.Text_IO.Close (File);
         end if;
         raise;
   end Put;

   function Read (Path : String) return String is
      File : Ada.Text_IO.File_Type;
      Value : Unbounded_String;
   begin
      Ada.Text_IO.Open (File, Ada.Text_IO.In_File, Path);
      while not Ada.Text_IO.End_Of_File (File) loop
         Append (Value, Ada.Text_IO.Get_Line (File) & LF);
      end loop;
      Ada.Text_IO.Close (File);
      return To_String (Value);
   exception
      when others =>
         if Ada.Text_IO.Is_Open (File) then
            Ada.Text_IO.Close (File);
         end if;
         raise;
   end Read;

   procedure Remove (Path : String) is
      Search : Dirs.Search_Type;
      Found : Dirs.Directory_Entry_Type;
      Children : F.Name_Lists.Vector;
   begin
      if Hostkit.Fs.Is_Link (Path) then
         Assert (Hostkit.Fs.Delete_Link (Path), "remove owned fixture link");
      elsif not Dirs.Exists (Path) then
         return;
      elsif Dirs."/=" (Dirs.Kind (Path), Dirs.Directory) then
         Dirs.Delete_File (Path);
      else
         Dirs.Start_Search (Search, Path, "");
         while Dirs.More_Entries (Search) loop
            Dirs.Get_Next_Entry (Search, Found);
            if Dirs.Simple_Name (Found) not in "." | ".." then
               Children.Append (Dirs.Simple_Name (Found));
            end if;
         end loop;
         Dirs.End_Search (Search);
         for Child of Children loop
            Remove (Path & "/" & Child);
         end loop;
         Dirs.Delete_Directory (Path);
      end if;
   end Remove;

   function Fresh (Leaf : String) return String is
      Path : constant String := Dirs.Full_Name ("obj/coverage-contracts/" & Leaf);
   begin
      Remove (Path);
      Dirs.Create_Path (Path);
      return Path;
   end Fresh;

   procedure Must (Status : E.Error_Info; Context : String) is
   begin
      Assert (E.Is_Ok (Status), Context & ": " & E.Error_Code'Image (Status.Code)
              & " " & E.Text_Of (Status, "detail"));
   end Must;

   procedure Initialize (Store : in out S.Store; Root, Policy : String) is
      Template : Tp.Template;
      Registry : Tp.Registry;
      Composed : Tp.Composition;
      Given : Cf.Value_Maps.Map;
      Planned : Cf.Plan;
      Done : Cf.Outcome;
      Status : E.Error_Info;
   begin
      Version.Init.Init (Root);
      Tp.Parse
        ("template = coverage" & LF & "name = Coverage contract" & LF
         & "description = Owned independent acceptance fixture" & LF & "version = 1" & LF
         & "task_kind implementation = component, requirements?, notes?" & LF
         & "task_kind analysis = notes?" & LF & Policy,
         "coverage.template", Template, Status);
      Must (Status, "parse coverage fixture");
      Tp.Add (Registry, Template);
      Tp.Compose (Registry, "coverage", Composed, Status);
      Must (Status, "compose coverage fixture");
      Cf.Prepare (Composed, Root, Given, Planned, Status);
      Must (Status, "plan coverage fixture");
      Cf.Initialize (Store, Root, Planned, Done, Status);
      Must (Status, "initialize coverage fixture");
   end Initialize;

   type Reply_Agent is new Wk.Agent_Runner with record
      Answer : Unbounded_String;
      File_Name : Unbounded_String;
      Contents : Unbounded_String;
   end record;
   overriding procedure Run
     (Self : Reply_Agent; Prompt_Path, Project : String;
      Answer : out Unbounded_String; Status : out E.Error_Info);
   overriding procedure Run
     (Self : Reply_Agent; Prompt_Path, Project : String;
      Answer : out Unbounded_String; Status : out E.Error_Info)
   is
      pragma Unreferenced (Prompt_Path);
   begin
      if Length (Self.File_Name) > 0 then
         Put (Project & "/" & To_String (Self.File_Name), To_String (Self.Contents));
      end if;
      Answer := Self.Answer;
      Status := E.Success;
   end Run;

   function Command
     (Root, Line : String; Reply : String := "status: done" & LF & "summary: checked";
      File_Name : String := ""; Contents : String := "") return String
   is
      Before : constant String := Dirs.Current_Directory;
      File : Ada.Text_IO.File_Type;
      Path : constant String := Root & ".output";
      Screen : Model_Runner.Presentation.Console;
      Agent : constant Reply_Agent :=
        (Answer => To_Unbounded_String (Reply), File_Name => To_Unbounded_String (File_Name),
         Contents => To_Unbounded_String (Contents));
   begin
      if not Catalog_Open then
         Model_Runner.Localization.Open (Catalog, Model_Runner.Platform.Catalog_Path, "en");
         Catalog_Open := True;
      end if;
      Model_Runner.Presentation.Open
        (Screen, Catalog'Unchecked_Access, Model_Runner.CLI.Options.Color_Never,
         (Input_Is_Terminal => False, Output_Is_Terminal => False,
          Error_Is_Terminal => False, Colour_Suppressed => True), Model_Runner.CLI.Options.Normal);
      Dirs.Set_Directory (Root);
      Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Path);
      Ada.Text_IO.Set_Output (File);
      Ada.Text_IO.Set_Error (File);
      Model_Runner.CLI.Project_Commands.Run (Line, Screen, Agent);
      Ada.Text_IO.Set_Output (Ada.Text_IO.Standard_Output);
      Ada.Text_IO.Set_Error (Ada.Text_IO.Standard_Error);
      Ada.Text_IO.Close (File);
      Dirs.Set_Directory (Before);
      return Read (Path);
   exception
      when others =>
         Ada.Text_IO.Set_Output (Ada.Text_IO.Standard_Output);
         Ada.Text_IO.Set_Error (Ada.Text_IO.Standard_Error);
         if Ada.Text_IO.Is_Open (File) then
            Ada.Text_IO.Close (File);
         end if;
         Dirs.Set_Directory (Before);
         raise;
   end Command;

   procedure Says (Text, Expected : String) is
   begin
      Assert (Ada.Strings.Fixed.Index (Text, Expected) > 0, "missing " & Expected & LF & Text);
      Assert (Ada.Strings.Fixed.Index (Text, "MR-INTERNAL-") = 0, "unexpected internal diagnostic: " & Text);
   end Says;

   procedure Issue (Root, Line : String; Refused : Boolean := False; Expected : String := "") is
      Text : constant String := Command (Root, Line);
   begin
      Assert ((Ada.Strings.Fixed.Index (Text, "MR-") > 0) = Refused, "wrong command outcome: " & Line & LF & Text);
      if Expected /= "" then
         Says (Text, Expected);
      end if;
   end Issue;

   procedure Work_Readiness_Advice (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;
   procedure Document_Revisions (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;
   procedure Rulings_And_Derivations (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;
   procedure Workspace_Command_Recovery (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;
   procedure Metadata_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;
   procedure Qwen4_Snapshot_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;
   procedure Terminal_Decisions (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;
   procedure Template_Value_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;
   procedure Requirement_Check_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;
   procedure External_Accounting_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;
   procedure Device_Refusal_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;
   procedure Capture_Provenance_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;
   procedure Replacement_Integration_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;
   procedure Narrow_Snapshot_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;
   procedure Write_Refusal_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;
   procedure Media_Metadata_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;
   procedure Memory_And_Tool_Contracts (T : in out AUnit.Test_Cases.Test_Case'Class) is separate;

   overriding function Name (T : Case_Type) return AUnit.Message_String is
      pragma Unreferenced (T);
   begin
      return AUnit.Format ("coverage contracts");
   end Name;

   overriding procedure Register_Tests (T : in out Case_Type) is
      use AUnit.Test_Cases.Registration;
   begin
      Register_Routine
        (T, Work_Readiness_Advice'Access, "work readiness advice preserves task state and authority");
      Register_Routine (T, Metadata_Contracts'Access, "metadata contracts reject stated wrong types and ranges");
      Register_Routine
        (T, Qwen4_Snapshot_Contracts'Access, "Qwen4 snapshots preserve boundaries and reject malformed state");
      Register_Routine (T, Terminal_Decisions'Access, "terminal decisions preserve explicit approval and serving work");
      Register_Routine
        (T, Template_Value_Contracts'Access, "template values preserve types across serialization and methods");
      Register_Routine
        (T, Requirement_Check_Contracts'Access, "requirement checks preserve evidence and instruction authority");
      Register_Routine
        (T, External_Accounting_Contracts'Access, "external accounting refuses unknown usage and preserves failures");
      Register_Routine
        (T, Device_Refusal_Contracts'Access, "device refusals preserve structured errors and borrowed buffers");
      Register_Routine
        (T, Capture_Provenance_Contracts'Access, "capture provenance binds artifacts and preserves reporting opt-in");
      Register_Routine
        (T, Replacement_Integration_Contracts'Access, "replacement integration preserves checks and recovery bytes");
      Register_Routine
        (T, Narrow_Snapshot_Contracts'Access, "narrow snapshots preserve exact normal and subnormal rows");
      Register_Routine
        (T, Write_Refusal_Contracts'Access, "write refusals restore registered bytes and preserve independent checks");
      Register_Routine
        (T, Media_Metadata_Contracts'Access, "media metadata and missing weights fail closed across encoder reuse");
      Register_Routine
        (T, Memory_And_Tool_Contracts'Access, "memory bounds and nested tool schemas preserve typed values");
      Register_Routine (T, Document_Revisions'Access, "document revisions preserve provenance and authored decisions");
      Register_Routine
        (T, Rulings_And_Derivations'Access, "rulings and derivations preserve authority and serving work");
      Register_Routine
        (T, Workspace_Command_Recovery'Access, "workspace commands preserve developer changes through conflicts");
   end Register_Tests;
end Tests.Coverage_Cases;
