--  Test-only injection of a driver-reported loss into an idle engine.
package Model_Runner.Platform.Device.Products.Loss_Testing is
   --  Mark a known idle test engine lost; no real queue or device is damaged.
   --  @param Item Idle engine whose driver loss is simulated.
   procedure Lose (Item : in out Engine);
end Model_Runner.Platform.Device.Products.Loss_Testing;
