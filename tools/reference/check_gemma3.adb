with Ada.Command_Line;
with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Exceptions;
with Ada.Strings.Unbounded;
with Ada.Text_IO;
with Hostkit.Fs;
with Hostkit.Process;

procedure Check_Gemma3 is
   use Ada.Command_Line, Ada.Strings.Unbounded, Ada.Text_IO;
   function U (S : String) return Unbounded_String renames To_Unbounded_String;
   function Env (Name, Default : String) return String renames Ada.Environment_Variables.Value;
   Model : constant String := Env ("TEXT", Env ("HOME", ".") & "/models/gemma-3-4b-it-Q4_K_M.gguf");
   Tests : constant String := Env ("SEE", "tests/bin/tests");
   LF : constant Character := ASCII.LF;
   Frame : constant String := LF & LF & "<start_of_image>" & To_String (256 * "<image_soft_token>")
     & "<end_of_image>" & LF & LF;

   function Capture (Dir, Program : String; Args : Hostkit.String_Vectors.Vector) return String is
      Path : constant String := Dir & "/output";
      Result : constant Hostkit.Process.Process_Outcome :=
        Hostkit.Process.Run_Captured (Program, Args, Stdout_Path => Path);
      F : File_Type;
   begin
      if not Result.Started or Result.Exit_Status /= 0 then
         raise Program_Error with Program & " failed" & Result.Exit_Status'Image;
      end if;
      Open (F, In_File, Path);
      return Line : constant String := Get_Line (F) do
         if not End_Of_File (F) then
            raise Data_Error with "unexpected extra output from " & Program;
         end if;
         Close (F);
      end return;
   end Capture;

   --  Gemma3ImageProcessor defaults. Use exact integer thresholds for the
   --  reference, including half-up rounding and the minimum crop extent.
   function Reference_Crops (Long, Short : Positive) return Natural is
      L : constant Long_Long_Integer := Long_Long_Integer (Long);
      S : constant Long_Long_Integer := Long_Long_Integer (Short);
   begin
      if S < 256 or 5 * L < 6 * S or L <= 510 then
         return 0;
      elsif L >= 1024 and 2 * L >= 7 * S then
         return 4;
      elsif L >= 768 and 2 * L >= 5 * S then
         return 3;
      else
         return 2;
      end if;
   end Reference_Crops;

   function Crops (Long, Short : Positive) return Natural is
      Ratio : constant Long_Float := Long_Float (Long) / Long_Float (Short);
      Count : constant Positive := Integer'Max (2, Integer'Min (4, Integer'Min (Long / 256, Integer (Ratio))));
   begin
      return (if Ratio < 1.2 or Short < 256 or (Long - 1) / Count + 1 < 256 then 0 else Count);
   end Crops;

   function Prompt (Count : Natural) return String is
      Text : Unbounded_String := U ("<bos><start_of_turn>user" & LF);
   begin
      if Count = 0 then
         Append (Text, Frame);
      else
         Append (Text, "Here is the original image " & Frame & " and here are some crops to help you see better");
         for I in 1 .. Count loop
            Append (Text, " " & Frame);
         end loop;
      end if;
      return To_String (Text) & "Read every word of text in this picture.<end_of_turn>" & LF
        & "<start_of_turn>model" & LF;
   end Prompt;

   --  Fixed question, template and token IDs from unsloth/gemma-3-4b-it
   --  tokenizer.json. Check the sequence independently of the GGUF vocabulary.
   type Tokens is array (Positive range <>) of Natural;
   function Expected (Count : Natural) return Tokens is
      Prefix : constant Tokens := [2, 2, 105, 2364];
      Suffix : constant Tokens := [6190, 1418, 3658, 529, 1816, 528, 672, 6083, 236761, 106, 107, 105, 4368, 107];
      Tile : constant Tokens := [255999] & Tokens'[1 .. 256 => 262144] & [256000, 108];
      Lead : constant Tokens := [107, 8291, 563, 506, 3303, 2471, 236743, 108];
      Between : constant Tokens := [532, 1590, 659, 1070, 20859, 531, 1601, 611, 1460, 2480, 236743, 108];
      function More (N : Natural) return Tokens is
        (if N = 1 then Tile else Tile & [236743, 108] & More (N - 1));
   begin
      if Count = 0 then
         return Prefix & [109] & Tile & Suffix;
      end if;
      return Prefix & Lead & Tile & Between & More (Count) & Suffix;
   end Expected;

   procedure Verify (Dir : String; Count, Actual_Count : Natural) is
      Ids : constant Tokens := Expected (Count);
      Line : constant String := Capture
        (Dir, Tests, [U ("tokenize"), U ("--model"), U (Model), U ("--prompt"), U (Prompt (Actual_Count)),
                      U ("--special")]);
      Pos : Positive := 2;
   begin
      if Line (1) /= '[' or Count /= Actual_Count then
         raise Data_Error with "invalid output or crop count";
      end if;
      for I in Ids'Range loop
         declare
            Start : constant Positive := Pos;
         begin
            while Pos <= Line'Last and then Line (Pos) not in ',' | ']' loop
               Pos := Pos + 1;
            end loop;
            if Natural'Value (Line (Start .. Pos - 1)) /= Ids (I)
              or else Line (Pos) /= (if I = Ids'Last then ']' else ',')
            then
               raise Data_Error with "token mismatch at" & I'Image;
            end if;
            Pos := Pos + 1;
         end;
      end loop;
      if Pos /= Line'Last + 1 then
         raise Data_Error with "trailing tokens";
      end if;
      Put_Line ("tiles" & Integer'Image (Count + 1) & " matching tokens" & Ids'Length'Image);
   end Verify;

   procedure Check (Dir : String) is
   begin
      if Argument_Count = 1 and then Argument (1) = "--self-test" then
         for Short in 250 .. 520 loop
            for Long in Short .. 2048 loop
               pragma Assert (Crops (Long, Short) = Reference_Crops (Long, Short));
            end loop;
         end loop;
         for I in 0 .. 4 loop
            if I /= 1 then
               Verify (Dir, I, I);
            end if;
         end loop;
         return;
      end if;
      for I in 1 .. Argument_Count loop
         declare
            Path : constant String := Ada.Directories.Full_Name (Argument (I));
            Shape : constant String := Capture (Dir, "identify", [U ("-ping"), U ("-format"), U ("%w %h"), U (Path)]);
            W, H : Positive;
            package Numbers is new Integer_IO (Integer);
            Last : Positive;
         begin
            Numbers.Get (Shape, W, Last);
            Numbers.Get (Shape (Last + 1 .. Shape'Last), H, Last);
            if Last /= Shape'Last then
               raise Data_Error with "expected one picture";
            end if;
            Put_Line (Path);
            Verify (Dir, 0, 0);
            Verify (Dir, Reference_Crops (Integer'Max (W, H), Integer'Min (W, H)),
                    Crops (Integer'Max (W, H), Integer'Min (W, H)));
         end;
      end loop;
   end Check;
begin
   if Argument_Count = 0 then
      raise Constraint_Error with "usage: check_gemma3 PICTURE ... | --self-test";
   end if;
   declare
      Dir : constant String := Hostkit.Fs.Create_Temporary_Directory ("gemma3");
   begin
      Check (Dir);
      Ada.Directories.Delete_Tree (Dir);
   exception
      when others =>
         Ada.Directories.Delete_Tree (Dir);
         raise;
   end;
exception
   when E : others =>
      Put_Line (Standard_Error, Ada.Exceptions.Exception_Information (E));
      Set_Exit_Status (Failure);
end Check_Gemma3;
