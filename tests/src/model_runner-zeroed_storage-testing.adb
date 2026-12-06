package body Model_Runner.Zeroed_Storage.Testing is

   procedure Fail_Next (Passing : Natural := 0) is
   begin
      Allocation_Failure_After := Passing;
   end Fail_Next;

   procedure Clear is
   begin
      Allocation_Failure_After := Natural'Last;
   end Clear;

end Model_Runner.Zeroed_Storage.Testing;
