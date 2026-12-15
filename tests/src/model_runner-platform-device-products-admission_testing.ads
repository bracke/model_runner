with Interfaces;
--  Test-only conservative native budget stand-in, after synchronous calls.
package Model_Runner.Platform.Device.Products.Admission_Testing is
   --  Read the reported budget without changing native allocation limits.
   function Reported_Budget (Item : Engine) return Interfaces.Unsigned_64;
   --  Restore only a value previously read by this test; never raises native limits.
   procedure Set_Reported_Budget
     (Item : in out Engine; Bytes : Interfaces.Unsigned_64);
end Model_Runner.Platform.Device.Products.Admission_Testing;
