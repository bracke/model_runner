package Repair_Projects is
   function Project_Number (Root : String) return Natural;
   function Native_Id (Root : String) return String;
   function Quality_Source (Path : String; Documentation : Boolean) return Boolean;
   function Includes_Unit (Roots, Path : String) return Boolean;
   function Quality_Subset (Roots, Available : String) return Boolean;
   function Paths (Project : Natural; Documentation : Boolean) return String;
   function Write_Roots (Project : Positive) return String;
end Repair_Projects;
