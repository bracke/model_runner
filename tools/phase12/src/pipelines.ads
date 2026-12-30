with Driver_Support; use Driver_Support;

package Pipelines is
   --  Connect stdout to stdin without an intermediate file. Check both exit codes.
   procedure Pipe (Producer : String; Left : Args; Consumer : String; Right : Args);
   procedure Input (File : String);
   procedure Redirect_Output (Fd : Integer);
end Pipelines;
