--  Root of the model_runner test and tooling crate.
--
--  Everything a developer runs against this repository lives here: the AUnit
--  suites, the synthetic-model fixtures, the malformed-input corpus, the fuzz
--  runner, the repository and dependency checks, and the documentation checks.
--  The production crate depends on none of it.
package Tests is

   --  A path as JSON and settings text can hold it unescaped: with forward
   --  slashes, which Windows takes as well. A backslash there starts an
   --  escape.
   --
   --  @param Path A path as the host writes it.
   --  @return Path with every backslash a forward slash where the host is
   --    Windows, and Path itself elsewhere.
   function Slashed (Path : String) return String;

end Tests;
