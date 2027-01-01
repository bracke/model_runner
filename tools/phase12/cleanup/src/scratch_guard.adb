with Ada.Command_Line;
with Ada.Directories;
with Ada.Exceptions;
with Ada.Strings.Fixed;
with Ada.Strings.Unbounded;
with Ada.Containers.Vectors;
with Ada.Characters.Handling;
with Ada.Text_IO; use Ada.Text_IO;
with GNAT.Regpat;
with Interfaces; use Interfaces;
with System;
with Activity;
with Each_Entry;
with Launch_Scratch;

procedure Scratch_Guard is
   package CLI renames Ada.Command_Line;
   package D renames Ada.Directories;
   package U renames Ada.Strings.Unbounded;
   subtype Word is Unsigned_32;
   subtype Wide is Unsigned_64;
   subtype Seconds is Integer_64;
   Day : constant := 86_400;
   --  Linux UAPI struct statx (fixed offsets, including reserved tail).
   type Info is record
      Mask, Links, Owner : Word;
      Mode : Unsigned_16;
      Inode, Blocks, Mount : Wide;
      Changed, Modified : Seconds;
      Change_NS, Tail : Word;
   end record with Convention => C, Size => 2048;
   for Info use record
      Mask at 0 range 0 .. 31;
      Links at 16 range 0 .. 31;
      Owner at 20 range 0 .. 31;
      Mode at 28 range 0 .. 15;
      Inode at 32 range 0 .. 63;
      Blocks at 48 range 0 .. 63;
      Changed at 96 range 0 .. 63;
      Change_NS at 104 range 0 .. 31;
      Modified at 112 range 0 .. 63;
      Mount at 144 range 0 .. 63;
      Tail at 252 range 0 .. 31;
   end record;
   function Statx (FD : Integer; Name : String; Flags : Integer; Mask : Word;
                   Result : out Info) return Integer
     with Import, Convention => C, External_Name => "statx";
   function Openat (FD : Integer; Path : String; Flags : Integer) return Integer
     with Import, Convention => C, External_Name => "openat";
   function Unlinkat (FD : Integer; Name : String; Flags : Integer) return Integer
     with Import, Convention => C, External_Name => "unlinkat";
   function Close_FD (FD : Integer) return Integer
     with Import, Convention => C, External_Name => "close";
   function Lock (FD, Flags : Integer) return Integer
     with Import, Convention => C, External_Name => "flock";
   function User return Word with Import, Convention => C, External_Name => "geteuid";
   function Clock (Unused : System.Address := System.Null_Address) return Seconds
     with Import, Convention => C, External_Name => "time";
   UID : constant Word := User;
   Now : constant Seconds := Clock;
   Directory : constant := 16#4000#;
   Regular : constant := 16#8000#;
   Dir_Flags : constant := 16#B0000#; --  O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
   function Kind (Item : Info) return Unsigned_16 is (Item.Mode and 16#F000#);
   function Read (FD : Integer; Name : String; Item : out Info) return Boolean is
     (Statx (FD, Name & ASCII.NUL, (if Name = "" then 4096 else 256), 16#17FF#, Item) = 0
      and then (Item.Mask and 16#17CF#) = 16#17CF#);
   function Image (FD : Integer) return String is
     (Ada.Strings.Fixed.Trim (FD'Image, Ada.Strings.Left));
   function Path (FD : Integer) return String is ("/proc/self/fd/" & Image (FD));
   procedure Release (FD : Integer) is
   begin
      if Close_FD (FD) /= 0 then
         raise Program_Error with "close failed";
      end if;
   end Release;
   Builds : constant GNAT.Regpat.Pattern_Matcher := GNAT.Regpat.Compile
     ("^(ada-quality-stage-|model-runner-build-|phase12-|p12)[A-Za-z0-9._-]+$");
   Work : constant GNAT.Regpat.Pattern_Matcher := GNAT.Regpat.Compile
     ("^((audiolib-|videolib-|ada-dev-)[A-Za-z0-9._-]+|pv[A-Za-z0-9._-]*|" &
      "z([0-9]|lib-|final|fix|next|plan|prof[.]|release[.]|rev|s[0-9])[A-Za-z0-9._-]*)$");
   Protected_Name : constant GNAT.Regpat.Pattern_Matcher := GNAT.Regpat.Compile
     ("(backup|archive|cache|[.](git|hg|svn|bak|keep|orig|patch|diff|bundle|save|swp|rej)$|~$)");
   Output : constant GNAT.Regpat.Pattern_Matcher := GNAT.Regpat.Compile
     ("^[A-Za-z0-9_~-][A-Za-z0-9_.~-]*[.](o|ali|gcda|gcno|cswi|bexch|lexch|su)$");
   --  GPRbuild stores diagnostics and binder sources alongside the objects.
   --  Keep these files even when their sibling objects are disposable.
   Companion : constant GNAT.Regpat.Pattern_Matcher := GNAT.Regpat.Compile
     ("^(b__[A-Za-z0-9_-]+[.]ad[bs]|[A-Za-z0-9_.~-]+[.](stdout|stderr))$");
   function Reserved (Name : String) return Boolean is
     (GNAT.Regpat.Match (Protected_Name, Ada.Characters.Handling.To_Lower (Name)));
   type Entry_Info is record
      Name : U.Unbounded_String;
      Meta : Info;
   end record;
   package Lists is new Ada.Containers.Vectors (Positive, Entry_Info);
   Files, Dirs, Skips, Errors : Natural := 0;
   Bytes : Wide := 0;

   procedure Sweep (Root : String; Delete : Boolean; At_Time : Seconds) is
      Base : constant Integer := Openat (-100, Root & ASCII.NUL, Dir_Flags);
      Base_Info : Info;
      Last_Check : Seconds := 0;
      procedure Candidate (Name : String) is
         Age : constant Seconds :=
           (if GNAT.Regpat.Match (Builds, Name) then Day
            elsif GNAT.Regpat.Match (Work, Name) then 3 * Day else 0);
         Before : constant Wide := Bytes;
         Old_Files : constant Natural := Files;
         Old_Dirs : constant Natural := Dirs;
         function In_Use return Boolean is
         begin
            if Delete and then Clock /= Last_Check then
               Last_Check := Clock;
               Activity.Refresh (Root, Walking => True);
            end if;
            return Activity.Busy (Name);
         end In_Use;
         function Eligible (Item : Info) return Boolean is
           (Item.Owner = UID and then Item.Mount = Base_Info.Mount and then
            Seconds'Max (Item.Changed, Item.Modified) <= At_Time - Age);

         procedure Visit (Parent : Integer; Leaf : String; Depth : Natural; In_Obj : Boolean) is
            Meta, Current : Info;
            FD : Integer;
            Children : Lists.Vector;
            Safe : Boolean := True;
            Empty : Boolean := True;
            Objects : constant Boolean := In_Obj or else Leaf = "obj" or else Leaf = "objects";
            procedure Collect (Part : String) is
               Child : Info;
            begin
               Empty := False;
               if not Safe then
                  return;
               elsif Reserved (Part) or else not Read (FD, Part, Child) or else
                 not Eligible (Child) or else Natural (Children.Length) >= 100_000
               then
                  Safe := False;
               elsif Kind (Child) = Directory or else
                 (Kind (Child) = Regular and then Child.Links = 1 and then
                  (Objects or else Age = Day) and then GNAT.Regpat.Match (Output, Part))
               then
                  Children.Append (Entry_Info'(U.To_Unbounded_String (Part), Child));
               elsif Kind (Child) /= Regular or else
                 (Objects and then not GNAT.Regpat.Match (Companion, Part))
               then
                  Safe := False;
               end if;
            end Collect;
         begin
            if Depth > 12 or else not Read (Parent, Leaf, Meta) or else
              Kind (Meta) /= Directory or else not Eligible (Meta)
            then
               return;
            end if;
            FD := Openat (Parent, Leaf & ASCII.NUL, Dir_Flags);
            if FD < 0 then
               Skips := Skips + 1;
               return;
            end if;
            begin
               if Read (FD, "", Current) and then Current = Meta and then Lock (FD, 6) = 0 then
                  Each_Entry (Path (FD), Collect'Access);
                  if Safe and then Read (Parent, Leaf, Current) and then Current = Meta then
                     for Child of Children loop
                        declare
                           Part : constant String := U.To_String (Child.Name);
                        begin
                           if Read (FD, Part, Current) and then Current = Child.Meta then
                              if Kind (Current) = Directory then
                                 Visit (FD, Part, Depth + 1, Objects);
                              elsif In_Use then
                                 Skips := Skips + 1;
                                 exit;
                              elsif not Delete or else
                                (Read (FD, Part, Current) and then Current = Child.Meta and then
                                 Unlinkat (FD, Part & ASCII.NUL, 0) = 0)
                              then
                                 Files := Files + 1;
                                 Bytes := Bytes + Child.Meta.Blocks * 512;
                              else
                                 Errors := Errors + 1;
                              end if;
                           end if;
                        end;
                     end loop;
                     if (Empty or else Files > Old_Files or else Dirs > Old_Dirs)
                       and then (Objects or else (Age = Day and Depth = 0))
                       and then not In_Use and then Read (Parent, Leaf, Current)
                       and then Current.Inode = Meta.Inode and then Current.Mount = Meta.Mount
                       and then (if Delete then Unlinkat (Parent, Leaf & ASCII.NUL, 512) = 0 else Empty)
                     then
                        Dirs := Dirs + 1;
                     end if;
                  else
                     Skips := Skips + 1;
                  end if;
               else
                  Skips := Skips + 1;
               end if;
            exception
               when others =>
                  Release (FD);
                  raise;
            end;
            Release (FD);
         end Visit;
      begin
         if Age = 0 then
            return;
         elsif Reserved (Name) or else Activity.Busy (Name) then
            Skips := Skips + 1;
            return;
         end if;
         Visit (Base, Name, 0, False);
         if Old_Files /= Files or else Old_Dirs /= Dirs then
            Put_Line ((if Delete then "removed " else "eligible ") & Root & "/" & Name &
                      " files=" & Image (Files - Old_Files) & " dirs=" & Image (Dirs - Old_Dirs) &
                      " allocated_bytes=" & Wide'Image (Bytes - Before));
         end if;
      exception
         when E : others =>
            Errors := Errors + 1;
            Put_Line (Standard_Error, Name & " " & Ada.Exceptions.Exception_Name (E));
      end Candidate;
   begin
      if Base < 0 or else not Read (Base, "", Base_Info) then
         raise Program_Error with "cannot inspect scratch filesystem";
      end if;
      Activity.Refresh (Root);
      Each_Entry (Path (Base), Candidate'Access);
      Release (Base);
   end Sweep;

   procedure Self_Test is separate;
begin
   if UID = 0 then
      raise Program_Error with "run as an unprivileged user";
   elsif CLI.Argument_Count >= 2 and then CLI.Argument (1) = "run" then
      Launch_Scratch;
   elsif CLI.Argument_Count = 1 and then CLI.Argument (1) = "--self-test" then
      Self_Test;
   elsif CLI.Argument_Count = 1 and then CLI.Argument (1) in "--check" | "--clean" then
      Sweep ("/tmp", CLI.Argument (1) = "--clean", Now);
      Put_Line (CLI.Argument (1) & " files=" & Image (Files) & " dirs=" & Image (Dirs) &
                " allocated_bytes=" & Bytes'Image & " protected_or_busy=" & Image (Skips) &
                " errors=" & Image (Errors));
      if Errors > 0 then
         CLI.Set_Exit_Status (CLI.Failure);
      end if;
   else
      raise Program_Error with "usage: scratch_guard --check | --clean | --self-test | run PROGRAM [ARG ...]";
   end if;
exception
   when E : others =>
      Put_Line (Standard_Error, Ada.Exceptions.Exception_Information (E));
      CLI.Set_Exit_Status (CLI.Failure);
end Scratch_Guard;
