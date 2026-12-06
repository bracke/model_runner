with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded;
with Ada.Text_IO;
with Model_Runner.Processes;

package body Speed_Guard is

   package U renames Ada.Strings.Unbounded;

   function Generation_Rate (Said : String) return Long_Float is
      Mark : constant String := "generating (";
      At_Mark : constant Natural := Ada.Strings.Fixed.Index (Said, Mark, Going => Ada.Strings.Backward);
   begin
      if At_Mark = 0 then
         return -1.0;
      end if;
      declare
         From : constant Positive := At_Mark + Mark'Length;
         Stop : Natural := From;
      begin
         while Stop <= Said'Last and then Said (Stop) in '0' .. '9' | '.' loop
            Stop := Stop + 1;
         end loop;
         if Stop = From then
            return -1.0;
         end if;
         return Long_Float'Value (Said (From .. Stop - 1));
      end;
   exception
      when Constraint_Error =>
         return -1.0;
   end Generation_Rate;

   --  The Wanted-th of a line's fields, " | " apart, trimmed.
   function Field (Line : String; Wanted : Positive) return String is
      From : Positive := Line'First;
      Seen : Positive := 1;
   begin
      loop
         declare
            Bar : constant Natural := Ada.Strings.Fixed.Index (Line (From .. Line'Last), " | ");
            Stop : constant Natural := (if Bar = 0 then Line'Last else Bar - 1);
         begin
            if Seen = Wanted then
               return Ada.Strings.Fixed.Trim (Line (From .. Stop), Ada.Strings.Both);
            end if;
            exit when Bar = 0;
            From := Bar + 3;
            Seen := Seen + 1;
         end;
      end loop;
      return "";
   end Field;

   --  Where a model the ledger names lies: as given where that is a path,
   --  else in the two model stores, the user's own first.
   function Located (Name : String) return String is
      Home : constant String := Ada.Environment_Variables.Value ("HOME", "");
      type Stores is array (1 .. 2) of U.Unbounded_String;
      Places : constant Stores :=
        [U.To_Unbounded_String (Home & "/models"), U.To_Unbounded_String (Home & "/.local/share/model_runner/models")];
   begin
      if Ada.Strings.Fixed.Index (Name, "/") > 0 then
         return (if Ada.Directories.Exists (Name) then Name else "");
      end if;
      for Store of Places loop
         if Home /= "" and then Ada.Directories.Exists (U.To_String (Store) & "/" & Name) then
            return U.To_String (Store) & "/" & Name;
         end if;
      end loop;
      return "";
   end Located;

   procedure Run
     (Program, Ledger, Only : String; Record_Them, Anyway : Boolean; Ok : out Boolean)
   is
      Lines : U.Unbounded_String;
      Kept : U.Unbounded_String;
      File : Ada.Text_IO.File_Type;
      Seen : Natural := 0;
   begin
      Ok := True;
      if not Ada.Directories.Exists (Ledger) then
         Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, "speed-guard: no ledger at " & Ledger);
         Ok := False;
         return;
      end if;
      Ada.Text_IO.Open (File, Ada.Text_IO.In_File, Ledger, Form => "shared=yes");
      while not Ada.Text_IO.End_Of_File (File) loop
         U.Append (Lines, Ada.Text_IO.Get_Line (File) & ASCII.LF);
      end loop;
      Ada.Text_IO.Close (File);

      declare
         Text : constant String := U.To_String (Lines);
         From : Positive := Text'First;
      begin
         while From <= Text'Last loop
            declare
               Feed : constant Natural := Ada.Strings.Fixed.Index (Text (From .. Text'Last), "" & ASCII.LF);
               Line : constant String := Text (From .. (if Feed = 0 then Text'Last else Feed - 1));
               Name : constant String := (if Line'Length = 0 or else Line (Line'First) = '#' then ""
                                          else Field (Line, 1));
               Written : U.Unbounded_String := U.To_Unbounded_String (Line);
            begin
               if Name /= "" and then (Only = "" or else Only = Name) then
                  Seen := Seen + 1;
                  declare
                     Model : constant String := Located (Field (Line, 2));
                     Recorded : constant Long_Float :=
                       (if Field (Line, 4) = "" then 0.0 else Long_Float'Value (Field (Line, 4)));
                     Asked : Model_Runner.Processes.Request;
                  begin
                     if Model = "" then
                        Ada.Text_IO.Put_Line (Name & ": skipped, " & Field (Line, 2) & " is in neither model store");
                     else
                        Asked.Program := U.To_Unbounded_String (Program);
                        Asked.Arguments.Append (U.To_Unbounded_String ("speed"));
                        Asked.Arguments.Append (U.To_Unbounded_String ("--model"));
                        Asked.Arguments.Append (U.To_Unbounded_String (Model));
                        declare
                           Words : constant String := Field (Line, 3) & " ";
                           Start : Positive := Words'First;
                        begin
                           for Index in Words'Range loop
                              if Words (Index) = ' ' then
                                 if Index > Start then
                                    Asked.Arguments.Append (U.To_Unbounded_String (Words (Start .. Index - 1)));
                                 end if;
                                 Start := Index + 1;
                              end if;
                           end loop;
                        end;
                        Asked.Arguments.Append (U.To_Unbounded_String ("--repeats"));
                        Asked.Arguments.Append (U.To_Unbounded_String ("3"));
                        Asked.Arguments.Append (U.To_Unbounded_String ("--no-cache"));
                        if Anyway then
                           Asked.Arguments.Append (U.To_Unbounded_String ("--anyway"));
                        end if;
                        Asked.Limit := 1800.0;
                        declare
                           Ran : constant Model_Runner.Processes.Result := Model_Runner.Processes.Run (Asked);
                           Rate : constant Long_Float :=
                             Generation_Rate (U.To_String (Ran.Output) & U.To_String (Ran.Errors));
                           function Shown (Value : Long_Float) return String is
                             (Ada.Strings.Fixed.Trim (Integer'Image (Integer (Value * 100.0) / 100), Ada.Strings.Both)
                              & "." & Ada.Strings.Fixed.Tail
                                (Ada.Strings.Fixed.Trim (Integer'Image (Integer (Value * 100.0) mod 100),
                                                         Ada.Strings.Both), 2, '0'));
                        begin
                           if not Model_Runner.Processes.Succeeded (Ran) or else Rate < 0.0 then
                              Ok := False;
                              Ada.Text_IO.Put_Line
                                (Name & ": FAILED to run: " & U.To_String (Ran.Errors));
                           elsif Record_Them then
                              Written := U.To_Unbounded_String
                                (Field (Line, 1) & " | " & Field (Line, 2) & " | " & Field (Line, 3) & " | "
                                 & Shown (Rate));
                              Ada.Text_IO.Put_Line (Name & ": " & Shown (Rate) & " tok/s recorded");
                           elsif Recorded > 0.0 and then Rate < (1.0 - Tolerance) * Recorded then
                              Ok := False;
                              Ada.Text_IO.Put_Line
                                (Name & ": " & Shown (Rate) & " tok/s, BELOW the recorded " & Shown (Recorded)
                                 & " (" & Shown (100.0 * Rate / Recorded) & "%)");
                           else
                              Ada.Text_IO.Put_Line
                                (Name & ": " & Shown (Rate) & " tok/s against the recorded " & Shown (Recorded)
                                 & (if Recorded > 0.0 then " (" & Shown (100.0 * Rate / Recorded) & "%)" else ""));
                           end if;
                        end;
                     end if;
                  end;
               end if;
               U.Append (Kept, U.To_String (Written) & ASCII.LF);
               exit when Feed = 0;
               From := Feed + 1;
            end;
         end loop;
      end;

      if Seen = 0 then
         Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, "speed-guard: no entry " & Only);
         Ok := False;
      elsif Record_Them and then Ok then
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Ledger, Form => "shared=yes");
         Ada.Text_IO.Put (File, U.To_String (Kept));
         Ada.Text_IO.Close (File);
      end if;
   end Run;

end Speed_Guard;
