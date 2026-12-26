with Interfaces.C;
package body Repair_Locks is
   package OS renames GNAT.OS_Lib;
   use type OS.File_Descriptor;
   use type Interfaces.C.int;
   --  Linux flock, compatible with the remaining /usr/bin/flock service steps.
   function Flock (FD, Operation : Interfaces.C.int) return Interfaces.C.int
     with Import, Convention => C, External_Name => "flock";
   Exclusive_Nonblocking : constant := 2 + 4;
   Would_Block : constant := 11;

   overriding procedure Finalize (Item : in out Guard) is
   begin
      if Item.FD /= OS.Invalid_FD then
         OS.Close (Item.FD);
         Item.FD := OS.Invalid_FD;
      end if;
   end Finalize;

   function Try_Acquire (Item : in out Guard; Path : String) return Boolean is
      OK : Boolean;
   begin
      if Item.FD /= OS.Invalid_FD then raise Program_Error; end if;
      Item.FD := OS.Open_Read_Write (Path, OS.Binary);
      if Item.FD = OS.Invalid_FD then
         Item.FD := OS.Create_New_File (Path, OS.Binary);
         if Item.FD = OS.Invalid_FD then
            Item.FD := OS.Open_Read_Write (Path, OS.Binary);
         end if;
      end if;
      if Item.FD = OS.Invalid_FD then raise Program_Error with "cannot open coordinator lock"; end if;
      OS.Set_Close_On_Exec (Item.FD, True, OK);
      if not OK then raise Program_Error with "cannot isolate coordinator lock"; end if;
      if Flock (Interfaces.C.int (Item.FD), Exclusive_Nonblocking) = 0 then return True; end if;
      if OS.Errno /= Would_Block then raise Program_Error with "cannot lock coordinator"; end if;
      Finalize (Item);
      return False;
   end Try_Acquire;
end Repair_Locks;
