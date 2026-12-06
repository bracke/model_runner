with AUnit;
with Tests.Fresh_Cases;

--  User commands preserve workspace boundaries, approvals and independent evidence.
package Tests.Workflow_Command_Cases is
   type Case_Type is new Tests.Fresh_Cases.Fresh_Case with null record;
   overriding function Name (T : Case_Type) return AUnit.Message_String;
   overriding procedure Register_Tests (T : in out Case_Type);
end Tests.Workflow_Command_Cases;
