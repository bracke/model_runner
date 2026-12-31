with Ada.Command_Line; use Ada.Command_Line;
with Ada.Directories;
with Ada.Streams.Stream_IO;
with Ada.Strings.Fixed;
with Ada.Text_IO;
with Ada.Unchecked_Conversion;
with Interfaces.C; use Interfaces;

procedure Record_Image is
   package IO renames Ada.Streams.Stream_IO;
   use type IO.Count;
   use type C.int;
   use type Ada.Directories.File_Size;
   function As_Float is new Ada.Unchecked_Conversion (Unsigned_32, Float);
   function Format (Buffer : out C.char_array; Size : C.size_t; Pattern : C.char_array; Value : C.double)
                    return C.int with Import, Convention => C_Variadic_3, External_Name => "snprintf";

   function Decimal (Value : Long_Float; Pattern : String := "%g") return String is
      Buffer : C.char_array (0 .. 47);
      Count : constant C.int := Format (Buffer, Buffer'Length, C.To_C (Pattern), C.double (Value));
   begin
      if Count not in 1 .. Buffer'Length - 1 then
         raise Constraint_Error with "numeric formatting failed";
      end if;
      return C.To_Ada (Buffer);
   end Decimal;

   function Image (N : Natural) return String is (Ada.Strings.Fixed.Trim (N'Image, Ada.Strings.Both));
   function Get (Key : String; Default : String := "") return String is
      I : Positive := 3;
   begin
      while I <= Argument_Count loop
         if Argument (I) = "--away-second" then
            if Key = Argument (I) then
               return "yes";
            end if;
            I := I + 1;
         else
            if Argument (I) not in "--prompt" | "--size" | "--seed" | "--steps" | "--file" | "--dropped"
              | "--width" | "--cfg" | "--negative" | "--sigmas" | "--init" | "--strength" | "--ref"
              or else I = Argument_Count
            then
               raise Constraint_Error with "invalid option " & Argument (I);
            end if;
            if Argument (I) = Key then
               return Argument (I + 1);
            end if;
            I := I + 2;
         end if;
      end loop;
      if Key in "--prompt" | "--size" | "--file" | "--steps" | "--seed" then
         raise Constraint_Error with "missing " & Key;
      end if;
      return Default;
   end Get;

   function Path (Slot : Natural) return String is (Argument (1) & "/t00000" & Image (Slot) & ".f32");
   function Length (Slot : Natural) return Positive is
      Bytes : constant Ada.Directories.File_Size := Ada.Directories.Size (Path (Slot));
   begin
      if Bytes mod 4 /= 0 then
         raise Constraint_Error with "incomplete float in " & Path (Slot);
      end if;
      return Positive (Bytes / 4);
   end Length;

   Outfile : Ada.Text_IO.File_Type;
   procedure Line (Text : String) is
   begin
      Ada.Text_IO.Put_Line (Outfile, Text);
   end Line;

   procedure Sample (Label : String; Slot, Stride : Natural; Start : Natural := 0; Width : Natural := 0) is
      File : IO.File_Type;
      N : constant Positive := (if Width = 0 then Length (Slot) else Width);
      Bytes : Ada.Streams.Stream_Element_Array (0 .. 3);
      Last : Ada.Streams.Stream_Element_Offset;
      use type Ada.Streams.Stream_Element_Offset;
      Bits : Unsigned_32;
   begin
      IO.Open (File, IO.In_File, Path (Slot));
      Ada.Text_IO.Put (Outfile, Label & " stride " & Image (Stride));
      for I in 0 .. (N - 1) / Stride loop
         IO.Read (File, Bytes, Last, 1 + IO.Count (Start + I * Stride) * 4);
         if Last /= 3 then
            raise IO.End_Error;
         end if;
         Bits := 0;
         for B in reverse Bytes'Range loop
            Bits := Shift_Left (Bits, 8) or Unsigned_32 (Bytes (B));
         end loop;
         Ada.Text_IO.Put (Outfile, " " & Decimal (Long_Float (As_Float (Bits)), "%.7g"));
      end loop;
      Ada.Text_IO.New_Line (Outfile);
      IO.Close (File);
   end Sample;

   procedure Record_Dump is
      Init : constant String := Get ("--init");
      Ref : constant String := Get ("--ref");
      Base : constant Natural := (if Init /= "" then 1 elsif Ref /= "" then 2 else 0);
      Width : constant Positive := Positive'Value (Get ("--width", "4096"));
      Drop : constant Natural := Natural'Value (Get ("--dropped", "14"));
      Rows : constant Positive := Length (Base) / Width - Drop;
      Size : constant String := Get ("--size");
      X : constant Positive := Ada.Strings.Fixed.Index (Size, "x");
      Seed : constant Long_Long_Integer := Long_Long_Integer'Value (Get ("--seed"));
      Cfg : constant Long_Float := Long_Float'Value (Get ("--cfg", "1"));
      Guided : constant Boolean := Cfg /= 1.0;
      Second : constant Boolean := Get ("--away-second") /= "";
      Sigmas : String := Get ("--sigmas");
      Temp : constant String := Argument (2) & ".part";
      procedure Row (I : Natural) is
      begin
         Sample ("row " & Image (I), Base, 2, (Drop + I) * Width, Width);
      end Row;
   begin
      if (Init /= "" and Ref /= "") or Length (Base) mod Width /= 0 then
         raise Constraint_Error with "invalid reference mode or row width";
      end if;
      if Ada.Directories.Exists (Argument (2)) or Ada.Directories.Exists (Temp) then
         raise IO.Use_Error with "choose a fresh output path";
      end if;
      Ada.Text_IO.Create (Outfile, Ada.Text_IO.Out_File, Temp);
      Line ("# mr-reference, stable-diffusion.cpp b13a48219d, on the processor. Recorded by record_image");
      Line ("file " & Get ("--file"));
      Line ("prompt " & Get ("--prompt"));
      Line ("size " & Image (Positive'Value (Size (1 .. X - 1))) & " "
            & Image (Positive'Value (Size (X + 1 .. Size'Last))));
      Line ("seed " & Ada.Strings.Fixed.Trim (Seed'Image, Ada.Strings.Both));
      Line ("steps " & Image (Positive'Value (Get ("--steps"))));
      Line ("rows " & Image (Rows));
      if Sigmas /= "" then
         for Ch of Sigmas loop
            if Ch = ',' then
               Ch := ' ';
            end if;
         end loop;
         Line ("sigmas " & Sigmas);
      end if;
      if Init /= "" then
         Line ("init " & Init);
         Line ("strength " & Decimal (Long_Float'Value (Get ("--strength", "1"))));
         Sample ("encoded", 0, 8);
      elsif Ref /= "" then
         Line ("reference " & Ref);
         Sample ("referenced", 0, 8);
         Line ("referenced-cosine 0.9998");
      end if;
      if Guided then
         Line ("cfg " & Decimal (Cfg));
         Line ("negative " & Get ("--negative"));
      end if;
      Line ("row-tolerance " & (if Ref = "" then "0.08" else "0.12"));
      Line ("velocity-cosine 0.9999");
      Row (0);
      if Rows > 2 then
         Row (Rows / 2);
      end if;
      if Rows > 1 then
         Row (Rows - 1);
      end if;
      for Step in 1 .. 2 loop
         if Guided then
            Sample ("velocity " & Image (Step), Base + 2 * Step + Boolean'Pos (not Second), 32);
            Sample ("away " & Image (Step), Base + 2 * Step + Boolean'Pos (Second), 32);
         else
            Sample ("velocity " & Image (Step), Base + Step, 32);
         end if;
      end loop;
      Ada.Text_IO.Close (Outfile);
      Ada.Directories.Rename (Temp, Argument (2));
   exception
      when others =>
         if Ada.Text_IO.Is_Open (Outfile) then
            Ada.Text_IO.Delete (Outfile);
         end if;
         raise;
   end Record_Dump;
begin
   if Argument_Count < 2 then
      Ada.Text_IO.Put_Line ("usage: record_image RUN OUT --prompt TEXT --size WxH --seed N --steps N --file NAME");
      Set_Exit_Status (Failure);
   else
      Record_Dump;
   end if;
end Record_Image;
