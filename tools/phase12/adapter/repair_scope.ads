with Ada.Containers.Indefinite_Ordered_Sets;
with Ada.Real_Time;
with Driver_Support; use Driver_Support;

package Repair_Scope is
   package Sets is new Ada.Containers.Indefinite_Ordered_Sets (String);
   function Consumers (Project, Projects : String) return String;
   function Impact (Before, After : String; Changes : Sets.Set) return String;
   function Changed (Project, Target : String) return Sets.Set;
   function Preflight (Alr, Target : String; Changes : Sets.Set) return Integer;
   function Assess (Alr, Project, Compiler : String; Start : Ada.Real_Time.Time) return Integer;
end Repair_Scope;
