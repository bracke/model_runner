with Ada.Command_Line;
with Ada.Numerics.Long_Elementary_Functions;
with Ada.Strings.Fixed;
with Ada.Text_IO;

procedure Check_Vision_Rows is
   use Ada.Command_Line, Ada.Text_IO, Ada.Numerics.Long_Elementary_Functions;
   Ref, Candidate : File_Type;

   function Next (File : File_Type) return String is
   begin
      while not End_Of_File (File) loop
         declare
            S : constant String := Get_Line (File);
         begin
            if S /= "" and then S (1) /= '#' and then Ada.Strings.Fixed.Index (S, "runtime ") /= 1 then
               return S;
            end if;
         end;
      end loop;
      return "";
   end Next;

   function Number (Line : String; Pos : in out Positive) return Long_Float is
      Start : Positive;
   begin
      while Pos <= Line'Last and then Line (Pos) = ' ' loop
         Pos := Pos + 1;
      end loop;
      Start := Pos;
      while Pos <= Line'Last and then Line (Pos) /= ' ' loop
         Pos := Pos + 1;
      end loop;
      return Long_Float'Value (Line (Start .. Pos - 1));
   end Number;

   procedure Check (A, B : String; Width : Positive; Limit : Long_Float) is
      P, Q : Positive := 5;
      Index : constant Long_Float := Number (A, P);
      Norm, Diff : Long_Float := 0.0;
   begin
      if Ada.Strings.Fixed.Index (B, "row ") /= 1 or else Number (B, Q) /= Index then
         raise Data_Error with "wrong sample index";
      end if;
      for K in 1 .. Width loop
         declare
            X : constant Long_Float := Number (A, P);
            Y : constant Long_Float := Number (B, Q);
         begin
            Norm := Norm + X ** 2;
            Diff := Diff + (X - Y) ** 2;
         end;
      end loop;
      if P <= A'Last or Q <= B'Last or Norm <= 0.0 or not Norm'Valid or not Diff'Valid then
         raise Data_Error with "invalid row";
      end if;
      Put_Line ("row" & Integer'Image (Integer (Index)) & " relative L2" & Long_Float'Image (Sqrt (Diff / Norm)));
      if Sqrt (Diff / Norm) > Limit then
         Set_Exit_Status (Failure);
      end if;
   end Check;

   Width, Count : Natural := 0;
   Limit : Long_Float := 0.0;
begin
   if Argument_Count /= 2 then
      raise Constraint_Error with "usage: check_vision_rows REFERENCE.expect CANDIDATE.expect";
   end if;
   Open (Ref, In_File, Argument (1));
   Open (Candidate, In_File, Argument (2));
   loop
      declare
         A : constant String := Next (Ref);
         B : constant String := Next (Candidate);
      begin
         exit when A = "" and B = "";
         if Ada.Strings.Fixed.Index (A, "row ") = 1 then
            Check (A, B, Width, Limit);
            Count := Count + 1;
         elsif A /= B then
            raise Data_Error with "fixture metadata mismatch";
         elsif Ada.Strings.Fixed.Index (A, "width ") = 1 then
            Width := Positive'Value (A (7 .. A'Last));
         elsif Ada.Strings.Fixed.Index (A, "tolerance ") = 1 then
            Limit := Long_Float'Value (A (11 .. A'Last));
         end if;
      end;
   end loop;
   if Count /= 3 or Limit <= 0.0 then
      raise Data_Error with "expected three rows and a tolerance";
   end if;
   Close (Ref);
   Close (Candidate);
end Check_Vision_Rows;
