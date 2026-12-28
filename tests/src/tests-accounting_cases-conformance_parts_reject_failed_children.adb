separate (Tests.Accounting_Cases)
procedure Conformance_Parts_Reject_Failed_Children (T : in out AUnit.Test_Cases.Test_Case'Class) is
   pragma Unreferenced (T);
   Result : Conformance.Report;
   Program : constant String := Ada.Directories.Full_Name ("bin/conformance_part_probe");
begin
   Conformance.Parts.Run (Result, Short_Sweep => True, Program => Program, Integers => False);
   Assert (Conformance.Is_Clean (Result) and then Result.Sequences > 0,
           "successful conformance subprocess reports were not aggregated");
   Conformance.Parts.Run (Result, Short_Sweep => True, Program => Program, Integers => True);
   Assert (not Conformance.Is_Clean (Result) and then Result.Refused > 0,
           "a failed conformance subprocess passed by printing a clean-looking report");
   Conformance.Parts.Run (Result, Short_Sweep => False, Program => Program, Integers => False);
   Assert (not Conformance.Is_Clean (Result) and then Result.Refused > 0,
           "duplicate clean reports were counted twice");
end Conformance_Parts_Reject_Failed_Children;
