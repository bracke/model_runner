package body Model_Runner.Llama.Qwen4_Testing is

   function Host_Rows (Item : Session) return Model_Runner.Numerics.Element_Count
   is (if Item.Qwen4 = null then 0 else Item.Qwen4.Rows);

end Model_Runner.Llama.Qwen4_Testing;
