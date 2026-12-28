with Ada.Environment_Variables;
separate (Tests.Accounting_Cases)
procedure Conformance_Parts_Reject_Failed_Children (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   Result : Conformance.Report;
   Program : constant String := Ada.Directories.Full_Name ("bin/conformance_part_probe");
   package Env renames Ada.Environment_Variables;

   procedure Probe (Mode : String; Clean : Boolean := False) is
      Key : constant String := "MR_TEST_DEVICE_REPORT";
      Had : constant Boolean := Env.Exists (Key);
      Previous : constant String := Env.Value (Key, "");

      procedure Restore is
      begin
         if Had then
            Env.Set (Key, Previous);
         else
            Env.Clear (Key);
         end if;
      end Restore;
   begin
      Env.Set (Key, Mode);
      Conformance.Parts.Run (Result, Short_Sweep => True, Program => Program, Integers => False,
                             Require_Device => Clean);
      Restore;
      Assert (Conformance.Is_Clean (Result) = Clean and then
              (if Clean then Result.On_Device > 0 else Result.Refused > 0), "device report " & Mode);
   exception
      when others =>
         Restore;
         raise;
   end Probe;
begin
   Probe ("complete", True);
   Probe ("missing");
   Probe ("duplicate");
   Probe ("wrong-count");
   Probe ("partial");
   Conformance.Parts.Run (Result, Short_Sweep => True, Program => Program, Integers => False);
   Assert (Conformance.Is_Clean (Result) and then Result.Sequences > 0,
           "successful conformance subprocess reports were not aggregated");
   Conformance.Parts.Run
     (Result, Short_Sweep => True, Program => Program, Integers => False, Require_Device => True);
   Assert (not Conformance.Is_Clean (Result) and then Result.Refused > 0,
           "host-only evidence passed a mandatory device sweep");
   Conformance.Parts.Run (Result, Short_Sweep => True, Program => Program, Integers => True);
   Assert (not Conformance.Is_Clean (Result) and then Result.Refused > 0,
           "a failed conformance subprocess passed by printing a clean-looking report");
   Conformance.Parts.Run (Result, Short_Sweep => False, Program => Program, Integers => False);
   Assert (not Conformance.Is_Clean (Result) and then Result.Refused > 0,
           "duplicate clean reports were counted twice");
end Conformance_Parts_Reject_Failed_Children;
