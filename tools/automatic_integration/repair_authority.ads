with Interfaces;
with Quality_Manager.Storage.Schema;

package Repair_Authority is
   --  An independent operator may delegate isolated attempts for one immutable, already approved Improve task.
   --  No such delegation grants publication, protection or integration.
   function Allows
     (Path, Public_Key : String; Work : Quality_Manager.Storage.Schema.Work_Item;
      Maximum_Attempts : Positive; Through_Time : Interfaces.Unsigned_64) return Boolean;
end Repair_Authority;
