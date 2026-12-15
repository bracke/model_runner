with Model_Runner.Platform.Device.Products.Admission_Testing;
package body Model_Runner.Backend.Device.Admission_Testing is
   package Products renames Model_Runner.Platform.Device.Products;
   function Reported_Budget return Interfaces.Unsigned_64
   is (Products.Admission_Testing.Reported_Budget (Engine));
   procedure Set_Reported_Budget (Bytes : Interfaces.Unsigned_64) is
   begin
      Products.Admission_Testing.Set_Reported_Budget (Engine, Bytes);
   end Set_Reported_Budget;
end Model_Runner.Backend.Device.Admission_Testing;
