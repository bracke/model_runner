with GNAT.OS_Lib;
package body Pipelines is
   package OS renames GNAT.OS_Lib;
   function Dup2 (Old, New_FD : Integer) return Integer with Import, Convention => C, External_Name => "dup2";
   procedure Input (File : String) is
      Fd : constant OS.File_Descriptor := OS.Open_Read (File, OS.Binary);
   begin
      Require (Dup2 (Integer (Fd), 0) = 0, "cannot redirect input");
      OS.Close (Fd);
   end Input;

   procedure Redirect_Output (Fd : Integer) is
   begin
      Require (Dup2 (Fd, 1) = 1, "cannot redirect output");
   end Redirect_Output;

   procedure Pipe (Producer : String; Left : Args; Consumer : String; Right : Args) is
      type Pair is array (0 .. 1) of Integer with Convention => C;
      function Open_Pipe (Ends : out Pair) return Integer with Import, Convention => C, External_Name => "pipe";
      function Fork return Integer with Import, Convention => C, External_Name => "fork";
      function Wait (Pid : Integer; Code : out Integer; Flags : Integer) return Integer
        with Import, Convention => C, External_Name => "waitpid";
      procedure Finish (Code : Integer) with Import, Convention => C, External_Name => "_exit", No_Return;
      Fds : Pair;
      First, Second, A, B : Integer;
      procedure Close is
      begin
         for File of Fds loop
            OS.Close (OS.File_Descriptor (File));
         end loop;
      end Close;
      function Child (Side : Natural; Name : String; Params : Args) return Integer is
         Pid : constant Integer := Fork;
      begin
         if Pid /= 0 then
            return Pid;
         end if;
         begin
            Require (Dup2 (Fds (Side), Side) = Side, "pipe redirect");
            Close;
            Finish (if Status (Name, Params) = 0 then 0 else 1);
         exception
            when others => Finish (1);
         end;
      end Child;
   begin
      Require (Open_Pipe (Fds) = 0, "pipe failed");
      First := Child (1, Producer, Left);
      Second := (if First > 0 then Child (0, Consumer, Right) else -1);
      Close;
      Require (First > 0 and then Wait (First, A, 0) = First, "producer unavailable");
      Require (Second > 0 and then Wait (Second, B, 0) = Second, "consumer unavailable");
      Require (A = 0 and B = 0, "pipeline failed: " & Producer & " to " & Consumer);
   end Pipe;
end Pipelines;
