with AUnit;
with Tests.Fresh_Cases;

--  Source-bound boundary and recovery contracts for the remaining coverage gaps.
package Tests.Coverage_Cases is
   type Case_Type is new Tests.Fresh_Cases.Fresh_Case with null record;
   overriding function Name (T : Case_Type) return AUnit.Message_String;
   overriding procedure Register_Tests (T : in out Case_Type);
end Tests.Coverage_Cases;
