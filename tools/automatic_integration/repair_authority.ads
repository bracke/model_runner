with Repair_Projects;
with Interfaces;
with Quality_Manager.Storage.Schema;

package Repair_Authority is
   function Project_Number (Root : String) return Natural renames Repair_Projects.Project_Number;
   function Native_Id (Root : String) return String renames Repair_Projects.Native_Id;
   --  An independent operator may delegate isolated attempts for one immutable, already approved Improve task.
   --  No such delegation grants publication, protection or integration.
   function Ceiling
     (Path, Public_Key : String; Work : Quality_Manager.Storage.Schema.Work_Item;
      Maximum_Attempts : Positive; Through_Time : Interfaces.Unsigned_64;
      Low_Risk_Only : Boolean := False) return Natural;
   --  Zero on refusal. A renewed grant binds the previous completed batch and the unchanged batch size.
   function Allows
     (Path, Public_Key : String; Work : Quality_Manager.Storage.Schema.Work_Item;
      Maximum_Attempts : Positive; Through_Time : Interfaces.Unsigned_64;
      Low_Risk_Only : Boolean := False) return Boolean;
end Repair_Authority;
