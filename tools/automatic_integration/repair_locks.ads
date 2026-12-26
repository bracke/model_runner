with Ada.Finalization;
private with GNAT.OS_Lib;
package Repair_Locks is
   type Guard is limited private;
   --  False means another coordinator holds the lock. Other errors fail closed.
   function Try_Acquire (Item : in out Guard; Path : String) return Boolean;
private
   type Guard is new Ada.Finalization.Limited_Controlled with record
      FD : GNAT.OS_Lib.File_Descriptor := GNAT.OS_Lib.Invalid_FD;
   end record;
   overriding procedure Finalize (Item : in out Guard);
end Repair_Locks;
