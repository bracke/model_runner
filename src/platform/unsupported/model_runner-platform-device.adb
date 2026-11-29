--  Devices, on a host this build has no way to reach one from.
--
--  Reporting none is the honest answer rather than a stub that pretends:
--  every caller of this asks whether there is a device and is expected to go
--  on without one. A body for this host would open its own loader here.
package body Model_Runner.Platform.Device is

   function Is_Supported return Boolean is (False);

   function Entry_Point
     (Instance : System.Address; Name : String) return System.Address
   is
      pragma Unreferenced (Instance, Name);
   begin
      return System.Null_Address;
   end Entry_Point;

   --  No instance is made here, so none is live.
   function Is_Live (Instance : System.Address) return Boolean is
      pragma Unreferenced (Instance);
   begin
      return False;
   end Is_Live;

   procedure Open (Item : in out Inventory; Found : out Boolean) is
   begin
      Close (Item);
      Found := False;
   end Open;

   procedure Close (Item : in out Inventory) is
   begin
      Item.Used := 0;
      Item.Discrete := [others => False];
      Item.Handle := System.Null_Address;
      Item.Handles := [others => System.Null_Address];

      for Index in Item.Names'Range loop
         Item.Names (Index).Last := 0;
      end loop;
   end Close;

   function Count (Item : Inventory) return Natural is (Item.Used);

   function Name (Item : Inventory; Index : Positive) return String is
   begin
      if Index > Item.Used then
         return "";
      end if;

      return Item.Names (Index).Text (1 .. Item.Names (Index).Last);
   end Name;

   function Is_Discrete (Item : Inventory; Index : Positive) return Boolean is
   begin
      return Index <= Item.Used and then Item.Discrete (Index);
   end Is_Discrete;

   function Is_Software (Item : Inventory; Index : Positive) return Boolean is
   begin
      return Index <= Item.Used and then Item.Software (Index);
   end Is_Software;

   procedure Open
     (Item           : in out Context;
      From           : Inventory;
      Index          : Positive;
      Ready          : out Boolean;
      Allow_Software : Boolean := False)
   is
      pragma Unreferenced (From, Index, Allow_Software);
   begin
      Close (Item);
      Ready := False;
   end Open;

   procedure Close (Item : in out Context) is
   begin
      Item.Instance := System.Null_Address;
      Item.Physical := System.Null_Address;
      Item.Logical := System.Null_Address;
      Item.Queue := System.Null_Address;
      Item.Family := 0;
      Item.Shuffle_Subgroups := False;
      Item.Upload := 0;
      Item.Download := 0;
      Item.Fast := 0;
      Item.Shared := False;
      Item.Heap := 0;
      Item.Second := -1;
      Item.Second_Heap := 0;
      Item.Identity_Of := (others => <>);
   end Close;

   function Is_Open (Item : Context) return Boolean is (False);

   function Identity (Item : Context) return Device_Identity
   is (Item.Identity_Of);

   function Queue_Family (Item : Context) return Natural is (Item.Family);

   function Queue_Count (Item : Context) return Natural is (Item.Queues);

   function Shares_Memory (Item : Context) return Boolean is (Item.Shared);

   ------------------------
   -- Takes_Host_Memory --
   ------------------------

   --  Through the accessor rather than the field, because the accessor is
   --  what answers this question and a package reading its own private part
   --  around it would leave an operation nothing calls.
   function Takes_Host_Memory (Item : Context) return Boolean
   is (Item.Imports and then Shares_Memory (Item));

   ------------------------------
   -- Has_Matrix_Instruction --
   ------------------------------

   --  No device here, so no instruction on one either.
   function Has_Matrix_Instruction (Item : Context) return Boolean
   is (Item.Matrices);

   -------------------------------
   -- Has_Subgroup_Arithmetic --
   -------------------------------

   --  Nor any subgroup to reduce across.
   function Has_Subgroup_Arithmetic (Item : Context) return Boolean
   is (Item.Subgroups);

   function Has_Subgroup_Shuffle (Item : Context) return Boolean
   is (Item.Shuffle_Subgroups);

   --------------------------
   -- Has_Sized_Subgroups --
   --------------------------

   --  Nor a subgroup whose width it will set.
   function Has_Sized_Subgroups (Item : Context) return Boolean
   is (Item.Sized_Subgroups);

   function Has_Full_Subgroups (Item : Context; Width : Positive) return Boolean is
      use type Interfaces.Unsigned_64;
   begin
      return Width >= Item.Full_Subgroup_Least and then Width <= Item.Full_Subgroup_Most
        and then (Interfaces.Unsigned_64 (Width) and Interfaces.Unsigned_64 (Width - 1)) = 0;
   end Has_Full_Subgroups;


   ---------------------
   -- Has_Integer_Dot --
   ---------------------

   function Has_Integer_Dot (Item : Context) return Boolean
   is (Item.Integer_Dot);

   ---------------------
   -- Host_Alignment --
   ---------------------

   function Host_Alignment (Item : Context) return Interfaces.Unsigned_64
   is (Item.Import_To);

   --------------------------
   -- Plain_Memory_Kinds --
   --------------------------

   function Plain_Memory_Kinds (Item : Context) return Interfaces.Unsigned_32
   is (Item.Plain_Kinds);

   function Budget_Bytes (Item : Context) return Interfaces.Unsigned_64
   is (Item.Budget);

   function Memory_Bytes (Item : Context) return Interfaces.Unsigned_64
   is (Item.Heap);

   function Second_Kind (Item : Context) return Integer is (Item.Second);

   function Second_Memory_Bytes (Item : Context) return Interfaces.Unsigned_64
   is (Item.Second_Heap);

   function Storage_Limit (Item : Context) return Interfaces.Unsigned_64
   is (Item.Storage);

   function Storage_Alignment (Item : Context) return Interfaces.Unsigned_64
   is (Item.Aligned);

   function Timestamp_Period (Item : Context) return Float is (Item.Tick);

end Model_Runner.Platform.Device;
