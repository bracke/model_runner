with Driver_Support; use Driver_Support;
package Repair_Staging is
   function Exclusions return Args;
   procedure Dependencies (Crate : String; Visit : access procedure (Path : String));
   function Configure (Home, Scratch : String) return String;
   procedure Stage (Project, Workspace, Scratch : String);
end Repair_Staging;
