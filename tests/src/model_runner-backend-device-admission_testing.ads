--  Test-only conservative native budget stand-in, after synchronous calls.
package Model_Runner.Backend.Device.Admission_Testing is
   --  Read the reported budget without changing native allocation limits.
   function Reported_Budget return Interfaces.Unsigned_64;
   --  Restore only a value previously read by this test; never raises native limits.
   procedure Set_Reported_Budget
     (Bytes : Interfaces.Unsigned_64);
end Model_Runner.Backend.Device.Admission_Testing;
