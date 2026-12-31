with Ada.Command_Line;
with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Exceptions;
with Ada.Numerics.Long_Elementary_Functions;
with Ada.Streams.Stream_IO;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded;
with Ada.Text_IO;
with GNAT.OS_Lib;
with Hostkit.Fs;
with Hostkit.Process;

procedure Check_Minicpmv is
   use Ada.Command_Line, Ada.Text_IO, Ada.Numerics.Long_Elementary_Functions;
   use Ada.Strings.Fixed;
   function Env (Name, Default : String) return String renames Ada.Environment_Variables.Value;
   function U (S : String) return Ada.Strings.Unbounded.Unbounded_String
     renames Ada.Strings.Unbounded.To_Unbounded_String;
   function Trimmed (S : String) return String is (Trim (S, Ada.Strings.Both));
   Home : constant String := Env ("HOME", ".");
   Projector : constant String := Env ("MMPROJ", Home & "/models/minicpmv-2.6-mmproj-f16.gguf");
   Model : constant String := Env ("TEXT", Home & "/models/minicpmv-2.6-text-Q2_K.gguf");
   Debug : constant String := Env ("LLAMACPP", Home & "/llama.cpp") & "/build/bin/llama-mtmd-debug";
   See : constant String := Env ("SEE", "tests/bin/tests");
   Threads : constant String := Env ("THREADS", "8");
   Width : constant := 3584;
   type Sample is array (1 .. 6) of Long_Float;
   type Samples is array (1 .. 64) of Sample;
   type Reference is record
      Data : Samples;
      First, Last, Count : Natural := 0;
   end record;

   procedure Make_Ppm (Path : String; Size : Positive; Rainbow : Boolean) is
      use Ada.Streams;
      package IO renames Ada.Streams.Stream_IO;
      File : IO.File_Type;
      Header : constant String := "P6" & Size'Image & Size'Image & " 255 ";
      Line : Stream_Element_Array (1 .. Stream_Element_Offset (3 * Size)) := [others => 255];
      C : constant Long_Float := Long_Float (Size) / 2.0;
      function Byte (V : Long_Float) return Stream_Element is
        (Stream_Element (Long_Float'Unbiased_Rounding (127.5 * (V + 1.0))));
      function Pixel (X, Y : Long_Float) return Stream_Element_Array is
         H : Long_Float := (if X = 0.0 and Y = 0.0 then 0.0 else Arctan (Y, X) / (2.0 * Ada.Numerics.Pi));
         S : constant Long_Float := Sqrt (X * X + Y * Y) / Sqrt (2.0 * C * C);
         P, Q, T : Stream_Element;
      begin
         H := 6.0 * (if H < 0.0 then H + 1.0 else H);
         P := Byte (1.0 - S);
         Q := Byte (1.0 - S * (H - Long_Float'Floor (H)));
         T := Byte (1.0 - S * (1.0 - (H - Long_Float'Floor (H))));
         case Integer (Long_Float'Floor (H)) mod 6 is
            when 0 => return [255, T, P];
            when 1 => return [Q, 255, P];
            when 2 => return [P, 255, T];
            when 3 => return [P, Q, 255];
            when 4 => return [T, P, 255];
            when others => return [255, P, Q];
         end case;
      end Pixel;
   begin
      IO.Create (File, IO.Out_File, Path);
      String'Write (IO.Stream (File), Header);
      for Y in 0 .. Size - 1 loop
         if Rainbow then
            for X in 0 .. Size - 1 loop
               declare
                  I : constant Stream_Element_Offset := 3 * Stream_Element_Offset (X);
               begin
                  Line (I + 1 .. I + 3) := Pixel (Long_Float (X) - C, Long_Float (Y) - C);
               end;
            end loop;
         end if;
         IO.Write (File, Line);
      end loop;
      IO.Close (File);
   end Make_Ppm;

   function Read_Reference (Path : String) return Reference is
      File : File_Type;
      R : Reference;
      Gap, Active : Boolean := False;
      procedure Parse (Line : String) is
         Start : Positive := 2;
         N : Natural := 0;
         Row : Sample;
      begin
         if Index (Line, "resampler.proj.weight") /= 0 then
            declare
               A : constant Natural := Index (Line, "{");
               B : constant Natural := Index (Line, ",", From => A + 1);
               C : constant Natural := Index (Line, ",", From => B + 1);
            begin
               if A = 0 or else Positive'Value (Line (A + 1 .. B - 1)) /= Width then
                  raise Data_Error with "unexpected resampler width";
               end if;
               R.Count := Positive'Value (Line (B + 1 .. C - 1));
               R.First := 0;
               R.Last := 0;
               Gap := False;
               Active := True;
            end;
         elsif Active and then Index (Line, "sum =") = 1 then
            Active := False;
         elsif Active and then Line in "..." | "...," then
            Gap := True;
         elsif Active and then Index (Line, "[") = 1 and then Index (Line, "]") > 0 then
            for I in 2 .. Index (Line, "]") loop
               if Line (I) in ',' | ']' then
                  declare
                     Token : constant String := Trimmed (Line (Start .. I - 1));
                  begin
                     if Token /= "..." and Token /= "" then
                        N := N + 1;
                        Row (N) := Long_Float'Value (Token);
                     end if;
                     Start := I + 1;
                  end;
               end if;
            end loop;
            if N /= 6 or R.First + R.Last >= R.Count then
               raise Data_Error with "invalid resampler samples";
            end if;
            if Gap then
               R.Last := R.Last + 1;
            else
               R.First := R.First + 1;
            end if;
            R.Data (R.First + R.Last) := Row;
         end if;
      end Parse;
   begin
      Open (File, In_File, Path);
      while not End_Of_File (File) loop
         Parse (Trimmed (Get_Line (File)));
      end loop;
      Close (File);
      return R;
   end Read_Reference;

   function Compare (Path : String; R : Reference) return Boolean is
      File : File_Type;
      Dot, A, B, Err, Cosine : Long_Float := 0.0;
      N : Natural := 0;
   begin
      Open (File, In_File, Path);
      for I in 1 .. R.Count loop
         declare
            K : constant Integer := (if I <= R.First then I
                                     elsif I > R.Count - R.Last then R.First + R.Last + I - R.Count
                                     else 0);
         begin
            for J in 1 .. Width loop
               declare
                  V : constant Long_Float := Long_Float'Value (Get_Line (File));
               begin
                  if K > 0 and (J <= 3 or J > Width - 3) then
                     declare
                        W : constant Long_Float := R.Data (K) (if J <= 3 then J else J - Width + 6);
                     begin
                        Dot := Dot + V * W;
                        A := A + V * V;
                        B := B + W * W;
                        Err := Err + abs (V - W);
                        N := N + 1;
                     end;
                  end if;
               end;
            end loop;
         end;
      end loop;
      if not End_Of_File (File) then
         raise Data_Error with "extra encoder values";
      end if;
      Close (File);
      if A > 0.0 and B > 0.0 then
         Cosine := Dot / (Sqrt (A) * Sqrt (B));
      end if;
      Put_Line ("samples" & N'Image & " cosine" & Cosine'Image & " mean absolute error"
                & Long_Float'Image (Err / Long_Float (N)));
      return Cosine >= 0.999;
   end Compare;

   procedure Run (Program : String; Args : Hostkit.String_Vectors.Vector; Output : String) is
      Result : constant Hostkit.Process.Process_Outcome :=
        Hostkit.Process.Run_Captured (Program, Args, Stdout_Path => Output);
   begin
      if not Result.Started or Result.Exit_Status /= 0 then
         raise Program_Error with Program & " failed" & Result.Exit_Status'Image;
      end if;
   end Run;

   procedure Check (Dir : String) is
      Image : constant String := Dir & "/image.ppm";
      Rows : constant String := Dir & "/encoder.rows";
      Log : constant String := Dir & "/reference.txt";
      R : Reference;

      procedure Test is
         File : File_Type;
      begin
         Create (File, Out_File, Log);
         Put_Line (File, "resampler.proj.weight = {3584, 4, 1, 1}");
         Put_Line (File, "[9,9,9,...,9,9,9]");
         Put_Line (File, "resampler.proj.weight = {3584, 4, 1, 1}");
         Put_Line (File, "[1,2,3,...,3582,3583,3584],");
         Put_Line (File, "...,");
         Put_Line (File, "[-1,-2,-3,...,-3582,-3583,-3584]");
         Put_Line (File, "sum = 0");
         Close (File);
         R := Read_Reference (Log);
         pragma Assert (R.First = 1 and R.Last = 1 and R.Count = 4);
         for Sign in -1 .. 1 loop
            Create (File, Out_File, Rows);
            for I in 1 .. 4 loop
               for J in 1 .. Width loop
                  Put_Line (File, Integer'Image (Sign * (if I = 4 then -J else J)));
               end loop;
            end loop;
            Close (File);
            pragma Assert (Compare (Rows, R) = (Sign = 1));
         end loop;
         Make_Ppm (Image, 448, True);
         pragma Assert (Long_Long_Integer (Ada.Directories.Size (Image)) = 448 * 448 * 3 + 15);
         Put_Line ("MiniCPM-V self-test passed");
      end Test;

      procedure Encode (Size : Positive; Pattern : String) is
      begin
         Put_Line (Pattern & Size'Image);
         if Argument_Count = 0 then
            Run (Debug, [U ("-m"), U (Model), U ("--mmproj"), U (Projector), U ("-n"),
                         U (Trimmed (Size'Image)), U ("--image"), U (Pattern), U ("-p"), U ("encode"),
                         U ("--threads"), U (Threads)], Log);
            R := Read_Reference (Log);
            if R.First + R.Last = 0 then
               Put_Line ("Skipped comparison, no reference rows printed");
               return;
            end if;
         end if;
         Make_Ppm (Image, Size, Pattern = "rainbow");
         Run (See, [U ("see"), U ("--mmproj"), U (Projector), U ("--image"), U (Image),
                    U ("--threads"), U (Threads), U ("--dump"), U (Rows)], Dir & "/encoder.log");
         if Argument_Count = 0 then
            if not Compare (Rows, R) then
               Put_Line ("MISMATCH");
               Set_Exit_Status (Failure);
            end if;
         else
            declare
               File : File_Type;
               N : Natural := 0;
            begin
               Open (File, In_File, Rows);
               while not End_Of_File (File) loop
                  declare
                     Value : constant Long_Float := Long_Float'Value (Get_Line (File));
                  begin
                     if not Value'Valid then
                        raise Data_Error;
                     end if;
                  end;
                  N := N + 1;
               end loop;
               Close (File);
               pragma Assert (N = Width * 64);
               Put_Line ("Encoder only, values" & N'Image);
            end;
         end if;
      end Encode;
   begin
      if Argument_Count = 1 and then Argument (1) = "--self-test" then
         Test;
      else
         Encode (448, "white");
         Encode (224, "white");
         Encode (448, "rainbow");
      end if;
   end Check;

   function Available (Name : String) return Boolean is
      use type GNAT.OS_Lib.String_Access;
      P : GNAT.OS_Lib.String_Access := GNAT.OS_Lib.Locate_Exec_On_Path (Name);
      Found : constant Boolean := P /= null;
   begin
      GNAT.OS_Lib.Free (P);
      return Found;
   end Available;
begin
   if Argument_Count > 1 or else (Argument_Count = 1 and then Argument (1) not in "--self-test" | "--encoder-only") then
      raise Constraint_Error with "usage: check_minicpmv [--self-test | --encoder-only]";
   elsif Argument_Count = 0 then
      if not Available (See) then
         Put_Line ("Skipped, missing " & See);
         return;
      elsif not Available (Debug) then
         Put_Line ("Skipped, missing " & Debug);
         return;
      elsif not Ada.Directories.Exists (Projector) or not Ada.Directories.Exists (Model) then
         Put_Line ("Skipped, missing MiniCPM-V model pair");
         return;
      end if;
   end if;
   declare
      Dir : constant String := Hostkit.Fs.Create_Temporary_Directory ("minicpmv");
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
end Check_Minicpmv;
