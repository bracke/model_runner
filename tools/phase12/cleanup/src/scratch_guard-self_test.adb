separate (Scratch_Guard)
procedure Self_Test is
   Root : constant String := "/tmp/runtime/scratch-guard-test";
   F : File_Type;
   function Symlink (Target, Name : String) return Integer
     with Import, Convention => C, External_Name => "symlink";
   function Hardlink (Target, Name : String) return Integer
     with Import, Convention => C, External_Name => "link";
   procedure Make (Name : String) is
   begin
      D.Create_Path (D.Containing_Directory (Root & "/" & Name));
      Create (F, Out_File, Root & "/" & Name);
      Put_Line (F, "fixture");
      Close (F);
   end Make;
   function Present (Name : String) return Boolean is (D.Exists (Root & "/" & Name));
   Build : constant String := "model-runner-build-test/obj/test.o";
   Dev : constant String := "ada-dev-test/obj/main.ali";
   Active : constant String := "ada-dev-active/obj/main.o";
   Hold : Integer;
begin
   D.Create_Directory (Root, "mode=700");
   Make (Build);
   Make (Dev);
   Make ("ada-dev-test/obj/b__main.adb");
   Make ("ada-dev-test/obj/main.adb.stderr");
   Make ("ada-dev-test/main.adb");
   Make ("pvtest/.git");
   Make ("pvtest/obj/file.o");
   Make ("p12backup/obj/file.o");
   Make ("z100/obj/keep.adb");
   Make ("z100/obj/file.o");
   Make ("z101/obj/file.o");
   Make ("unrelated/obj/file.o");
   Make ("p12locked/obj/file.o");
   Make (Active);
   pragma Assert (Symlink (Root & "/unrelated" & ASCII.NUL, Root & "/p12link" & ASCII.NUL) = 0);
   pragma Assert (Hardlink (Root & "/z101/obj/file.o" & ASCII.NUL, Root & "/copy" & ASCII.NUL) = 0);
   Hold := Openat (-100, Root & "/p12locked" & ASCII.NUL, Dir_Flags);
   pragma Assert (Hold >= 0 and then Lock (Hold, 6) = 0);
   Sweep (Root, True, Now + Day - 1);
   pragma Assert (Files = 0 and Present (Build));
   Sweep (Root, False, Now + Day + 3600);
   pragma Assert (Files = 1 and Present (Build));
   Sweep (Root, True, Now + 3 * Day - 1);
   pragma Assert (not Present (Build) and Present (Dev));
   --  An open descriptor protects the whole workspace until it closes.
   Open (F, In_File, Root & "/" & Active);
   Sweep (Root, True, Now + 3 * Day + 3600);
   pragma Assert (Activity.Busy ("ada-dev-active") and Present (Active));
   Close (F);
   Sweep (Root, True, Now + 3 * Day + 3600);
   pragma Assert (not Present (Active));
   pragma Assert (not Present (Dev) and Present ("ada-dev-test/main.adb"));
   pragma Assert (Present ("ada-dev-test/obj/b__main.adb") and Present ("ada-dev-test/obj/main.adb.stderr"));
   pragma Assert (Present ("pvtest/obj/file.o") and Present ("p12backup/obj/file.o"));
   pragma Assert (Present ("z100/obj/file.o") and Present ("z101/obj/file.o"));
   pragma Assert (Present ("unrelated/obj/file.o") and Present ("p12locked/obj/file.o"));
   pragma Assert (Errors = 0);
   Release (Hold);
   D.Delete_File (Root & "/p12link");
   D.Delete_Tree (Root);
   Put_Line ("scratch guard tests passed");
end Self_Test;
