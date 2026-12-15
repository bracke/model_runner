package body Model_Runner.Platform.Device.Products.Loss_Testing is
   use type Interfaces.C.int;
   procedure Lose (Item : in out Engine) is
   begin
      pragma Assert (not Item.Pending and then not Item.Pending_Two,
                     "loss injection requires every real submission to have finished");
      --  Exercise the same native-result classifier used by submission and fence waits.
      Note_Failure (Item, -4);
   end Lose;
end Model_Runner.Platform.Device.Products.Loss_Testing;
