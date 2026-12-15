with AUnit.Assertions;
with Model_Runner.Errors;
with Model_Runner.Platform.Device.Products.Loss_Testing;
package body Model_Runner.Backend.Device.Loss_Testing is
   use AUnit.Assertions;
   package Products renames Model_Runner.Platform.Device.Products;
   use type Interfaces.Unsigned_64;

   procedure Lose is
   begin
      Model_Runner.Platform.Device.Products.Loss_Testing.Lose (Engine);
   end Lose;

   procedure Check_Timeout_Still_Owned is
      Retired : Boolean;
   begin
      Assert (Products.Is_Stalled (Engine) and then not Is_Lost,
              "timeout was mistaken for confirmed device loss");
      Retire_Lost (Retired);
      Assert (not Retired and then Products.Is_Stalled (Engine),
              "loss retirement released a merely timed-out engine");
   end Check_Timeout_Still_Owned;

   procedure Exercise_Ownership
     (Weight : Model_Runner.Tensors.View;
      Vector, Room : Model_Runner.Tensors.Real_Array_Access)
   is
      Ready, Granted, Retired : Boolean;
      Lease : Exclusive_Lease;
      Disposition : Open_Disposition;
      Status : Model_Runner.Errors.Error_Info;
      Held : Interfaces.Unsigned_64;
   begin
      Open (Ready);
      Assert (Ready, "healthy ownership fixture did not open");
      Hold (Weight, Status);
      Assert (Model_Runner.Errors.Is_Ok (Status), "healthy ownership fixture did not hold weights");
      Dispatch (Weight, Vector, Room, Status);
      Assert (Model_Runner.Errors.Is_Ok (Status), "healthy ownership fixture did not dispatch");
      Held := Resident_Bytes;
      Assert (Held > 0, "healthy ownership fixture had no pinned weights");
      Retire_Lost (Retired);
      Assert (not Retired and then Is_Ready and then Resident_Bytes = Held,
              "loss retirement altered a healthy ordinary owner");
      Close;

      Open_Exclusive (Ready, Granted, Lease);
      Assert (Ready and then Granted, "exclusive loss fixture did not acquire its lease");
      Hold (Weight, Status);
      Assert (Model_Runner.Errors.Is_Ok (Status), "exclusive loss fixture did not hold weights");
      Dispatch (Weight, Vector, Room, Status);
      Assert (Model_Runner.Errors.Is_Ok (Status), "exclusive loss fixture did not finish its dispatch");
      Held := Resident_Bytes;
      Assert (Held > 0, "exclusive loss fixture had no pinned weights");
      Lose;
      Assert (Is_Lost, "idle native loss was not recorded");
      Retire_Lost (Retired);
      Assert (not Retired and then Is_Lost and then Resident_Bytes = Held,
              "ordinary loss retirement released an exclusive owner's resources");
      Close;
      Assert (Is_Lost and then Resident_Bytes = Held,
              "ordinary close released an exclusive lost owner");
      Open (Ready, Disposition);
      Assert (not Ready and then Disposition = Open_Owned,
              "an ordinary caller acquired an exclusive lost context");
      Close_Exclusive (Lease);
      Assert (not Is_Lost and then Resident_Bytes = 0,
              "the exclusive owner's lease did not release its lost context");
      Open (Ready);
      Assert (Ready and then not Is_Lost, "a new owner inherited the retired device-loss state");
      Dispatch (Weight, Vector, Room, Status);
      Assert (Model_Runner.Errors.Is_Ok (Status), "the fresh owner could not dispatch after retirement");
      Close;
   end Exercise_Ownership;
end Model_Runner.Backend.Device.Loss_Testing;
