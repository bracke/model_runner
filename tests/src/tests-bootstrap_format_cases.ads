with AUnit;
with Tests.Fresh_Cases;

--  Document import contracts across supported markup and explicit standing.
package Tests.Bootstrap_Format_Cases is

   type Case_Type is new Tests.Fresh_Cases.Fresh_Case with null record;

   --  Name shown by the reporter.
   --  @param T Test case instance.
   --  @return Case name.
   overriding function Name (T : Case_Type) return AUnit.Message_String;

   --  Register the format and standing regressions.
   --  @param T Test case instance.
   overriding procedure Register_Tests (T : in out Case_Type);

end Tests.Bootstrap_Format_Cases;
