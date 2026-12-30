with Driver_Support; use Driver_Support;
with Ada.Strings.Fixed;

package body Execution_Policy is
   function Render (Data, Worker, Config, Runners : String; Manual : Boolean) return String is
      Old_Worker : constant String :=
        (if Manual then Manual_Worker else Runners & "/qm_automatic_integration-920b30498304");
      Old_Root : constant String := Config & (if Manual then "/audit-49673e7c6ee9" else "/repair-d47846926b38");
      Root : constant String := Config & "/repair-" & Enrollment (1 .. 12);
      Rows : Strings.Vector := Split (Data, ASCII.LF);
      procedure Replace (Line : in out Text; Before, After : String) is
         Pos : Natural;
         Start : Positive := 1;
      begin
         loop
            exit when Start > US.Length (Line);
            Pos := US.Index (Line, Before, Start);
            exit when Pos = 0;
            US.Replace_Slice (Line, Pos, Pos + Before'Length - 1, After);
            Start := Pos + After'Length;
         end loop;
      end Replace;

      procedure Update (Mode : String; Continued : Boolean) is
         I : Natural := 0;
      begin
         for N in 1 .. Rows.Last_Index loop
            if Ada.Strings.Fixed.Index (Rows.Element (N), " " & Mode & " ") /= 0 then
               Require (I = 0, "ambiguous " & Mode);
               I := N;
            end if;
         end loop;
         Require (I > 0 and then (not Continued or else I < Rows.Last_Index), "missing " & Mode);
         declare
            J : constant Positive := I + Boolean'Pos (Continued);
            Line : Text := U (Rows.Element (I));
         begin
            Replace (Line, Old_Worker & " " & Mode, Worker & " " & Mode);
            Require (US.Index (Line, Worker & " " & Mode) > 0, "unexpected executor");
            Rows.Replace_Element (I, Str (Line));
            Line := U (Rows.Element (J));
            Replace (Line, Old_Root, Root);
            Replace (Line, (if Manual then Manual_Pin else Prior), Enrollment);
            Require (US.Index (Line, Root) > 0 and then (not Continued or else US.Index (Line, Enrollment) > 0),
                     "unexpected execution binding");
            Rows.Replace_Element (J, Str (Line));
         end;
      end Update;
   begin
      if not Manual then
         Update ("--memory-ready", False);
      end if;
      Update ("--execute-approved", True);
      return Join (Rows, Rows.Last_Index, ASCII.LF);
   end Render;
end Execution_Policy;
