--  Deterministic allocation faults for validation cases.
package Model_Runner.Zeroed_Storage.Testing is

   --  Fail after Passing successful allocations through the shared pool.
   procedure Fail_Next (Passing : Natural := 0);

   --  Disable a pending fault.
   procedure Clear;

end Model_Runner.Zeroed_Storage.Testing;
