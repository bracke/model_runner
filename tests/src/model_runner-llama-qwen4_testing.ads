--  What a test may see of a Qwen4 session's host state.
package Model_Runner.Llama.Qwen4_Testing is

   --  How many positions the session's host rooms are made for: the most a
   --  call on the processor has read at once.
   --
   --  @param Item Session to look at.
   --  @return The rooms' rows, nought for a session that is not Qwen4's.
   function Host_Rows (Item : Session) return Model_Runner.Numerics.Element_Count;

end Model_Runner.Llama.Qwen4_Testing;
