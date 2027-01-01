--  The framework's private path questions, for the suite to ask.
package Model_Runner.Framework.Testing is

   --  Model_Runner.Framework.Files.Is_Absolute.
   --
   --  @param Path The path.
   --  @return What that function says of it.
   function Is_Absolute (Path : String) return Boolean;

   --  Model_Runner.Framework.Files.Same_Spelling.
   --
   --  @param Left One path.
   --  @param Right The other.
   --  @return What that function says of them.
   function Same_Spelling (Left, Right : String) return Boolean;

   --  Model_Runner.Framework.Files.Is_Inside.
   --
   --  @param Path The path.
   --  @param Root The folder.
   --  @return What that function says of them.
   function Is_Inside (Path, Root : String) return Boolean;

   --  Model_Runner.Framework.Files.Is_Without_Links.
   --
   --  @param Path The path.
   --  @return What that function says of it.
   function Is_Without_Links (Path : String) return Boolean;

end Model_Runner.Framework.Testing;
