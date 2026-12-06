--  Deterministic allocation faults for validation cases.
package Model_Runner.Zeroed_Storage.Testing is

   --  Fail after Passing successful allocations through the shared pool.
   --  @param Passing Allocations that still succeed before one raises
   --    Storage_Error; nought fails the next.
   procedure Fail_Next (Passing : Natural := 0);

   --  Disable a pending fault.
   procedure Clear;

end Model_Runner.Zeroed_Storage.Testing;
