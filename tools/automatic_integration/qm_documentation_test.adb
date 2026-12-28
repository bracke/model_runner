with Ada.Command_Line;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with Ada.Text_IO;
with Ada_Quality.Bounded_Files;
with Ada_Quality.Documentation_Profiles;
with Ada_Quality.Reporting;
with Ada_Quality.Types;
with GNAT.SHA256;

--  Read-only fixture test. Supply a quality database, exact registered run
--  and the corresponding aggregate coverage report inside phase12-run.
procedure QM_Documentation_Test is
   package C renames Ada.Command_Line;
   package D renames Ada_Quality.Documentation_Profiles;
   package R renames Ada_Quality.Reporting;
   package A renames Ada_Quality.Types;
   use type A.Execution_Status, A.Indicator_Id, A.Compliance_Status, A.Measurement_Value;
   Session : R.Session;
   Run : constant Positive := Positive'Value (C.Argument (2));
   Report : constant String := Ada_Quality.Bounded_Files.Read (C.Argument (3), 262_144);
   Identity : constant String := GNAT.SHA256.Digest (String'("fixture candidate"));
begin
   R.Open (Session, C.Argument (1));
   declare
      Record_Data : constant R.Assessment_Record := R.Read_Assessment (Session, Run);
      Source : constant String := To_String (Record_Data.Run.Source_Id);
      Toolchain : constant String := To_String (Record_Data.Run.Toolchain_Id);
   begin
      D.Bind (Session, Run, Record_Data.Run.Project_Id, Source, To_String (Record_Data.Run.Policy_Id));
      R.Close (Session);
      D.Confirm_Documentation (Identity, Source, Report & ASCII.LF & "covered=0");
      pragma Assert (D.Inherited (Identity, Source, Toolchain).Execution = A.Not_Run);
      D.Confirm_Documentation (Identity, Source, Report);
      pragma Assert (D.Inherited (Identity, "changed", Toolchain).Execution = A.Not_Run);
      pragma Assert (D.Inherited (Identity, Source, "changed").Execution = A.Not_Run);
      pragma Assert (D.Inherited ("different", Source, Toolchain).Execution = A.Not_Run);
      for Row of Record_Data.Results loop
         if Row.Indicator = A.TST_03 then
            declare
               Result : constant A.Indicator_Result := D.Inherited (Identity, Source, Toolchain);
            begin
               pragma Assert (Row.Execution = A.Succeeded and then Result.Execution = A.Succeeded);
               pragma Assert (Row.Compliance = Result.Compliance and then Row.Measurement = Result.Measurement);
               pragma Assert (Result.Evidence = Row.Evidence & " documentation-only-v1 " & Source & " "
                              & GNAT.SHA256.Digest (Report));
               Ada.Text_IO.Put_Line ("Documentation coverage checks passed for run" & Run'Image);
               return;
            end;
         end if;
      end loop;
      raise Program_Error with "missing coverage evidence";
   end;
end QM_Documentation_Test;
