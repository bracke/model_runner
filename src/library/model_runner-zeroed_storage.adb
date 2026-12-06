with Interfaces.C;

with Model_Runner.Bytes;
with Model_Runner.Platform.Pages;

package body Model_Runner.Zeroed_Storage is

   use type System.Address;
   use type System.Storage_Elements.Storage_Count;

   Allocation_Failure_After : Natural := Natural'Last with Atomic;

   procedure Set_Allocation_Failure_After (Passing : Natural)
     with Export, Convention => C,
          External_Name => "model_runner_testing_set_allocation_failure";

   procedure Set_Allocation_Failure_After (Passing : Natural) is
   begin
      Allocation_Failure_After := Passing;
   end Set_Allocation_Failure_After;

   function Calloc
     (Count : Interfaces.C.size_t;
      Size  : Interfaces.C.size_t) return System.Address
     with Import, Convention => C, External_Name => "calloc";

   procedure Free (Block : System.Address)
     with Import, Convention => C, External_Name => "free";

   --------------
   -- Allocate --
   --------------

   overriding procedure Allocate
     (Item      : in out Pool;
      Address   : out System.Address;
      Size      : System.Storage_Elements.Storage_Count;
      Alignment : System.Storage_Elements.Storage_Count)
   is
      pragma Unreferenced (Item);
   begin
      if Allocation_Failure_After < Natural'Last then
         if Allocation_Failure_After = 0 then
            Allocation_Failure_After := Natural'Last;
            raise Storage_Error;
         end if;
         Allocation_Failure_After := Allocation_Failure_After - 1;
      end if;

      if Alignment > 16 then
         raise Storage_Error;
      end if;

      Address :=
        Calloc (1, Interfaces.C.size_t
                     (System.Storage_Elements.Storage_Count'Max (1, Size)));

      if Address = System.Null_Address then
         raise Storage_Error;
      end if;

   end Allocate;

   ----------------
   -- Deallocate --
   ----------------

   overriding procedure Deallocate
     (Item      : in out Pool;
      Address   : System.Address;
      Size      : System.Storage_Elements.Storage_Count;
      Alignment : System.Storage_Elements.Storage_Count)
   is
      pragma Unreferenced (Item, Size, Alignment);
   begin
      Free (Address);
   end Deallocate;

   ------------------
   -- Prefer_Large --
   ------------------

   procedure Prefer_Large
     (Start  : System.Address;
      Length : System.Storage_Elements.Storage_Count) is
   begin
      Model_Runner.Platform.Pages.Prefer_Large_At
        (Start, Model_Runner.Bytes.Byte_Count (Length));
   end Prefer_Large;

   procedure Expect_Scattered
     (Start     : System.Address;
      Length    : System.Storage_Elements.Storage_Count;
      Scattered : Boolean) is
   begin
      Model_Runner.Platform.Pages.Expect_Scattered
        (Start, Model_Runner.Bytes.Byte_Count (Length), Scattered);
   end Expect_Scattered;

   procedure Fetch_Soon
     (Start  : System.Address;
      Length : System.Storage_Elements.Storage_Count) is
   begin
      Model_Runner.Platform.Pages.Fetch_Soon
        (Start, Model_Runner.Bytes.Byte_Count (Length));
   end Fetch_Soon;

end Model_Runner.Zeroed_Storage;
