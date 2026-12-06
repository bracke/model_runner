with Ada.Strings.Fixed;

package body Measurement_Publications is

   function Device_Table_Consistent (Table, Ledger : String) return Boolean is
      Heading : constant String := "### The device backend";
      Groups : Natural := 0;
      Figures : Natural := 0;
      Found : Boolean := False;
      Inside : Boolean := False;
      Good : Boolean := True;

      function Numeric_Part (Ch : Character) return Boolean
      is (Ch in '0' .. '9' | '.' | 'A' .. 'Z' | 'a' .. 'z' | '_');

      function Recorded (Value : String) return Boolean is
         From : Positive := Ledger'First;
      begin
         while From <= Ledger'Last loop
            declare
               At_Value : constant Natural := Ada.Strings.Fixed.Index (Ledger, Value, From);
            begin
               if At_Value = 0 then
                  return False;
               elsif (At_Value = Ledger'First or else not Numeric_Part (Ledger (At_Value - 1)))
                 and then (At_Value + Value'Length > Ledger'Last
                           or else not Numeric_Part (Ledger (At_Value + Value'Length)))
               then
                  return True;
               end if;
               From := At_Value + 1;
            end;
         end loop;
         return False;
      end Recorded;

      procedure Line (Text : String; Registry : Boolean) is
         Last : Natural := Text'Last;
      begin
         if Text'Length > 0 and then Text (Last) = ASCII.CR then
            Last := Last - 1;
         end if;
         declare
            Item : constant String := Text (Text'First .. Last);
         begin
            if Registry then
               if Item'Length >= 7 and then Item (Item'First .. Item'First + 6) = "device " then
                  Groups := Groups + 1;
               end if;
            elsif Item = Heading then
               Good := Good and then not Found;
               Found := True;
               Inside := True;
            elsif Item'Length > 0 and then Item (Item'First) = '#' then
               Inside := False;
            elsif Inside and then Item'Length > 0 and then Item (Item'First) = '|' then
               declare
                  At_Number : Natural := Item'First;
               begin
                  while At_Number <= Item'Last loop
                     if Item (At_Number) in '0' .. '9' then
                        declare
                           Stop : Natural := At_Number;
                           Points : Natural := 0;
                        begin
                           while Stop <= Item'Last and then Item (Stop) in '0' .. '9' | '.' loop
                              if Item (Stop) = '.' then
                                 Points := Points + 1;
                              end if;
                              Stop := Stop + 1;
                           end loop;
                           if Stop + 1 <= Item'Last and then Item (Stop .. Stop + 1) = " s" then
                              Figures := Figures + 1;
                              Good := Good and then Points <= 1
                                and then Recorded (Item (At_Number .. Stop - 1));
                           end if;
                           At_Number := Stop;
                        end;
                     else
                        At_Number := At_Number + 1;
                     end if;
                  end loop;
               end;
            end if;
         end;
      end Line;

      procedure Scan (Text : String; Registry : Boolean) is
         From : Positive := Text'First;
      begin
         for Index in Text'Range loop
            if Text (Index) = ASCII.LF then
               Line (Text (From .. Index - 1), Registry);
               From := Index + 1;
            end if;
         end loop;
         if From <= Text'Last then
            Line (Text (From .. Text'Last), Registry);
         end if;
      end Scan;
   begin
      Scan (Ledger, Registry => True);
      Scan (Table, Registry => False);
      return Found and then Good
        and then ((Groups = 0 and then Figures = 0) or else (Groups = 1 and then Figures > 0));
   end Device_Table_Consistent;

   function No_Adapter_Floor_Held (Table, Ledger : String) return Boolean is
      Floor_Mark : constant String := "# floor no_adapter: prefill ";
      Decode_Mark : constant String := " decode ";
      Header : constant String :=
        "| Batch | Baseline prefill tok/s | Current prefill tok/s | Baseline decode tok/s | Current decode tok/s |";
      Least : constant Float := 0.95;

      --  The line of Text starting at From, without its line end.
      function Line_At (Text : String; From : Positive) return String is
         Stop : Natural := From;
      begin
         while Stop <= Text'Last and then Text (Stop) /= ASCII.LF loop
            Stop := Stop + 1;
         end loop;
         if Stop - 1 >= From and then Text (Stop - 1) = ASCII.CR then
            return Text (From .. Stop - 2);
         end if;
         return Text (From .. Stop - 1);
      end Line_At;

      --  The Wanted-th field of a table row, counting the one before its
      --  first bar as nought.
      function Field (Row : String; Wanted : Positive) return String is
         Seen : Natural := 0;
         Start : Positive := Row'First;
      begin
         for Index in Row'Range loop
            if Row (Index) = '|' then
               if Seen = Wanted then
                  return Ada.Strings.Fixed.Trim (Row (Start .. Index - 1), Ada.Strings.Both);
               end if;
               Seen := Seen + 1;
               Start := Index + 1;
            end if;
         end loop;
         return "";
      end Field;

      At_Floor : constant Natural := Ada.Strings.Fixed.Index (Ledger, Floor_Mark);
      At_Table : constant Natural := Ada.Strings.Fixed.Index (Table, Header);
   begin
      if At_Floor = 0 or else At_Table = 0 then
         return False;
      end if;
      declare
         Floor_Line : constant String := Line_At (Ledger, At_Floor);
         Rest : constant String := Floor_Line (Floor_Line'First + Floor_Mark'Length .. Floor_Line'Last);
         At_Decode : constant Natural := Ada.Strings.Fixed.Index (Rest, Decode_Mark);
      begin
         if At_Decode = 0 then
            return False;
         end if;
         declare
            Prefill_Floor : constant Float := Float'Value (Rest (Rest'First .. At_Decode - 1));
            Decode_Floor : constant Float := Float'Value (Rest (At_Decode + Decode_Mark'Length .. Rest'Last));
            From : Positive := At_Table;
            Rows : Natural := 0;
         begin
            --  Past the header and its rule, every row that starts with a
            --  batch number.
            loop
               exit when From > Table'Last;
               declare
                  Row : constant String := Line_At (Table, From);
               begin
                  if Row'Length > 2 and then Row (Row'First) = '|'
                    and then Field (Row, 1)'Length > 0 and then Field (Row, 1) (Field (Row, 1)'First) in '0' .. '9'
                  then
                     Rows := Rows + 1;
                     if Float'Value (Field (Row, 3)) < Least * Prefill_Floor
                       or else Float'Value (Field (Row, 5)) < Least * Decode_Floor
                     then
                        return False;
                     end if;
                  elsif Row'Length = 0 or else Row (Row'First) /= '|' then
                     exit;
                  end if;
                  declare
                     Feed : constant Natural := Ada.Strings.Fixed.Index (Table (From .. Table'Last), "" & ASCII.LF);
                  begin
                     exit when Feed = 0;
                     From := Feed + 1;
                  end;
               end;
            end loop;
            return Rows > 0;
         end;
      end;
   exception
      when Constraint_Error =>
         return False;
   end No_Adapter_Floor_Held;

end Measurement_Publications;
