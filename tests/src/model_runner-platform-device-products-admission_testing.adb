package body Model_Runner.Platform.Device.Products.Admission_Testing is
   function Reported_Budget (Item : Engine) return Interfaces.Unsigned_64 is (Item.Budget_Heaps);
   procedure Set_Reported_Budget (Item : in out Engine; Bytes : Interfaces.Unsigned_64) is
   begin
      pragma Assert (not Item.Pending and then not Item.Pending_Two);
      Item.Budget_Heaps := Bytes;
   end Set_Reported_Budget;
end Model_Runner.Platform.Device.Products.Admission_Testing;
