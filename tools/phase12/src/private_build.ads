with Driver_Support; use Driver_Support;
package Private_Build is
   function Source return String;
   procedure Prepare;
   procedure Stage (Project : Positive);
   procedure Build (Params : String);
   procedure Copy (Name, Target : String);
   procedure Quiet (Program : String; Params : Args := []);
   procedure Expect (Program : String; Params : Args; Pattern : String; Reject : Boolean := False);
end Private_Build;
