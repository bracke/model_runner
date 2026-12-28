with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada_Quality.Types;

package body Repair_Feedback is
   package H renames Ada_Quality.History;
   package I renames Ada_Quality.Indicators;
   use Ada_Quality.Types;

   --  SRC-03 records the project maximum separately from the worst routine
   --  in each file. Only accept the scanner's exact grammar and a single Ada name.
   function Routine (Item : Ada_Quality.Reporting.Assessment_Record; Path : String) return String is
      Prefix : constant String := "source complexity exceeds configured limit in ";
   begin
      for Row of Item.Results loop
         if Row.Indicator = SRC_03 then
            for F of Row.Findings loop
               if F.Relative_Path = Path and then F.Rule = "complexity"
                 and then Length (F.Message) in Prefix'Length + 1 .. Prefix'Length + 100
                 and then Slice (F.Message, 1, Prefix'Length) = Prefix
               then
                  declare
                     Name : constant String := Slice (F.Message, Prefix'Length + 1, Length (F.Message));
                  begin
                     if Name (Name'First) in 'a' .. 'z' | 'A' .. 'Z'
                       and then (for all Ch of Name => Ch in 'a' .. 'z' | 'A' .. 'Z' | '0' .. '9' | '_')
                     then
                        return Name;
                     end if;
                  end;
               end if;
            end loop;
         end if;
      end loop;
      return "";
   end Routine;

   function Objective
     (Baseline : Ada_Quality.Reporting.Assessment_Record; Targets : I.Indicator_Set;
      Path : String; Complexity_Limit : Natural) return String is
      Text : Ada.Strings.Unbounded.Unbounded_String;
   begin
      for Id in Indicator_Id loop
         if Targets (Id) then
            Append (Text, " Target " & Image (Id) & ".");
            if Id = SRC_03 and then Path /= "" and then Complexity_Limit > 0 then
               declare
                  Name : constant String := Routine (Baseline, Path);
               begin
                  Append (Text, " Limit" & Complexity_Limit'Image & " per routine.");
                  if Name /= "" then Append (Text, " Baseline routine " & Name & "."); end if;
               end;
            end if;
         end if;
      end loop;
      return To_String (Text);
   end Objective;

   function State (Item : Ada_Quality.Reporting.Assessment_Record; Id : Indicator_Id) return String is
   begin
      for Row of Item.Results loop
         if Row.Indicator = Id then
            return Row.Execution'Image & "/" & Row.Compliance'Image
              & (case Row.Measurement.Kind is
                    when Integer_Value => Row.Measurement.Integer_Data'Image & " " & I.Measurement_Unit (Id),
                    when Decimal_Value => Row.Measurement.Basis_Points'Image & " basis_points",
                    when Boolean_Value => " " & Row.Measurement.Boolean_Data'Image,
                    when others => "")
              & " findings" & Row.Findings.Length'Image;
         end if;
      end loop;
      raise Constraint_Error with "missing comparison indicator";
   end State;

   function Explain
     (Baseline, Proposed : Ada_Quality.Reporting.Assessment_Record;
      Changes : H.Regression_Vectors.Vector;
      Targets : I.Indicator_Set;
      Target_Satisfied : Boolean;
      Target_Path : String := ""; Complexity_Limit : Natural := 0) return String is
      Counts : array (Indicator_Id, H.Regression_Kind) of Natural := [others => [others => 0]];
      Changed : I.Indicator_Set := [others => False];
      Detail : Ada.Strings.Unbounded.Unbounded_String := To_Unbounded_String
        ("Baseline" & Baseline.Run.Id'Image & " to candidate" & Proposed.Run.Id'Image
         & ". Original target " & (if Target_Satisfied then "met." else "unmet."));
      Registry : constant I.Descriptor_Array := I.Registry;
   begin
      if Targets (SRC_03) and then Target_Path /= "" and then Complexity_Limit > 0 then
         declare
            Previous : constant String := Routine (Baseline, Target_Path);
            Remaining : constant String := Routine (Proposed, Target_Path);
         begin
            Append (Detail, " SRC-03 limit" & Complexity_Limit'Image & " per routine in the approved file.");
            if Previous /= "" then
               Append (Detail, " Baseline routine " & Previous & ". Restart from the original source."
                       & " Reduce complexity in " & Previous & " again even if the rejected change met the target.");
            end if;
            if Remaining /= "" then Append (Detail, " Candidate still exceeds limit in " & Remaining & "."); end if;
            Append (Detail, " Metrics below are project-wide.");
         end;
      end if;
      for Change of Changes loop
         Changed (Change.Indicator) := True;
         Counts (Change.Indicator, Change.Kind) := Counts (Change.Indicator, Change.Kind) + 1;
      end loop;
      for Step of Proposed.Executions loop
         exit when Length (Detail) > 400;
         if Step.Exit_Code /= 0 and then To_String (Step.Tool) in
           "alire-dependency-update" | "alire-build" | "alire-validation-build" | "gnatdoc"
           | "aunit-dependency-update" | "aunit-build" | "aunit-first" | "aunit-second"
           | "candidate-coverage" | "release-dependency-update" | "release-checker-build" | "release-checker"
         then
            Append (Detail, " " & To_String (Step.Tool) & " exit" & Step.Exit_Code'Image & ".");
         end if;
      end loop;
      for Id in Indicator_Id loop
         if Changed (Id) or Targets (Id) then
            declare
               Line : Ada.Strings.Unbounded.Unbounded_String := To_Unbounded_String
                 (" " & Image (Id) & " " & Registry (Id).Name.all & (if Targets (Id) then " (target)" else ""));
            begin
               for Kind in H.Regression_Kind loop
                  if Counts (Id, Kind) > 0 then
                     Append (Line, Counts (Id, Kind)'Image & " " & Kind'Image);
                  end if;
               end loop;
               Append (Line, " baseline " & State (Baseline, Id) & " candidate " & State (Proposed, Id) & ".");
               if Length (Detail) + Length (Line) > 1850 then
                  Append (Detail, " Additional checks omitted.");
                  exit;
               end if;
               Append (Detail, Line);
            end;
         end if;
      end loop;
      return To_String (Detail);
   end Explain;
end Repair_Feedback;
