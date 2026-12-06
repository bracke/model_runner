with System;
--  Read-only inspection of packed-row allocation in the separate test crate.
package Model_Runner.Backend.CPU.Packing_Testing is
   --  Locate the allocation without transferring ownership or extending its lifetime.
   --  @param Item Packed rows whose storage is inspected.
   --  @return Allocation address, or Null_Address for empty rows.
   function Storage (Item : Packed_Rows) return System.Address;
end Model_Runner.Backend.CPU.Packing_Testing;
