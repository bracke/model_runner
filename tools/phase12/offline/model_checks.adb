with Ada.Characters.Handling;
with Ada.Command_Line;
with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded;
with Ada.Text_IO; use Ada.Text_IO;
with GNAT.OS_Lib;
with GNAT.Regpat; use GNAT.Regpat;

procedure Model_Checks is
   package D renames Ada.Directories;
   package Env renames Ada.Environment_Variables;
   package OS renames GNAT.OS_Lib;
   package US renames Ada.Strings.Unbounded;
   subtype Text is US.Unbounded_String;
   function U (S : String) return Text renames US.To_Unbounded_String;
   function Str (S : Text) return String renames US.To_String;
   type Args is array (Positive range <>) of Text;
   type Test_Kind is (Reference, Capital, Alignment);
   function Img (N : Integer) return String is (Ada.Strings.Fixed.Trim (N'Image, Ada.Strings.Both));
   function Model (Name : String) return Text is (U (Ada.Command_Line.Argument (1) & "/" & Name & ".gguf"));
   function Dup2 (Old, New_FD : Integer) return Integer with Import, Convention => C, External_Name => "dup2";
   function Dup (FD : Integer) return Integer with Import, Convention => C, External_Name => "dup";

   procedure Require (OK : Boolean; Reason : String) is
   begin
      if not OK then
         raise Program_Error with Reason;
      end if;
   end Require;

   procedure Intervals (File : File_Type) is
      Pattern : constant Pattern_Matcher := Compile
        ("^  \[([0-9]+):([0-9]+):([0-9]+)\.([0-9]{3}) --> ([0-9]+):([0-9]+):([0-9]+)\.([0-9]{3})\](.+)$");
      Previous, Count : Natural := 0;
      Words : Text;
   begin
      while not End_Of_File (File) loop
         declare
            S : constant String := Get_Line (File);
            Groups : Match_Array (0 .. 9);
            function Part (N : Natural) return String is (S (Groups (N).First .. Groups (N).Last));
            function Num (N : Natural) return Natural is (Natural'Value (Part (N)));
            function Time (N : Positive) return Natural is
              (((Num (N) * 60 + Num (N + 1)) * 60 + Num (N + 2)) * 1000 + Num (N + 3));
         begin
            if Ada.Strings.Fixed.Index (S, "  [") = 1 then
               Match (Pattern, S, Groups);
               Require (Groups (0) /= No_Match, "malformed timestamp " & S);
               Require (Previous <= Time (1) and then Time (1) <= Time (5) and then Time (5) <= 11_100,
                        "invalid timestamp " & S);
               Previous := Time (5);
               Count := Count + 1;
               US.Append (Words, " " & Ada.Characters.Handling.To_Lower
                          (Ada.Strings.Fixed.Trim (Part (9), Ada.Strings.Both)));
            end if;
         end;
      end loop;
      Require (Count >= 15 and US.Index (Words, "fellow americans") > 0, "missing word alignment");
   end Intervals;

   procedure Run (Name : String; Params : Args; Kind : Test_Kind; Timeout : Positive := 300) is
      Dir : constant String := "/tmp/counters-" & Name & "-" & Img (OS.Pid_To_Integer (OS.Current_Process_Id));
      List : OS.Argument_List (1 .. Params'Length + 1);
      Error : OS.File_Descriptor;
      Saved : constant Integer := Dup (2);
      OK : Boolean;
      Code : Integer;
      F : File_Type;
      Found : Boolean := False;
   begin
      D.Create_Directory (Dir, "mode=700");
      Env.Set ("GCOV_PREFIX", Dir);
      List (1) := new String'(Img (Timeout));
      for I in Params'Range loop
         List (I + 1) := new String'(Str (Params (I)));
      end loop;
      Error := OS.Create_File (Dir & "/stderr", OS.Binary);
      Require (Saved >= 0 and then Dup2 (Integer (Error), 2) = 2, "cannot capture stderr");
      OS.Close (Error);
      OS.Spawn ("/usr/bin/timeout", List, Dir & "/stdout", OK, Code, False);
      Require (Dup2 (Saved, 2) = 2, "cannot restore stderr");
      OS.Close (OS.File_Descriptor (Saved));
      for Item of List loop
         OS.Free (Item);
      end loop;
      Require (OK and Code = 0, Name & " failed with exit " & Img (Code) & " in " & Dir);
      Open (F, In_File, Dir & (if Kind = Reference then "/stderr" else "/stdout"));
      case Kind is
         when Reference =>
            while not End_Of_File (F) loop
               Found := Ada.Strings.Fixed.Index (Get_Line (F), "external-model: ok,") = 1;
               exit when Found;
            end loop;
            Require (Found, Name & " skipped or missing result");
         when Capital =>
            while not End_Of_File (F) loop
               declare
                  Line : constant String := Get_Line (F);
               begin
                  if not Match ("^\s*$", Line) then
                     Found := Match ("^\s*Paris([^A-Za-z0-9_]|$)", Line);
                     exit;
                  end if;
               end;
            end loop;
            Require (Found, "unexpected completion");
         when Alignment =>
            Intervals (F);
      end case;
      Close (F);
      Create (F, Out_File, Dir & "/passed");
      Close (F);
      Put_Line (Name & " passed");
   end Run;

   procedure Compare (Name, Fixture : String; Timeout : Positive := 300) is
   begin
      Run ((if Fixture = "gemma4-e4b-ple" then "gemma4-e4b" else Fixture),
           [U ("bin/tests"), U ("external-model"), U ("--model"), Model (Name), U ("--expect"),
            U ("fixtures/" & Fixture & ".expect"), U ("--threads"), U ("2")], Reference, Timeout);
   end Compare;
   Null_Input : OS.File_Descriptor;
begin
   Require (Ada.Command_Line.Argument_Count = 1 and then Env.Value ("PHASE12_SOURCE", "") /= ""
            and then Ada.Strings.Fixed.Index (D.Current_Directory, "/tmp/") = 1,
            "run in staged tests under tools/phase12-run with a local model directory");
   Null_Input := OS.Open_Read ("/dev/null", OS.Binary);
   Require (Dup2 (Integer (Null_Input), 0) = 0, "cannot redirect input");
   OS.Close (Null_Input);
   Compare ("all-MiniLM-L6-v2.Q8_0", "all-minilm-l6-v2");
   Compare ("all-MiniLM-L6-v2.f16", "all-minilm-embedding");
   Compare ("jina-v2-base-en.f16", "jina-v2-embedding");
   Compare ("jina-v2-base-code.f16", "jina-v2-code-embedding");
   Compare ("nomic-embed-text-v1.5.f16", "nomic-embed-embedding");
   Compare ("tinyllama-1.1b-chat-q4_k_m", "tinyllama-q4_k");
   Compare ("tinyllama-1.1b-chat-q8_0", "tinyllama-q8_0");
   Compare ("gemma-4-E4B_q4_0-it", "gemma4-e4b-ple", 2400);
   Run ("gemma4-mixture", [U ("../bin/model_runner"), U ("run"), Model ("gemma-4-26B_q4_0-it"),
        U ("--backend"), U ("cpu"), U ("--threads"), U ("3"), U ("--raw"), U ("--prompt"),
        U ("The capital of France is"), U ("--max-tokens"), U ("2"), U ("--temperature"), U ("0"),
        U ("--batch-size"), U ("32"), U ("--context-size"), U ("128"), U ("--seed"), U ("1"),
        U ("--repack"), U ("none"), U ("--arith"), U ("f32")], Capital, 1800);
   Run ("speech-alignment", [U ("../bin/model_runner"), U ("transcribe"), U ("fixtures/speech/jfk.wav"),
        U ("--speech-model"), Model ("whisper/whisper-tiny-f16"), U ("--speech-word-timestamps"),
        U ("--speech-language"), U ("en"), U ("--backend"), U ("cpu"), U ("--threads"), U ("2")], Alignment);
end Model_Checks;
