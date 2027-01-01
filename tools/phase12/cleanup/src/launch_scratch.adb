with Ada.Command_Line;
with Ada.Directories;
with Interfaces.C.Strings;
with System;

procedure Launch_Scratch is
   package CLI renames Ada.Command_Line;
   package CS renames Interfaces.C.Strings;
   function Exec (Path : CS.chars_ptr; Args : System.Address) return Integer
     with Import, Convention => C, External_Name => "execv";
   Root : constant String := Ada.Directories.Current_Directory;
   function S (Value : String) return CS.chars_ptr renames CS.New_String;
   --  Replace this process so cancellation reaches bubblewrap directly.
   Prefix : constant CS.chars_ptr_array :=
     [S ("/usr/bin/bwrap"), S ("--die-with-parent"), S ("--unshare-pid"),
      S ("--ro-bind"), S ("/"), S ("/"), S ("--bind"), S (Root), S (Root),
      S ("--proc"), S ("/proc"), S ("--dev"), S ("/dev"),
      S ("--size"), S ("6442450944"), S ("--tmpfs"), S ("/tmp"),
      S ("--setenv"), S ("TMPDIR"), S ("/tmp"),
      S ("--setenv"), S ("TMP"), S ("/tmp"),
      S ("--setenv"), S ("TEMP"), S ("/tmp"),
      S ("--setenv"), S ("XDG_CACHE_HOME"), S ("/tmp/cache"),
      S ("--chdir"), S (Root), S ("--")];
   use type Interfaces.C.size_t;
   Args : CS.chars_ptr_array (0 .. Prefix'Length + Interfaces.C.size_t (CLI.Argument_Count) - 1);
begin
   if Root = "/" or else Root = "/tmp" or else
     (Root'Length >= 5 and then Root (1 .. 5) = "/tmp/")
   then
      raise Program_Error with "run from a project outside /tmp";
   end if;
   Args (0 .. Prefix'Length - 1) := Prefix;
   for I in 2 .. CLI.Argument_Count loop
      Args (Prefix'Length + Interfaces.C.size_t (I - 2)) := S (CLI.Argument (I));
   end loop;
   Args (Args'Last) := CS.Null_Ptr;
   if Exec (Args (0), Args'Address) = -1 then
      raise Program_Error with "could not start bubblewrap";
   end if;
end Launch_Scratch;
