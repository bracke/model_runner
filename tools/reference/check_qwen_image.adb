with Ada.Streams.Stream_IO;
with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Strings.Unbounded;
with Ada.Text_IO;
with Hostkit.Fs;
with Hostkit.Process;

procedure Check_Qwen_Image (Height, Width : Positive) is
   use Ada.Text_IO, Ada.Strings.Unbounded;
   function U (S : String) return Unbounded_String renames To_Unbounded_String;
   function Env (Name, Default : String) return String renames Ada.Environment_Variables.Value;
   Model : constant String := Env ("TEXT", Env ("HOME", ".") & "/models/qwen3.5-0.8b-q8_0.gguf");
   Tests : constant String := Env ("SEE", "tests/bin/tests");
   LF : constant Character := ASCII.LF;
   Count : constant Positive := Height * Width;
   --  Qwen/Qwen3.5-0.8B default template and vocabulary, with thinking disabled.
   Prefix : constant array (1 .. 4) of Natural := [248045, 846, 198, 248053];
   Suffix : constant array (1 .. 21) of Natural :=
     [248054, 3710, 369, 303, 411, 6588, 30, 21134, 303, 799, 11316, 13, 248046, 198,
      248045, 74455, 198, 248068, 271, 248069, 271];
   function Prompt (N : Positive) return String is
     (
     "<|im_start|>user" & LF & "<|vision_start|>" & To_String (N * "<|image_pad|>") & "<|vision_end|>" &
     "What is in this picture? Answer in one sentence.<|im_end|>" & LF &
     "<|im_start|>assistant" & LF & "<think>" & LF & LF & "</think>" & LF & LF);
   Dir : constant String := Hostkit.Fs.Create_Temporary_Directory ("qwen35");
   Path : constant String := Dir & "/prompt";

   procedure Check_Tokens (N : Positive) is
      package IO renames Ada.Streams.Stream_IO;
      Input : IO.File_Type;
      Outcome : Hostkit.Process.Process_Outcome;
      F : File_Type;
      package Numbers is new Integer_IO (Integer);
      procedure Require (Expected : Natural; Separator : Character := ',') is
         Token : Natural;
         Ch : Character;
      begin
         Numbers.Get (F, Token);
         Get (F, Ch);
         if Token /= Expected or Ch /= Separator then
            raise Data_Error with "wrong prompt token" & Token'Image;
         end if;
      end Require;
      Ch : Character;
   begin
      IO.Create (Input, IO.Out_File, Dir & "/input");
      String'Write (IO.Stream (Input), Prompt (N));
      IO.Close (Input);
      Outcome := Hostkit.Process.Run_Captured
        (Tests, [U ("tokenize"), U ("--model"), U (Model), U ("--prompt-file"), U (Dir & "/input")],
         Stdout_Path => Path);
      if not Outcome.Started or Outcome.Exit_Status /= 0 then
         raise Program_Error with "tokenizer failed";
      end if;
      Open (F, In_File, Path);
      Get (F, Ch);
      if Ch /= '[' then
         raise Data_Error;
      end if;
      for Id of Prefix loop
         Require (Id);
      end loop;
      for I in 1 .. N loop
         Require (248056);
      end loop;
      for I in Suffix'Range loop
         Require (Suffix (I), (if I = Suffix'Last then ']' else ','));
      end loop;
      if not End_Of_File (F) then
         raise Data_Error;
      end if;
      Close (F);
   end Check_Tokens;

   --  Build the reference mesh in temporal, height, width order. Check
   --  its flattened indices against the prompt's consecutive image pads.
   First : constant Natural := Prefix'Length;
   Index, Max_Pos : Natural := 0;
begin
   Check_Tokens (1);
   Check_Tokens (Count);
   for Y in 0 .. Height - 1 loop
      for X in 0 .. Width - 1 loop
         pragma Assert (Y = Index / Width and X = Index mod Width);
         Max_Pos := Integer'Max (Max_Pos, First + Integer'Max (Y, X));
         Index := Index + 1;
      end loop;
   end loop;
   pragma Assert (Index = Count and Max_Pos + 1 = First + Integer'Max (Height, Width));
   Put_Line ("prompt tokens" & Integer'Image (First + Count + Suffix'Length)
             & " image pads" & Count'Image & " text resumes at" & Integer'Image (Max_Pos + 1)
             & " rope delta" & Integer'Image (Max_Pos + 1 - First - Count));
   Ada.Directories.Delete_Tree (Dir);
exception
   when others =>
      Ada.Directories.Delete_Tree (Dir);
      raise;
end Check_Qwen_Image;
