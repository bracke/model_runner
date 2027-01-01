with Model_Runner.Framework.Files;

package body Model_Runner.Framework.Testing is

   -----------------
   -- Is_Absolute --
   -----------------

   function Is_Absolute (Path : String) return Boolean renames Files.Is_Absolute;

   -------------------
   -- Same_Spelling --
   -------------------

   function Same_Spelling (Left, Right : String) return Boolean renames Files.Same_Spelling;

   ---------------
   -- Is_Inside --
   ---------------

   function Is_Inside (Path, Root : String) return Boolean renames Files.Is_Inside;

   ----------------------
   -- Is_Without_Links --
   ----------------------

   function Is_Without_Links (Path : String) return Boolean renames Files.Is_Without_Links;

end Model_Runner.Framework.Testing;
