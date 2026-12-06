with Model_Runner.Platform;
with Model_Runner.Platform.Pages;

package body Model_Runner.Llama.Host_Memory is

   function Available return Interfaces.Unsigned_64
   is (Model_Runner.Platform.Available_Memory);

   function Held_Percent
     (Start  : System.Address;
      Length : Model_Runner.Bytes.Byte_Count) return Natural
   is (Model_Runner.Platform.Pages.Held_Percent (Start, Length));

end Model_Runner.Llama.Host_Memory;
