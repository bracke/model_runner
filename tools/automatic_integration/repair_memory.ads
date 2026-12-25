with Interfaces;

--  A recent refusal can defer planning. Only the live admission checks
--  can authorize execution, regardless of the contents of the hint.
package Repair_Memory is
   subtype Amount is Interfaces.Unsigned_64;
   procedure Remember (Root, Config, Profile : String; Required, Available : Amount);
   function Waiting (Root, Config, Profile : String) return Boolean;
   procedure Self_Test;
end Repair_Memory;
