package body Model_Runner.Zeroed_Storage.Testing is

   procedure Set_Allocation_Failure_After (Passing : Natural)
     with Import, Convention => C,
          External_Name => "model_runner_testing_set_allocation_failure";

   procedure Fail_Next (Passing : Natural := 0) is
   begin
      Set_Allocation_Failure_After (Passing);
   end Fail_Next;

   procedure Clear is
   begin
      Set_Allocation_Failure_After (Natural'Last);
   end Clear;

end Model_Runner.Zeroed_Storage.Testing;
