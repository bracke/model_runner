with Model_Runner.Tensors;
--  Test-only failure injection through the backend's own private engine.
package Model_Runner.Backend.Device.Loss_Testing is
   --  Simulate loss only after every real device submission has finished.
   procedure Lose;
   procedure Check_Timeout_Still_Owned;
   --  Check healthy, exclusive lost, and freshly reacquired owners with a completed product.
   --  @param Weight Matrix retained by each owner.
   --  @param Vector Input vector for the synchronous product.
   --  @param Room Output room for the synchronous product.
   procedure Exercise_Ownership
     (Weight : Model_Runner.Tensors.View;
      Vector, Room : Model_Runner.Tensors.Real_Array_Access);
end Model_Runner.Backend.Device.Loss_Testing;
