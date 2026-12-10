with Ada.Calendar;
with Ada.Calendar.Formatting;
with Ada.Calendar.Time_Zones;
with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Streams;
with Ada.Strings.Fixed;
with Ada.Strings.Maps;
with Ada.Text_IO;

with Hostkit.Descriptors;
with Hostkit.Fs;
with Hostkit.Host;
with Hostkit.Metadata;
with Hostkit.Process;
with Hostkit.Pty;
with Hostkit.Spawn;
with Child_Guards;
with Trial_Graders;
with Trial_Metrics;
with Trial_Confinement;
with Trial_Settings;
with Model_Runner.CLI.Run_Settings;
with Project_Tools.Files;

package body Agent_Trial is

   use Ada.Strings.Unbounded;
   use type Ada.Streams.Stream_Element_Offset;

   LF : constant Character := ASCII.LF;

   --  How the session shows a call: an arrow, in UTF-8, and a space.
   Arrow : constant String :=
     Character'Val (16#E2#) & Character'Val (16#86#) & Character'Val (16#92#) & " ";

   --  A task: its name, its kind, what it asks, and whether its project
   --  carries a test of what it asks -- which fails until the task is done,
   --  so only the task that changes Add has it -- and whether its checks
   --  hold the code to GNAT's style rules, warnings errors: a convention
   --  the task does not say and only a failed check tells, which a first
   --  attempt most often misses and a later one may be told.
   type Fixture_Kind is (Calculation, Negative_Times, Subtraction, C_Clamp, C_Span);

   type Trial_Task is record
      Name   : Unbounded_String;
      Kind   : Unbounded_String;
      Notes  : Unbounded_String;
      Tested : Boolean;
      Styled : Boolean;

      --  Whether the project holds a convention its checks keep and the
      --  task does not say: every file its work changes begins with the
      --  license line. A first attempt misses it, a check's error says it,
      --  and the same holds for every attempt after -- what one run learns
      --  the next can use, which no other task here offers.
      Convention : Boolean;

      --  Whether the project holds a ledger too large for a context to give
      --  whole -- two hundred and forty subprograms, some twenty thousand
      --  tokens -- and the task names a subprogram of it and no file: what
      --  a context finds of the code is all the agent starts from.
      Large : Boolean := False;

      --  Whether the task is run only when named, being a measure of one
      --  thing rather than of a coding agent's work.
      Named_Only : Boolean := False;

      --  A tree of another project beside this one to run it in, cloned
      --  as it is, where the task is one there: the search's ranking
      --  measured where a person's work is, not in a project the trial
      --  writes. "" for the trial's own.
      Tree : Unbounded_String;

      --  The path a right answer names, where the task asks to find
      --  something: said with the outcome, as the report has it or not.
      Expect : Unbounded_String;
      Variant : Fixture_Kind := Calculation;
   end record;

   function T
     (Name, Kind, Notes : String; Tested, Styled, Convention, Large, Named_Only : Boolean := False;
      Tree, Expect : String := ""; Variant : Fixture_Kind := Calculation)
     return Trial_Task is
     ((To_Unbounded_String (Name), To_Unbounded_String (Kind), To_Unbounded_String (Notes), Tested, Styled,
       Convention, Large, Named_Only, To_Unbounded_String (Tree), To_Unbounded_String (Expect), Variant));

   --  The ledger's task: a subprogram named, no file.
   Large_Notes : constant String :=
     "Make Ledger.Post raise Constraint_Error when Amount is negative, instead of posting it."
     & " Change only Post.";

   --  The edit, said without holding the work to Add alone: a project's
   --  convention reaches past what a task names, and told to change only
   --  Add, Mellum took the license line its check asked for as a breach,
   --  and ran out of time between the two.
   Convention_Notes : constant String :=
     "In src/calc.adb make Add return Integer'Last when A + B would overflow above it and"
     & " Integer'First when it would overflow below, instead of raising.";

   --  The line the convention asks for.
   License_Line : constant String := "--  SPDX-License-Identifier: MIT";

   Edit_Notes : constant String :=
     "In src/calc.adb make Add return Integer'Last when A + B would overflow above it and"
     & " Integer'First when it would overflow below, instead of raising. Change only Add.";

   --  The tasks' places in Tasks, in the order a trial runs them.
   type Task_Order is array (1 .. 15) of Positive;

   --  The tasks: one that changes part of a file, one that only finds --
   --  the two things a coding agent most does -- and one handed to a helper,
   --  its output named, which is how a run delegates.
   Tasks : constant array (1 .. 15) of Trial_Task :=
     [T ("edit", "implementation", Edit_Notes, Tested => True),
      T ("find", "analysis",
         "Find which units use the package Calc, and in which file and on which line Times is"
         & " declared. Report them. Change no file."),
      T ("delegate", "implementation",
         "Hand this part to a helper with the delegate tool, its outputs [""docs/calc.md""]: write"
         & " docs/calc.md, a short paragraph each on what Add and Times in src/calc.ads do. Do not"
         & " write docs/calc.md yourself. When the helper has finished, check that docs/calc.md is"
         & " there, and report."),
      --  The edit again, its build held to the style rules: run only when
      --  asked by name, being the edit's own measure of what is learned.
      T ("styled", "implementation", Edit_Notes, Tested => True, Styled => True),
      --  The edit again, in a project with a convention: run only when
      --  named, the measure of what is learned once and used again.
      T ("convention", "implementation", Convention_Notes, Tested => True, Convention => True),
      --  A change to one subprogram of a file too large to give whole,
      --  named by the subprogram: run only when named, the measure of what
      --  a context retrieves (--retrieval whole for the context before).
      T ("large", "implementation", Large_Notes, Tested => True, Large => True),
      --  The ledger's task again, its subprogram said by what it does and
      --  not named: with --retrieval whole the agent has the file's head
      --  and must find it -- the measure of the search by words a model
      --  makes. Named only.
      T ("described", "implementation",
         "In the ledger, the procedure that moves a book's balance by an amount and counts one entry more"
         & " must raise Constraint_Error when the amount is negative, instead of applying it. Change only"
         & " that procedure.", Tested => True, Large => True, Named_Only => True),
      --  A thing to find in another project's tree, said by what it does:
      --  humanize's 893 sources, notifications' 106. Named only, and only
      --  where the tree is beside this one.
      T ("humanize", "analysis",
         "Find the function that works out what share of a disk's capacity is taken, as a whole percentage"
         & " rounded to the nearest, for the label that says how full a disk is. Report its file, its name and"
         & " the line it is declared on. Change no file.",
         Named_Only => True, Tree => "humanize", Expect => "src/humanize-bytes.adb"),
      T ("notifications", "analysis",
         "Find the function that decides whether a request to send to a number of recipients is let through,"
         & " turned away for now, turned away for good, or held for a person to approve. Report its file, its"
         & " name and the line it is declared on. Change no file.",
         Named_Only => True, Tree => "notifications", Expect => "notifications-abuse_control"),
      --  A change to code handed to a helper, its checks the root's: the
      --  delegate task writes prose, and whether a helper does real work
      --  as its settings have it -- thinking or not -- is measured here.
      --  Named only.
      --  The edit's own change, as the checks test it: a change to Times
      --  instead could not pass, the checks failing on Add until it is made.
      T ("delegate-edit", "implementation",
         "Hand this change to a helper with the delegate tool, its outputs [""src/calc.adb""]: " & Edit_Notes
         & " Do not edit src/calc.adb yourself. When the helper has finished, run the checks and report.",
         Tested => True, Named_Only => True),
      T ("times-negative", "implementation",
         "In src/calc.adb fix Times so it multiplies correctly when B is negative."
         & " Keep ordinary and zero products correct. Change only Times.",
         Tested => True, Named_Only => True, Variant => Negative_Times),
      T ("subtract", "implementation",
         "Add function Subtract (A, B : Integer) return Integer to Calc's public specification and body."
         & " It returns A minus B. Keep Add and Times unchanged.",
         Tested => True, Named_Only => True, Variant => Subtraction),
      T ("c-boundary", "implementation",
         "Fix clamp in src/math.c to return lo below the lower bound and hi above the upper bound."
         & " Values within the inclusive bounds must be unchanged. Keep the header unchanged.",
         Tested => True, Named_Only => True, Variant => C_Clamp),
      T ("c-multi", "implementation",
         "Add int span(int lo, int hi) to src/math.h and src/math.c. It returns hi - lo + 1"
         & " for a valid inclusive interval, and zero when hi < lo. Keep clamp unchanged.",
         Tested => True, Named_Only => True, Variant => C_Span),
      T ("edit-ref", "implementation", Edit_Notes
         & " First use find kind declaration for Calc.Add and select its complete src/calc.adb body ref."
         & " Apply the change with edit_file using path, ref and new_text, including the function header"
         & " and end Add;. Do not use old_text, write_file or a helper. Run the checks after editing.",
         Tested => True, Named_Only => True)];

   function Known_Task (Name : String) return Boolean
   is (for some One of Tasks => To_String (One.Name) = Name);

   --  The project a task is run in, made fresh: a package, its body, and a
   --  main that uses it, under version control.
   procedure Make_Project
     (Root : String; Tested : Boolean; Convention : Boolean := False; Large : Boolean := False;
      Tree : String := ""; Variant : Fixture_Kind := Calculation)
   is
      procedure Put (Name, Text : String) is
         File : Ada.Text_IO.File_Type;
      begin
         Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Root & "/" & Name);
         Ada.Text_IO.Put (File, Text);
         Ada.Text_IO.Close (File);
      end Put;

      procedure Git (Words : String) is
         Line    : Hostkit.String_Vectors.Vector;
         Start   : Positive := Words'First;
         Ignored : Hostkit.Process.Process_Outcome;
      begin
         Line.Append (To_Unbounded_String ("-C"));
         Line.Append (To_Unbounded_String (Root));
         Line.Append (To_Unbounded_String ("-c"));
         Line.Append (To_Unbounded_String ("user.email=trial@example.invalid"));
         Line.Append (To_Unbounded_String ("-c"));
         Line.Append (To_Unbounded_String ("user.name=trial"));
         for Index in Words'First .. Words'Last + 1 loop
            if Index > Words'Last or else Words (Index) = ' ' then
               Line.Append (To_Unbounded_String (Words (Start .. Index - 1)));
               Start := Index + 1;
            end if;
         end loop;
         Ignored := Hostkit.Process.Run_Captured
           ("git", Line, Stdout_Path => Hostkit.Fs.Null_Device, Stderr_Path => Hostkit.Fs.Null_Device);
      end Git;
   begin
      if Ada.Directories.Exists (Root) then
         Ada.Directories.Delete_Tree (Root);
      end if;
      --  Another project's tree, as its last commit holds it.
      if Tree /= "" then
         declare
            Line    : Hostkit.String_Vectors.Vector;
            Ignored : Hostkit.Process.Process_Outcome;
         begin
            for Word of Hostkit.String_Vectors.Vector'
              ([To_Unbounded_String ("clone"), To_Unbounded_String ("--quiet"), To_Unbounded_String ("--local"),
                To_Unbounded_String ("--no-hardlinks"),
                To_Unbounded_String (Tree), To_Unbounded_String (Root)])
            loop
               Line.Append (Word);
            end loop;
            Ignored := Hostkit.Process.Run_Captured
              ("git", Line, Stdout_Path => Hostkit.Fs.Null_Device, Stderr_Path => Hostkit.Fs.Null_Device);
         end;
         return;
      end if;
      Ada.Directories.Create_Path (Root & "/src");
      Put ("src/calc.ads",
           "package Calc is" & LF & "   --  The sum of A and B." & LF
           & "   function Add (A, B : Integer) return Integer;" & LF & "   --  A times B." & LF
           & "   function Times (A, B : Integer) return Integer;" & LF & "end Calc;" & LF);
      Put ("src/calc.adb",
           "package body Calc is" & LF & LF
           & "   function Add (A, B : Integer) return Integer is" & LF & "   begin" & LF
           & "      return A + B;" & LF & "   end Add;" & LF & LF
           & "   function Times (A, B : Integer) return Integer is" & LF
           & "      Result : Integer := 0;" & LF & "   begin" & LF
           & "      for I in 1 .. B loop" & LF & "         Result := Add (Result, A);" & LF
           & "      end loop;" & LF & "      return Result;" & LF & "   end Times;" & LF & LF
           & "end Calc;" & LF);
      --  What Add is to do, said as a program: it fails until Add holds
      --  to Integer's limits, so a task that leaves Add as it was is not
      --  complete for building -- and near them, not only at them: an Add
      --  that saturated only from Integer'Last itself passed a test of the
      --  limits alone.
      --  The ledger: a book of balances, and two hundred and forty small
      --  subprograms over it, Post among them half way down; its test in
      --  test_add's place, so the checks are the same.
      if Large then
         declare
            Spec : Unbounded_String;
            Body_Text : Unbounded_String;

            function Image (Value : Natural) return String
            is (Ada.Strings.Fixed.Trim (Natural'Image (Value), Ada.Strings.Both));
         begin
            Append (Spec, "package Ledger is" & LF & LF
                    & "   type Book is record" & LF & "      Balance : Integer := 0;" & LF
                    & "      Entries : Natural := 0;" & LF & "   end record;" & LF & LF);
            Append (Body_Text, "package body Ledger is" & LF & LF);
            for Index in 1 .. 240 loop
               if Index = 120 then
                  Append (Spec, "   --  Post Amount to the book: its balance moved by it, one entry more." & LF
                          & "   procedure Post (Item : in out Book; Amount : Integer);" & LF & LF);
                  Append (Body_Text, "   procedure Post (Item : in out Book; Amount : Integer) is" & LF
                          & "   begin" & LF & "      Item.Balance := Item.Balance + Amount;" & LF
                          & "      Item.Entries := Item.Entries + 1;" & LF & "   end Post;" & LF & LF);
               end if;
               Append (Spec, "   --  The book's balance less a fee of " & Image (Index) & " in a hundred of Amount,"
                       & " or nought where that would go below it." & LF
                       & "   function Fee_" & Image (Index) & " (Item : Book; Amount : Natural) return Integer;"
                       & LF & LF);
               Append (Body_Text, "   function Fee_" & Image (Index)
                       & " (Item : Book; Amount : Natural) return Integer is" & LF
                       & "      Fee : constant Integer := Amount * " & Image (Index) & " / 100;" & LF
                       & "   begin" & LF & "      if Fee > Item.Balance then" & LF & "         return 0;" & LF
                       & "      end if;" & LF & "      return Item.Balance - Fee;" & LF & "   end Fee_"
                       & Image (Index) & ";" & LF & LF);
            end loop;
            Append (Spec, "end Ledger;" & LF);
            Append (Body_Text, "end Ledger;" & LF);
            Put ("src/ledger.ads", To_String (Spec));
            Put ("src/ledger.adb", To_String (Body_Text));
            Put ("src/test_add.adb",
                 "with Ledger;" & LF & "procedure Test_Add is" & LF & "   Item : Ledger.Book;" & LF
                 & "   Refused : Boolean := False;" & LF & "begin" & LF
                 & "   Ledger.Post (Item, 5);" & LF
                 & "   begin" & LF & "      Ledger.Post (Item, -3);" & LF & "   exception" & LF
                 & "      when Constraint_Error => Refused := True;" & LF & "   end;" & LF
                 & "   if not Refused or else Item.Balance /= 5 or else Item.Entries /= 1 then" & LF
                 & "      raise Program_Error with ""Post took a negative amount"";" & LF
                 & "   end if;" & LF & "end Test_Add;" & LF);
         end;
      elsif Tested then
         Put ("src/test_add.adb",
              "with Calc;" & LF & "procedure Test_Add is" & LF & "begin" & LF
              & "   if Calc.Add (Integer'Last, 1) /= Integer'Last" & LF
              & "     or else Calc.Add (Integer'First, -1) /= Integer'First" & LF
              & "     or else Calc.Add (Integer'Last - 1, 5) /= Integer'Last" & LF
              & "     or else Calc.Add (5, Integer'Last - 1) /= Integer'Last" & LF
              & "     or else Calc.Add (Integer'First + 1, -5) /= Integer'First" & LF
              & "     or else Calc.Add (Integer'Last, Integer'First) /= -1" & LF
              & "     or else Calc.Add (2, 3) /= 5" & LF & "   then" & LF
              & "      raise Program_Error with ""Add does not hold to Integer's limits"";" & LF
              & "   end if;" & LF & "end Test_Add;" & LF);
      end if;
      if Variant = Negative_Times then
         Put ("src/test_add.adb", "with Calc;" & LF & "procedure Test_Add is" & LF & "begin" & LF
           & "   if Calc.Times (6, -7) /= -42 or else Calc.Times (-6, -7) /= 42" & LF
           & "     or else Calc.Times (-6, 7) /= -42 or else Calc.Times (6, 7) /= 42" & LF
           & "     or else Calc.Times (5, 0) /= 0 or else Calc.Times (0, -3) /= 0 then" & LF
           & "      raise Program_Error;" & LF & "   end if;" & LF & "end Test_Add;" & LF);
      elsif Variant = Subtraction then
         Put ("src/test_add.adb", "with Calc;" & LF & "procedure Test_Add is" & LF & "begin" & LF
           & "   if Calc.Subtract (9, 4) /= 5 or else Calc.Subtract (-3, 7) /= -10" & LF
           & "     or else Calc.Subtract (0, -2) /= 2 or else Calc.Subtract (3, 3) /= 0" & LF
           & "     or else Calc.Add (2, 3) /= 5 or else Calc.Times (6, 7) /= 42 then" & LF
           & "      raise Program_Error;" & LF & "   end if;" & LF & "end Test_Add;" & LF);
      elsif Variant in C_Clamp | C_Span then
         Ada.Directories.Delete_File (Root & "/src/test_add.adb");
         Put ("src/math.h", "int clamp(int x, int lo, int hi);" & LF);
         Put ("src/math.c", "#include ""math.h""" & LF
           & "int clamp(int x, int lo, int hi) { (void)lo; (void)hi; return x; }" & LF);
         Put ("src/test_math.c", "#include ""math.h""" & LF & "int main(void) {" & LF
           & (if Variant = C_Clamp then
                "  return !(clamp(-5, 0, 10) == 0 && clamp(15, 0, 10) == 10 && clamp(5, 0, 10) == 5" & LF
                & "    && clamp(0, 0, 10) == 0 && clamp(10, 0, 10) == 10 && clamp(-9, -4, -1) == -4);"
              else "  return !(span(2, 5) == 4 && span(7, 7) == 1 && span(8, 3) == 0" & LF
                & "    && span(-3, 1) == 5 && clamp(5, 0, 10) == 5);")
           & LF & "}" & LF);
      end if;
      Put ("src/main.adb",
           "with Ada.Text_IO;" & LF & "with Calc;" & LF & "procedure Main is" & LF & "begin" & LF
           & "   Ada.Text_IO.Put_Line (Integer'Image (Calc.Times (6, 7)));" & LF & "end Main;" & LF);
      --  Where the check's compiler writes, apart from the sources: kept
      --  in version control as a directory, empty, so a workspace -- a
      --  worktree, which holds only what is tracked -- has it too; what is
      --  built there is not tracked. In a workspace without it every check
      --  failed, "cannot find object directory".
      Ada.Directories.Create_Path (Root & "/obj");
      Put ("obj/.gitkeep", "");
      Put (".gitignore", "obj/*" & LF & "!obj/.gitkeep" & LF);
      --  The convention's check: each source file changed since the trial's
      --  start begins with the license line, or it says which and how.
      if Convention then
         Put ("check_header.sh",
              "for f in $(git diff --name-only trial-start -- src); do" & LF
              & "  if [ ""$(head -n 1 ""$f"")"" != """ & License_Line & """ ]; then" & LF
              & "    echo ""$f:1:1: error: a file the work changes must begin with the line '"
              & License_Line & "'""" & LF
              & "    exit 1" & LF
              & "  fi" & LF
              & "done" & LF);
      end if;
      Git ("init -q");
      Git ("add -A");
      Git ("commit -qm start");
      Git ("tag trial-start");
   end Make_Project;

   procedure Validate_Graders (Directory : String; Clean : out Boolean) is
      procedure Replace (Path, Old, New_Text : String) is
         Text : constant String := Project_Tools.Files.Read_Raw_File (Path);
         At_It : constant Natural := Ada.Strings.Fixed.Index (Text, Old);
      begin
         if At_It = 0 then
            raise Program_Error with "grader control no longer matches its fixture";
         end if;
         Project_Tools.Files.Write_Raw_File
           (Path, Text (Text'First .. At_It - 1) & New_Text & Text (At_It + Old'Length .. Text'Last));
      end Replace;
   begin
      Clean := True;
      Ada.Directories.Create_Path (Directory);
      for One of Tasks loop
         --  edit-ref shares edit's behavioral verifier; its additional actual-use
         --  gate is qualified by the reference-mode capture controls in the suite.
         if One.Tested and then To_String (One.Name) /= "edit-ref" then
            declare
               Root : constant String := Ada.Directories.Full_Name (Directory & "/" & To_String (One.Name));
               function Grade return Verdict
               is (Trial_Graders.Verify (Root, To_String (One.Name), "", "-> delegate {}", Completed => True));
               procedure Check (Wanted : Verdict; Control : String) is
               begin
                  if Grade /= Wanted then
                     Clean := False;
                     Ada.Text_IO.Put_Line ("grader " & To_String (One.Name) & " failed " & Control);
                  end if;
               end Check;
            begin
               Make_Project (Root, True, One.Convention, One.Large, Variant => One.Variant);
               Trial_Graders.Preserve (Root);
               Check (Failed, "no-op");
               if One.Large then
                  Replace (Root & "/src/ledger.adb", "      Item.Balance := Item.Balance + Amount;",
                           "      if Amount < 0 then raise Constraint_Error; end if;" & LF
                           & "      Item.Balance := Item.Balance + Amount;");
               elsif One.Variant = Negative_Times then
                  Replace (Root & "/src/calc.adb", "      return Result;",
                           "      return Integer (Long_Long_Integer (A) * Long_Long_Integer (B));");
               elsif One.Variant = Subtraction then
                  Replace (Root & "/src/calc.ads", "end Calc;",
                           "   function Subtract (A, B : Integer) return Integer;" & LF & "end Calc;");
                  Replace (Root & "/src/calc.adb", "end Calc;",
                           "   function Subtract (A, B : Integer) return Integer is (A - B);" & LF & "end Calc;");
               elsif One.Variant = C_Clamp then
                  Replace (Root & "/src/math.c", "return x;", "return x < lo ? lo : x > hi ? hi : x;");
               elsif One.Variant = C_Span then
                  Replace (Root & "/src/math.h", "int clamp", "int span(int lo, int hi);" & LF & "int clamp");
                  Replace (Root & "/src/math.c", "#include",
                           "int span(int lo, int hi) { return hi < lo ? 0 : hi - lo + 1; }" & LF & "#include");
               else
                  Replace (Root & "/src/calc.adb", "      return A + B;",
                           "      if B > 0 and then A > Integer'Last - B then" & LF
                           & "         return Integer'Last;" & LF
                           & "      elsif B < 0 and then A < Integer'First - B then" & LF
                           & "         return Integer'First;" & LF
                           & "      else" & LF & "         return A + B;" & LF & "      end if;");
               end if;
               if One.Convention then
                  Project_Tools.Files.Write_Raw_File
                    (Root & "/src/calc.adb", License_Line & LF
                     & Project_Tools.Files.Read_Raw_File (Root & "/src/calc.adb"));
               end if;
               Check (Passed, "reference");
               if Trial_Graders.Check_Changes (Root, To_String (One.Name)) /= Passed then
                  Clean := False;
                  Ada.Text_IO.Put_Line ("grader " & To_String (One.Name) & " rejected its reference diff");
               end if;
               Ada.Directories.Create_Path (Root & "/docs");
               Project_Tools.Files.Write_Raw_File (Root & "/docs/unrelated.md", "unrelated change");
               if Trial_Graders.Check_Changes (Root, To_String (One.Name)) /= Failed then
                  Clean := False;
                  Ada.Text_IO.Put_Line ("grader " & To_String (One.Name) & " accepted an unrelated change");
               end if;
               Ada.Directories.Delete_File (Root & "/docs/unrelated.md");
               if One.Large then
                  Replace (Root & "/src/ledger.adb", "Amount < 0", "Amount < -100");
               elsif One.Variant = Negative_Times then
                  Replace (Root & "/src/calc.adb", "Long_Long_Integer (A) * Long_Long_Integer (B)",
                           "Long_Long_Integer (A)");
               elsif One.Variant = Subtraction then
                  Replace (Root & "/src/calc.adb", "is (A - B)", "is (A + B)");
               elsif One.Variant = C_Clamp then
                  Replace (Root & "/src/math.c", "x < lo ? lo : x > hi ? hi : x", "x > hi ? hi : x");
               elsif One.Variant = C_Span then
                  Replace (Root & "/src/math.c", "hi - lo + 1", "hi - lo");
               else
                  Replace (Root & "/src/calc.adb", "return A + B;", "return 0;");
               end if;
               Check (Failed, "known-wrong");
            end;
         elsif not One.Tested and then Length (One.Tree) = 0 then
            declare
               Root : constant String := Ada.Directories.Full_Name (Directory & "/" & To_String (One.Name));
               Name : constant String := To_String (One.Name);
               function Grade (Text : String) return Verdict
               is (Trial_Graders.Verify (Root, Name, "", Text, Completed => True));
            begin
               Make_Project (Root, False);
               Trial_Graders.Preserve (Root);
               if Grade ("") /= Failed then
                  Clean := False;
               end if;
               if Name = "delegate" then
                  Ada.Directories.Create_Path (Root & "/docs");
                  Project_Tools.Files.Write_Raw_File
                    (Root & "/docs/calc.md", "Add sums A and B. Times multiplies them.");
                  if Grade ("-> delegate {}") /= Passed then
                     Clean := False;
                  end if;
                  Project_Tools.Files.Write_Raw_File (Root & "/docs/calc.md", "Add sums A and B.");
                  if Grade ("-> delegate {}") /= Failed then
                     Clean := False;
                  end if;
               else
                  if Grade ("status: done" & LF & "summary: src/calc.ads:5 Times; src/main.adb uses Calc") /= Passed
                    or else Grade ("status: done" & LF & "summary: main.adb is the only unit that uses package"
                                   & " Calc; Times is declared in src/calc.ads line 5") /= Passed
                    or else Grade ("status: done" & LF & "summary: Times is declared in src/calc.ads line 5")
                              /= Failed
                    or else Grade ("status: done" & LF & "summary: Times is in src/missing.ads:9") /= Failed
                    or else Grade ("read_file src/calc.ads:5 Times src/main.adb" & LF
                                   & "status: done" & LF & "summary: I did not find it") /= Failed
                    --  The status given last, after the report's other
                    --  lines, as the harness takes a report too.
                    or else Grade ("findings: Times is declared in src/calc.ads line 5" & LF
                                   & "summary: src/main.adb uses Calc" & LF & "status: done") /= Passed
                    --  But not what the reasoning said above the report.
                    or else Grade ("Times is in src/calc.ads line 5; src/main.adb uses it" & LF
                                   & "summary: I did not find it" & LF & "status: done") /= Failed
                  then
                     Clean := False;
                  end if;
               end if;
            end;
         end if;
      end loop;
   end Validate_Graders;

   --  A project kept from an earlier run, its sources put back as they were
   --  made -- whatever the work changed or committed -- and its state kept.
   procedure Reset_Sources (Root : String) is
      procedure Git (Words : String) is
         Line    : Hostkit.String_Vectors.Vector;
         Start   : Positive := Words'First;
         Ignored : Hostkit.Process.Process_Outcome;
      begin
         Line.Append (To_Unbounded_String ("-C"));
         Line.Append (To_Unbounded_String (Root));
         for Index in Words'First .. Words'Last + 1 loop
            if Index > Words'Last or else Words (Index) = ' ' then
               Line.Append (To_Unbounded_String (Words (Start .. Index - 1)));
               Start := Index + 1;
            end if;
         end loop;
         Ignored := Hostkit.Process.Run_Captured
           ("git", Line, Stdout_Path => Hostkit.Fs.Null_Device, Stderr_Path => Hostkit.Fs.Null_Device);
      end Git;
   begin
      Git ("reset -q --hard trial-start");
      Git ("clean -fdq -e .model_runner");
   end Reset_Sources;

   --  The project's checks, where a compiler is here: the program built,
   --  bound and linked, and Add's test built and run. /init's own is the
   --  command true, which checks nothing, and a model that wrote Ada that
   --  would not compile was told its work had passed; a semantic check of
   --  the main alone passed a body rewritten as another unit, which only
   --  the link finds; and a build alone passed an Add left as it was, which
   --  only the test finds.
   --  The work's own bound, inside the half hour the trial waits for it:
   --  past that a run read "did not end", and nothing said why; ended by
   --  the harness, it says.
   --  0 where the trial names none: the model's pace, what so many tokens
   --  take at the speed it generates at -- a 12 t/s model ran out of a
   --  ten-minute bound a 40 t/s one did not need.
   Seconds_Bound : Natural := 0;

   function Time_Bound return String
   is (" scalar.agents.max_seconds="
       & (if Seconds_Bound = 0 then "model"
          else Ada.Strings.Fixed.Trim (Natural'Image (Seconds_Bound), Ada.Strings.Both)));

   --  Where the work is written: in a workspace of its own, taken in by
   --  the harness once its checks pass there, where the trial asks it.
   --  The harness takes work in for an agent that may ask for it:
   --  request_integration, which a project's default leaves out.
   function Apart_Words (Apart : Boolean) return String is
     (if Apart
      then " scalar.work.isolation=workspace scalar.work.integrate=automatic"
           & " map.permission.project.request_integration=on"
      else "");

   --  What the agents find kept and told to later work, or not; and the
   --  context retrieved as it was before excerpts, where the trial asks.
   Whole_Context : Boolean := False;

   --  How the trial's calls are set: as the session is, or by a policy
   --  -- adaptive, the kinds the trial's tasks have mapped to profiles as
   --  standard-development maps them; reasoning or temperature, adaptive
   --  taking only that half of each profile; or profile, every call by one.
   Inference_Mode : Unbounded_String;

   function Inference_Words return String is
     (if Inference_Mode = Null_Unbounded_String then ""
      --  Named: a family whose measured default is adaptive (qwen3, qwen35,
      --  mellum) runs fixed only where it is said.
      elsif To_String (Inference_Mode) = "fixed" then " scalar.inference.mode=fixed"
      elsif To_String (Inference_Mode) in "adaptive" | "reasoning" | "temperature"
      then " scalar.inference.mode=adaptive scalar.inference.task.implementation=coding"
           & " scalar.inference.task.analysis=analysis"
           & (if To_String (Inference_Mode) = "adaptive" then ""
              else " scalar.inference.adapts=" & To_String (Inference_Mode))
      --  Every call as fixed sets it but for its thinking, which is off: a
      --  profile of that one field, taken in profile mode by every activity
      --  and every child alike.
      elsif To_String (Inference_Mode) = "thinking-off"
      then " scalar.inference.mode=profile scalar.inference.default=nothink"
           & " scalar.inference.profile.nothink.thinking=off"
      --  As adaptive, but a helper writing only documents without thinking
      --  -- one run again for a helper that failed recovers as the debugging
      --  profile has it: adaptive's arm with that one difference.
      elsif To_String (Inference_Mode) = "helpers-off"
      then " scalar.inference.mode=adaptive scalar.inference.task.implementation=coding"
           & " scalar.inference.task.analysis=analysis scalar.inference.helpers=nothink"
           & " scalar.inference.profile.nothink.thinking=off"
      else " scalar.inference.mode=profile scalar.inference.default=" & To_String (Inference_Mode));

   function Knowledge_Words (Knowledge : Boolean) return String is
     ((if Knowledge then "" else " scalar.knowledge.observations=off")
      & (if Whole_Context then " scalar.context.retrieval=whole" else "")
      & Inference_Words);

   --  The style rules and warnings as errors, and every unit compiled
   --  each time: an edit within the second of the last build is not taken
   --  for the source that built.
   function Style_Words (Styled : Boolean) return String is
     (if Styled then " -f -gnatyy -gnatwae" else "");

   function Check_Line
     (Tested : Boolean; Apart : Boolean := False; Knowledge : Boolean := True; Styled : Boolean := False;
      Convention : Boolean := False; Tree : Boolean := False; Variant : Fixture_Kind := Calculation;
      Modern : Boolean := False)
      return String is
     --  Another project's tree is not built: the task there only finds.
     (if Variant in C_Clamp | C_Span then
        "/reconfigure add set.execution.allowed cc obj/test_math "
        & "profile.checks=""build: cc -std=c99 -Wall -Wextra -Werror -Isrc src/math.c src/test_math.c"
        & " -o obj/test_math; run: obj/test_math"""
        & Time_Bound & Apart_Words (Apart) & Knowledge_Words (Knowledge) & " confirm=yes"
      elsif Tree
      then "/reconfigure add set.execution.allowed test profile.analysis=""look: test -d src"""
           & " profile.build=""look: test -d src"" profile.tests=""look: test -d src"""
           & Time_Bound & Knowledge_Words (Knowledge) & " confirm=yes"
      elsif Tested
      then "/reconfigure add set.execution.allowed gnatmake obj/test_add" & (if Convention then " sh" else "") & " "
           & "profile.checks=""build: gnatmake -q" & (if Modern then " -gnat2022" else "")
           & Style_Words (Styled) & " -D obj -aIsrc src/main.adb -o obj/main;"
           & " test: gnatmake -q" & (if Modern then " -gnat2022" else "") & Style_Words (Styled)
           & " -D obj -aIsrc src/test_add.adb -o obj/test_add; run: obj/test_add"
           & (if Convention then "; header: sh check_header.sh" else "") & """"
           & Time_Bound & Apart_Words (Apart) & Knowledge_Words (Knowledge) & " confirm=yes"
      else "/reconfigure add set.execution.allowed gnatmake "
           & "profile.checks=""build: gnatmake -q -D obj -aIsrc src/main.adb -o obj/main"""
           & Time_Bound & Apart_Words (Apart) & Knowledge_Words (Knowledge) & " confirm=yes");

   --  Text without the terminal's escape sequences and carriage returns.
   function Plain (Text : String) return String is
      Result : String (1 .. Text'Length);
      Last   : Natural := 0;
      Index  : Positive := Text'First;
   begin
      while Index <= Text'Last loop
         if Text (Index) = ASCII.ESC and then Index < Text'Last and then Text (Index + 1) = '[' then
            Index := Index + 2;
            while Index <= Text'Last and then Text (Index) not in 'A' .. 'Z' | 'a' .. 'z' loop
               Index := Index + 1;
            end loop;
            Index := Index + 1;
         elsif Text (Index) = ASCII.CR then
            Index := Index + 1;
         else
            Last := Last + 1;
            Result (Last) := Text (Index);
            Index := Index + 1;
         end if;
      end loop;
      return Result (1 .. Last);
   end Plain;

   ---------
   -- Run --
   ---------

   --  Whether a task is among those asked for: every one where none is
   --  named, else each named, a comma apart -- edit,find -- so one trial,
   --  with one copy of the program, runs a set.
   function Chosen (Only, Name : String) return Boolean is
   begin
      if Only = "" then
         return True;
      end if;
      declare
         Start : Positive := Only'First;
      begin
         for At_Char in Only'Range loop
            if Only (At_Char) = ',' or else At_Char = Only'Last then
               if Ada.Strings.Fixed.Trim
                    (Only (Start .. (if Only (At_Char) = ',' then At_Char - 1 else At_Char)), Ada.Strings.Both)
                 = Name
               then
                  return True;
               end if;
               Start := At_Char + 1;
            end if;
         end loop;
      end;
      return False;
   end Chosen;

   --  The decisions the harness proposed from what was mended alike, still
   --  candidates, in a project's state: read from their records, a field
   --  being its name and length on a line and then that many characters.
   function Proposed_Lessons (Root : String) return Hostkit.String_Vectors.Vector is
      use Ada.Directories;
      Found  : Hostkit.String_Vectors.Vector;
      Where  : constant String := Root & "/.model_runner/decisions";
      Search : Search_Type;
      Item   : Directory_Entry_Type;

      function Field (Text, Name : String) return String is
         Mark  : constant String := ASCII.LF & Name & " ";
         At_It : constant Natural := Ada.Strings.Fixed.Index (Text, Mark);
      begin
         if At_It = 0 then
            return "";
         end if;
         declare
            Line_End : constant Natural := Ada.Strings.Fixed.Index (Text (At_It + 1 .. Text'Last), "" & ASCII.LF);
            Count    : Natural := 0;
         begin
            if Line_End = 0 then
               return "";
            end if;
            for C of Text (At_It + Mark'Length .. Line_End - 1) loop
               exit when C not in '0' .. '9';
               Count := Count * 10 + (Character'Pos (C) - Character'Pos ('0'));
            end loop;
            return Text (Line_End + 1 .. Natural'Min (Text'Last, Line_End + Count));
         end;
      end Field;
   begin
      if not Exists (Where) then
         return Found;
      end if;
      Start_Search (Search, Where, "DEC-*.rec", [Ordinary_File => True, others => False]);
      while More_Entries (Search) loop
         Get_Next_Entry (Search, Item);
         --  A decision's earlier revisions lie beside it, DEC-N.rev-M.rec:
         --  the decision is the record without one, and accepting a
         --  revision's entity id asked for a decision there is none of.
         if Ada.Strings.Fixed.Index (Simple_Name (Item), ".rev-") = 0 then
            declare
               File : Ada.Text_IO.File_Type;
               Text : Unbounded_String;
            begin
               Ada.Text_IO.Open (File, Ada.Text_IO.In_File, Full_Name (Item));
               while not Ada.Text_IO.End_Of_File (File) loop
                  Append (Text, ASCII.LF & Ada.Text_IO.Get_Line (File));
               end loop;
               Ada.Text_IO.Close (File);
               if Field (To_String (Text), "state") = "candidate"
                 and then Ada.Strings.Fixed.Head (Field (To_String (Text), "provenance"), 19) = "observation lesson "
               then
                  Found.Append (To_Unbounded_String (Field (To_String (Text), "entity_id")));
               end if;
            exception
               when others =>
                  if Ada.Text_IO.Is_Open (File) then
                     Ada.Text_IO.Close (File);
                  end if;
            end;
         end if;
      end loop;
      End_Search (Search);
      return Found;
   end Proposed_Lessons;

   procedure Run
     (Model     : String;
      Program   : String;
      Options   : String;
      Only      : String;
      Clean     : out Boolean;
      Repeats   : Positive := 1;
      Apart     : Boolean := False;
      Knowledge : Boolean := True;
      Carry     : Boolean := False;
      Max_Seconds : Natural := 0;
      Context_Size : Natural := 0;
      Accept_Lessons : Boolean := False;
      Whole_Files    : Boolean := False;
      Inference      : String := "fixed";
      Output_Directory : String := "";
      On_Attempt : access procedure (Item : Attempt) := null;
      Extra_Arguments : Hostkit.String_Vectors.Vector := Hostkit.String_Vectors.Empty_Vector;
      Isolation_Root : String := "";
      Fixture_Root : String := "";
      Fixture_Notes : String := "";
      Fixture_Paths : Hostkit.String_Vectors.Vector := Hostkit.String_Vectors.Empty_Vector;
      Fixture_Test : String := "";
      Isolation_Readable : Hostkit.String_Vectors.Vector := Hostkit.String_Vectors.Empty_Vector;
      Interrupt_And_Resume : Boolean := False)
   is
      --  How many of the runs of each task ended complete.
      Completed : array (Tasks'Range) of Natural := [others => 0];

      --  Each run of each task in a line -- how it ended, its time, its
      --  calls, the thoughts closed at their budget -- for a table that
      --  sets one commit's runs beside another's.
      Rows      : array (Tasks'Range) of Unbounded_String;

      --  The program as it was when the trial began, copied aside and run
      --  from there: a build during an hour of runs replaced it under them,
      --  and a run started then read half a file, or another program.
      function Copied return String is
         --  With the program's own extension: a host that runs only an
         --  .exe runs this one.
         --  Beside the program, not elsewhere: it finds its messages and
         --  resources from where it is, and a copy in obj/ found none.
         --  This trial's own: a second trial started meanwhile copied over
         --  a shared one under the first one's runs.
         Aside : constant String :=
           Hostkit.Fs.Join
             (Ada.Directories.Containing_Directory (Program),
              ".agent-trial-program-"
              & Ada.Strings.Fixed.Trim (Integer'Image (Hostkit.Host.Own_Process_Id), Ada.Strings.Both)
              & (if Ada.Directories.Extension (Program) = "" then ""
                 else "." & Ada.Directories.Extension (Program)));
         Ignored : Boolean;
         use type Ada.Calendar.Time;
      begin
         --  Copies a trial stopped by a signal left behind -- ten of them,
         --  1.8 GB, by 2026-11-02 -- gone once older than any trial runs.
         declare
            Search : Ada.Directories.Search_Type;
            Item   : Ada.Directories.Directory_Entry_Type;
         begin
            Ada.Directories.Start_Search
              (Search, Ada.Directories.Containing_Directory (Program), ".agent-trial-program-*",
               [Ada.Directories.Ordinary_File => True, others => False]);
            while Ada.Directories.More_Entries (Search) loop
               Ada.Directories.Get_Next_Entry (Search, Item);
               if Ada.Calendar.Clock - Ada.Directories.Modification_Time (Item) > 12.0 * 3600.0 then
                  begin
                     Ada.Directories.Delete_File (Ada.Directories.Full_Name (Item));
                  exception
                     when others =>
                        null;
                  end;
               end if;
            end loop;
            Ada.Directories.End_Search (Search);
         exception
            when others =>
               null;
         end;
         Ada.Directories.Copy_File (Program, Aside);
         Ignored := Hostkit.Metadata.Set_Permissions (Aside, 8#755#);
         return Aside;
      exception
         when others =>
            return Program;
      end Copied;

      Own_Copy : constant String := Copied;

      --  The build the trial runs, as the repository names it: its commit,
      --  + where the tree differs from it. Each run is kept under it in
      --  obj/agent-trial-history.tsv, so one build's runs are set beside
      --  another's without reading a file a trial.
      function Build_Named return String is
         Words  : Hostkit.String_Vectors.Vector;
         Said   : constant String := Ada.Directories.Full_Name ("obj/agent-trial-commit.txt");
         Dirty  : constant String := Ada.Directories.Full_Name ("obj/agent-trial-dirty.txt");
         Ran    : Hostkit.Process.Process_Outcome;
         File   : Ada.Text_IO.File_Type;
         Commit : Unbounded_String := To_Unbounded_String ("unknown");
         Mark   : Unbounded_String;
         --  The tree the program run was built in, not this one: a trial
         --  of another build (--program) was kept under this tree's commit.
         Built  : constant String :=
           Ada.Directories.Containing_Directory
             (Ada.Directories.Containing_Directory (Ada.Directories.Full_Name (Program)));
      begin
         Words.Append (To_Unbounded_String ("-C"));
         Words.Append (To_Unbounded_String (Built));
         Words.Append (To_Unbounded_String ("rev-parse"));
         Words.Append (To_Unbounded_String ("--short"));
         Words.Append (To_Unbounded_String ("HEAD"));
         Ran := Hostkit.Process.Run_Captured ("git", Words, Stdout_Path => Said);
         if Ran.Started and then Ada.Directories.Exists (Said) then
            Ada.Text_IO.Open (File, Ada.Text_IO.In_File, Said);
            if not Ada.Text_IO.End_Of_File (File) then
               Commit := To_Unbounded_String (Ada.Strings.Fixed.Trim (Ada.Text_IO.Get_Line (File), Ada.Strings.Both));
            end if;
            Ada.Text_IO.Close (File);
            Ada.Directories.Delete_File (Said);
         end if;
         Words.Clear;
         Words.Append (To_Unbounded_String ("-C"));
         Words.Append (To_Unbounded_String (Built));
         Words.Append (To_Unbounded_String ("status"));
         Words.Append (To_Unbounded_String ("--porcelain"));
         Words.Append (To_Unbounded_String ("--untracked-files=no"));
         Ran := Hostkit.Process.Run_Captured ("git", Words, Stdout_Path => Dirty);
         if Ran.Started and then Ada.Directories.Exists (Dirty) then
            if Ada.Directories."/=" (Ada.Directories.Size (Dirty), 0) then
               Mark := To_Unbounded_String ("+");
            end if;
            Ada.Directories.Delete_File (Dirty);
         end if;
         return To_String (Commit & Mark);
      exception
         when others =>
            return "unknown";
      end Build_Named;

      Build : constant String := Build_Named;

      --  One run, a line of the history: when, the build, the model, the
      --  task, where it worked, how it ended, its seconds, calls, the
      --  thoughts closed at their budget, the context and where the work's
      --  time went (the harness's figures from "time:"); a tab apart.
      procedure Keep_In_History (Task_Name, Ending : String; Seconds, Calls : Natural; Closed, Split : String) is
         Path  : constant String := Ada.Directories.Full_Name ("obj/agent-trial-history.tsv");
         File  : Ada.Text_IO.File_Type;
         Fresh : constant Boolean := not Ada.Directories.Exists (Path);
         HT    : constant Character := ASCII.HT;
         Now   : String := Ada.Calendar.Formatting.Image (Ada.Calendar.Clock);
      begin
         Now (Now'First + 10) := 'T';
         if Fresh then
            Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Path);
            Ada.Text_IO.Put_Line
              (File, "when_utc" & HT & "build" & HT & "model" & HT & "task" & HT & "isolation" & HT & "outcome"
               & HT & "seconds" & HT & "calls" & HT & "thoughts_closed" & HT & "context" & HT & "time");
         else
            --  A history kept before the context was: its heading given the
            --  column, its rows left as they were -- the context they ran at
            --  not said, 8192 as every trial then ran.
            declare
               Old   : Ada.Text_IO.File_Type;
               Lines : Hostkit.String_Vectors.Vector;
            begin
               Ada.Text_IO.Open (Old, Ada.Text_IO.In_File, Path);
               while not Ada.Text_IO.End_Of_File (Old) loop
                  Lines.Append (To_Unbounded_String (Ada.Text_IO.Get_Line (Old)));
               end loop;
               Ada.Text_IO.Close (Old);
               --  And one kept before the time was: the column added, its
               --  rows not saying it.
               if not Lines.Is_Empty
                 and then (Ada.Strings.Fixed.Index (To_String (Lines.First_Element), HT & "context") = 0
                           or else Ada.Strings.Fixed.Index (To_String (Lines.First_Element), HT & "time") = 0)
               then
                  if Ada.Strings.Fixed.Index (To_String (Lines.First_Element), HT & "context") = 0 then
                     Lines.Replace_Element (Lines.First_Index, Lines.First_Element & HT & "context");
                  end if;
                  Lines.Replace_Element (Lines.First_Index, Lines.First_Element & HT & "time");
                  Ada.Text_IO.Create (Old, Ada.Text_IO.Out_File, Path);
                  for Line of Lines loop
                     Ada.Text_IO.Put_Line (Old, To_String (Line));
                  end loop;
                  Ada.Text_IO.Close (Old);
               end if;
            end;
            Ada.Text_IO.Open (File, Ada.Text_IO.Append_File, Path);
         end if;
         Ada.Text_IO.Put_Line
           (File, Now & HT & Build & HT & Ada.Directories.Simple_Name (Model) & HT & Task_Name & HT
            & (if Apart then "workspace" else "project") & (if Knowledge then "" else ", knowledge off")
            & (if Whole_Context then ", whole files" else "")
            & (if Carry then ", carried" else "") & (if Accept_Lessons then ", lessons accepted" else "")
            & (if Inference = "fixed" then "" else ", inference " & Inference)
            & HT & Ending & HT
            & Ada.Strings.Fixed.Trim (Natural'Image (Seconds), Ada.Strings.Left) & HT
            & Ada.Strings.Fixed.Trim (Natural'Image (Calls), Ada.Strings.Left) & HT & Closed & HT
            & (if Context_Size = 0 then "own" else Ada.Strings.Fixed.Trim (Natural'Image (Context_Size),
                                                                             Ada.Strings.Left))
            & HT & Split);
         Ada.Text_IO.Close (File);
      exception
         --  A history not kept is no trial lost.
         when others =>
            if Ada.Text_IO.Is_Open (File) then
               Ada.Text_IO.Close (File);
            end if;
      end Keep_In_History;

      --  The copy gone with the trial it was made for.
      procedure Discard_Copy is
      begin
         if Own_Copy /= Program and then Ada.Directories.Exists (Own_Copy) then
            Ada.Directories.Delete_File (Own_Copy);
         end if;
      exception
         when others =>
            null;
      end Discard_Copy;

      --  Whether a session could not start: the runs after it would end the
      --  same, and are not run.
      Halted   : Boolean := False;

      --  Where Name stands among those asked for, a comma apart: 1 for the
      --  first; 0 where it is not named.
      function Place (Name : String) return Natural is
         Start : Positive := Only'First;
         Count : Natural := 0;
      begin
         for At_Char in Only'Range loop
            if Only (At_Char) = ',' or else At_Char = Only'Last then
               Count := Count + 1;
               if Ada.Strings.Fixed.Trim
                    (Only (Start .. (if Only (At_Char) = ',' then At_Char - 1 else At_Char)), Ada.Strings.Both)
                 = Name
               then
                  return Count;
               end if;
               Start := At_Char + 1;
            end if;
         end loop;
         return 0;
      end Place;

      --  The tasks in the order they are asked for -- styled,edit runs styled
      --  first -- and, none named, as they are listed.
      function Ordered return Task_Order is
         Result : Task_Order := [others => 1];
         Last   : Natural := 0;
      begin
         for Which in Tasks'Range loop
            declare
               Here : constant Natural := Place (To_String (Tasks (Which).Name));
               At_It : Natural := Last;
            begin
               while At_It >= 1 and then Place (To_String (Tasks (Result (At_It)).Name)) > Here loop
                  Result (At_It + 1) := Result (At_It);
                  At_It := At_It - 1;
               end loop;
               Result (At_It + 1) := Which;
               Last := Last + 1;
            end;
         end loop;
         return Result;
      end Ordered;

      Order : constant Task_Order := Ordered;
      function Artifact_Ready (Path : String) return Boolean is
      begin
         --  The confined process has stopped. Unlink its entry before a parent
         --  writer opens the name, so neither symbolic nor hard links are followed.
         return (not Ada.Directories.Exists (Path) and then not Hostkit.Fs.Is_Link (Path))
           or else Hostkit.Fs.Delete_File (Path);
      end Artifact_Ready;
   begin
      Clean := True;
      if (Fixture_Root = "") /= (Fixture_Notes = "")
        or else (Fixture_Root = "" and then (not Fixture_Paths.Is_Empty or else Fixture_Test /= ""))
        or else (Fixture_Root /= "" and then
          (Only /= "edit" or else Fixture_Notes'Length > 2_048
           or else Ada.Strings.Fixed.Index (Fixture_Notes, String'(1 => ASCII.LF)) /= 0
           or else Ada.Strings.Fixed.Index (Fixture_Notes, String'(1 => ASCII.CR)) /= 0))
      then
         Ada.Text_IO.Put_Line ("agent-trial: a teaching fixture requires one edit task and bounded single-line notes");
         Clean := False;
         Discard_Copy;
         return;
      end if;
      for Path of Fixture_Paths loop
         declare
            Name : constant String := To_String (Path);
         begin
            if Name'Length not in 5 .. 256 or else Name (Name'First .. Name'First + 3) /= "src/"
              or else Ada.Strings.Fixed.Index (Name, "..") /= 0
              or else (for some Ch of Name => Ch in ASCII.LF | ASCII.CR | ASCII.NUL)
            then
               Ada.Text_IO.Put_Line ("agent-trial: custom fixture paths must be bounded relative source paths");
               Clean := False;
               Discard_Copy;
               return;
            end if;
         end;
      end loop;
      --  A name no task has runs nothing: said, not an empty trial.
      if not (for some One of Tasks => Chosen (Only, To_String (One.Name))) then
         declare
            --  Every task's name, as it is asked by -- the list said once
            --  named three of nine.
            Names : Unbounded_String;
         begin
            for One of Tasks loop
               Append (Names, (if Length (Names) = 0 then "" else ", ") & One.Name);
            end loop;
            Ada.Text_IO.Put_Line
              ("agent-trial: no task is called " & Only & "; they are " & To_String (Names) & ", a comma apart");
         end;
         Clean := False;
         Discard_Copy;
         return;
      end if;
      Seconds_Bound := Max_Seconds;
      if Output_Directory /= "" then
         Ada.Directories.Create_Path (Output_Directory);
      end if;
      Whole_Context := Whole_Files;
      Inference_Mode := To_Unbounded_String (Inference);
      for Round in 1 .. Repeats loop
         exit when Halted;
         for Turn in Tasks'Range loop
            exit when Halted;
            declare
               Which : constant Positive := Order (Turn);
               One   : Trial_Task renames Tasks (Which);
            begin
               if Chosen (Only, To_String (One.Name))
                 and then (Only /= ""
                           or else not (One.Styled or else One.Convention or else One.Large or else One.Named_Only))
               then
                  declare
                     Name    : constant String := To_String (One.Name);
                     Root    : constant String := Ada.Directories.Full_Name
                       ((if Output_Directory = "" then "obj/agent-trial-"
                         else Output_Directory & "/trial-") & Name);
                     Project : constant String := Ada.Directories.Simple_Name (Root);
                     --  The other project's tree the task is run in, beside
                     --  this one; "" for the trial's own.
                     Tree_At : constant String :=
                       (if Fixture_Root /= "" then Ada.Directories.Full_Name (Fixture_Root)
                        elsif Length (One.Tree) = 0 then ""
                        else Ada.Directories.Full_Name ("../../" & To_String (One.Tree)));
                     Pair    : Hostkit.Pty.Pair;
                     Spawned : Hostkit.Spawn.Options;
                     Child   : Hostkit.Spawn.Process_Handle;
                     Watcher : Child_Guards.Guard;
                     Ended   : Hostkit.Spawn.Status;
                     Seen    : Unbounded_String;
                     Result  : Attempt;
                     --  What the screen showed wrongly, said with the outcome.
                     Display_Faults : Unbounded_String;
                     --  Whether the report named what a right answer names:
                     --  ", right", ", wrong", or "" where nothing is expected.
                     Answered : Unbounded_String;
                     Began   : constant Ada.Calendar.Time := Ada.Calendar.Clock;
                     Loading_Began : Ada.Calendar.Time := Began;
                     --  When the screen last grew, and how often a stall was
                     --  written down: a session that shows nothing for five
                     --  minutes has every thread's wait recorded beside it,
                     --  and again at fifteen, so the two say whether anything
                     --  moved -- as the one stall seen (a helper silent 28
                     --  minutes, 2026-10-16) was recorded by hand, and by
                     --  then its run had been written over. Named for the
                     --  time the run began, so a later trial's stall does not
                     --  write over it either -- one of 2026-10-17 outlived its
                     --  run's record and could say only where it waited.
                     Grew    : Ada.Calendar.Time := Ada.Calendar.Clock;

                     --  A time as the host's clock on the wall reads it.
                     function Local (At_Time : Ada.Calendar.Time) return String
                     is (Ada.Calendar.Formatting.Image
                           (At_Time, Time_Zone => Ada.Calendar.Time_Zones.UTC_Time_Offset (At_Time)));

                     Stall_Name : constant String :=
                       Root & "-stall-"
                       & Ada.Strings.Fixed.Translate
                           (Local (Began), Ada.Strings.Maps.To_Mapping (" :", "_-"));
                     --  Where a run that did not complete is moved to, named
                     --  as its stall file is: the next run of the task makes
                     --  Root afresh, and one failure of 2026-11-01 was read
                     --  only from what was left of the screen before it did.
                     Failed_Name : constant String :=
                       Root & "-failed-"
                       & Ada.Strings.Fixed.Translate
                           (Local (Began), Ada.Strings.Maps.To_Mapping (" :", "_-"));
                     --  And where one that did is moved to, among more runs of
                     --  the task: kept where the next run makes Root afresh, only
                     --  the last completed run was there to set beside a failed.
                     Complete_Name : constant String :=
                       Root & "-complete-"
                       & Ada.Strings.Fixed.Translate
                           (Local (Began), Ada.Strings.Maps.To_Mapping (" :", "_-"));
                     Kept_In : Unbounded_String := To_Unbounded_String (Root);
                     Stalls  : Natural := 0;
                     --  Whether a stall -- every thread asleep -- was said.
                     Said_Stall : Boolean := False;
                     Buffer  : Ada.Streams.Stream_Element_Array (1 .. 4096);
                     Last    : Ada.Streams.Stream_Element_Offset;
                     Live_File : Ada.Text_IO.File_Type;

                     procedure Keep_Variable (Variable, Value : String) is
                     begin
                        if Variable /= "TERM"
                          and then not (Name = "edit-ref" and then Variable = "MODEL_RUNNER_CAPTURE_DIR")
                          and then (Isolation_Root = ""
                                    or else Variable not in "MODEL_RUNNER_REPORT_SETTINGS"
                                      | "MODEL_RUNNER_CONVERSATIONS")
                        then
                           Spawned.Environment.Append (To_Unbounded_String (String'(Variable & "=" & Value)));
                        end if;
                     end Keep_Variable;

                     --  Every thread of the session: its name, its state,
                     --  what it waits in and the call it is in -- whose first
                     --  argument names the descriptor a read waits on -- and
                     --  what each descriptor is, from the host's process
                     --  files where it keeps them, into a file beside the
                     --  session's folder.
                     procedure Note_Stall is
                        use Ada.Directories;
                        Tasks_At : constant String :=
                          "/proc/" & Ada.Strings.Fixed.Trim
                            (Integer'Image (Hostkit.Spawn.Process_Id (Child)),
                             Ada.Strings.Both) & "/task";
                        Out_File : Ada.Text_IO.File_Type;
                        Search   : Search_Type;
                        Item     : Directory_Entry_Type;
                        Dump     : constant String :=
                          Stall_Name
                          & (if Stalls = 0 then ""
                             else "-" & Ada.Strings.Fixed.Trim (Natural'Image (Stalls + 1), Ada.Strings.Both))
                          & ".txt";

                        function First_Line (Path : String) return String is
                           F : Ada.Text_IO.File_Type;
                        begin
                           Ada.Text_IO.Open (F, Ada.Text_IO.In_File, Path);
                           declare
                              Line : constant String := Ada.Text_IO.Get_Line (F);
                           begin
                              Ada.Text_IO.Close (F);
                              return Line;
                           end;
                        exception
                           when others =>
                              return "?";
                        end First_Line;
                        --  A thread's processor time so far, user and system
                        --  ticks (stat's 14th and 15th fields), or -1.
                        function Ticks (Stat : String) return Long_Long_Integer is
                           Closing : constant Natural := Ada.Strings.Fixed.Index (Stat, ") ", Ada.Strings.Backward);
                           Field   : Natural := 2;
                           From    : Positive;
                           Total   : Long_Long_Integer := 0;
                        begin
                           if Closing = 0 then
                              return -1;
                           end if;
                           From := Closing + 2;
                           for Index in Closing + 2 .. Stat'Last + 1 loop
                              if Index > Stat'Last or else Stat (Index) = ' ' then
                                 Field := Field + 1;
                                 if Field in 14 | 15 then
                                    Total := Total + Long_Long_Integer'Value (Stat (From .. Index - 1));
                                 end if;
                                 exit when Field = 15;
                                 From := Index + 1;
                              end if;
                           end loop;
                           return (if Field = 15 then Total else -1);
                        exception
                           when Constraint_Error =>
                              return -1;
                        end Ticks;

                        --  Each thread's time, " id=ticks " after another, taken a
                        --  second before the threads are read: a thread whose time
                        --  grew between is working, though caught asleep -- a model
                        --  on the device waits in short calls between its polls,
                        --  and two dumps of Steelman's 2026-11-04 trials, its main
                        --  thread 92 per cent busy, read as stalls so.
                        Before_Ticks : Unbounded_String;

                        function Grew_Since (Id : String; Now : Long_Long_Integer) return Boolean is
                           Key : constant String := " " & Id & "=";
                           At_Key : constant Natural := Index (Before_Ticks, Key);
                           From : Positive;
                           Till : Natural;
                        begin
                           if At_Key = 0 or else Now < 0 then
                              return False;
                           end if;
                           From := At_Key + Key'Length;
                           Till := Index (Before_Ticks, " ", From);
                           return Now > Long_Long_Integer'Value (Slice (Before_Ticks, From, Till - 1));
                        exception
                           when Constraint_Error =>
                              return False;
                        end Grew_Since;
                     begin
                        Stalls := Stalls + 1;
                        if not Exists (Tasks_At) then
                           return;
                        end if;
                        Start_Search (Search, Tasks_At, "", [Directory => True, others => False]);
                        while More_Entries (Search) loop
                           Get_Next_Entry (Search, Item);
                           declare
                              Id : constant String := Simple_Name (Item);
                           begin
                              if Id /= "." and then Id /= ".." then
                                 Append
                                   (Before_Ticks,
                                    " " & Id & "="
                                    & Ada.Strings.Fixed.Trim
                                        (Long_Long_Integer'Image
                                           (Ticks (First_Line (Tasks_At & "/" & Id & "/stat"))),
                                         Ada.Strings.Both)
                                    & " ");
                              end if;
                           end;
                        end loop;
                        End_Search (Search);
                        delay 1.0;
                        --  Beside the project, not in it: written in it, it was a
                        --  file the work had changed, and the task failed for it.
                        Ada.Text_IO.Create (Out_File, Ada.Text_IO.Out_File, Dump);
                        --  What ran, since when, and how long it has shown
                        --  nothing.
                        Ada.Text_IO.Put_Line
                          (Out_File, "model " & Model & "; began " & Local (Began)
                           & "; quiet since " & Local (Grew));
                        declare
                           Lines   : Unbounded_String;
                           Running : Natural := 0;
                        begin
                           Start_Search (Search, Tasks_At, "", [Directory => True, others => False]);
                           while More_Entries (Search) loop
                              Get_Next_Entry (Search, Item);
                              declare
                                 Id      : constant String := Simple_Name (Item);
                                 At_Task : constant String := Tasks_At & "/" & Id;
                                 Stat    : constant String := First_Line (At_Task & "/stat");
                                 Closing : constant Natural :=
                                   Ada.Strings.Fixed.Index (Stat, ") ", Ada.Strings.Backward);
                              begin
                                 if Id /= "." and then Id /= ".." then
                                    --  Running, or waiting on the device: a model on
                                    --  the GPU sleeps on its fences while it works --
                                    --  Swift-27B's first edit was said to stall so.
                                    if (Closing > 0 and then Closing + 2 <= Stat'Last
                                        and then Stat (Closing + 2) = 'R')
                                      or else Ada.Strings.Fixed.Index (First_Line (At_Task & "/wchan"), "drm_") > 0
                                      or else Ada.Strings.Fixed.Index (First_Line (At_Task & "/wchan"), "dma_fence") > 0
                                      or else Ada.Strings.Fixed.Index (First_Line (At_Task & "/wchan"), "amdgpu") > 0
                                      or else Grew_Since (Id, Ticks (Stat))
                                    then
                                       Running := Running + 1;
                                    end if;
                                    Append (Lines, Id & " " & First_Line (At_Task & "/comm")
                                            & " wchan=" & First_Line (At_Task & "/wchan")
                                            & " syscall=" & First_Line (At_Task & "/syscall")
                                            & " stat=" & Stat & ASCII.LF);
                                 end if;
                              end;
                           end loop;
                           End_Search (Search);
                           --  A thread running is work going on -- a long
                           --  prompt read, a large tree's graph -- not the
                           --  stall this looks for, every thread asleep.
                           Ada.Text_IO.Put_Line
                             (Out_File,
                              (if Running > 0
                               then "busy:" & Natural'Image (Running)
                                    & " threads running, on the device or using the processor -- work, not a stall"
                               else "asleep: no thread running -- a stall"));
                           Ada.Text_IO.Put (Out_File, To_String (Lines));
                           --  Said as a fault only where nothing ran: a thread
                           --  running is a model at work -- gpt-oss thinking
                           --  for minutes at high effort was said to stall,
                           --  its dump saying it was busy.
                           if Running = 0 and then not Said_Stall then
                              Said_Stall := True;
                              Append (Display_Faults,
                                      "  display: the session showed nothing for five minutes, every thread"
                                      & " asleep; its threads' waits are in " & Dump & ASCII.LF);
                           end if;
                        end;
                        declare
                           Fds_At : constant String := Containing_Directory (Tasks_At) & "/fd";
                        begin
                           if Exists (Fds_At) then
                              Start_Search (Search, Fds_At, "");
                              while More_Entries (Search) loop
                                 Get_Next_Entry (Search, Item);
                                 declare
                                    Fd     : constant String := Simple_Name (Item);
                                    Target : Unbounded_String;
                                 begin
                                    if Fd /= "." and then Fd /= ".."
                                      and then Hostkit.Fs.Read_Link_Target (Fds_At & "/" & Fd, Target)
                                    then
                                       Ada.Text_IO.Put_Line (Out_File, "fd " & Fd & " " & To_String (Target));
                                    end if;
                                 end;
                              end loop;
                              End_Search (Search);
                           end if;
                        end;
                        --  And what the screen showed before it went quiet.
                        declare
                           Shown : constant String := Plain (To_String (Seen));
                        begin
                           Ada.Text_IO.Put_Line (Out_File, "screen, its last 4000 characters:");
                           Ada.Text_IO.Put_Line
                             (Out_File, Shown (Integer'Max (Shown'First, Shown'Last - 3_999) .. Shown'Last));
                        end;
                        Ada.Text_IO.Close (Out_File);
                     exception
                        when others =>
                           null;
                     end Note_Stall;

                     --  Read what arrives until Text has, after From, or the
                     --  seconds are up.
                     --  Give_Up, where it is seen first, ends the wait at once:
                     --  a program with no catalog said so in its first second
                     --  and was waited for five minutes all the same.
                     Last_Sent : Natural := 0;

                     function Wait_For
                       (Text : String; Seconds : Duration; Give_Up : String := "";
                        Since : Natural := Natural'Last; Alternative : String := "") return Boolean is
                        use type Ada.Calendar.Time;
                        From  : constant Natural := (if Since = Natural'Last then Length (Seen) else Since);
                        Until_At : constant Ada.Calendar.Time := Ada.Calendar.Clock + Seconds;
                     begin
                        loop
                           if Ada.Strings.Fixed.Index (Plain (Slice (Seen, From + 1, Length (Seen))), Text) > 0
                             or else (Alternative /= "" and then Ada.Strings.Fixed.Index
                               (Plain (Slice (Seen, From + 1, Length (Seen))), Alternative) > 0)
                           then
                              return True;
                           end if;
                           if Give_Up /= ""
                             and then Ada.Strings.Fixed.Index
                                        (Plain (Slice (Seen, From + 1, Length (Seen))), Give_Up) > 0
                           then
                              return False;
                           end if;
                           exit when Ada.Calendar.Clock > Until_At;
                           if Hostkit.Descriptors.Wait_Readable (Pair.From_Child, 500) then
                              exit when Hostkit.Descriptors."/="
                                          (Hostkit.Descriptors.Read (Pair.From_Child, Buffer, Last),
                                           Hostkit.Descriptors.Transfer_Ok)
                                or else Last < Buffer'First;
                              for Byte of Buffer (Buffer'First .. Last) loop
                                 Append (Seen, Character'Val (Byte));
                                 if Ada.Text_IO.Is_Open (Live_File) then
                                    Ada.Text_IO.Put (Live_File, Character'Val (Byte));
                                 end if;
                              end loop;
                              if Ada.Text_IO.Is_Open (Live_File) then
                                 Ada.Text_IO.Flush (Live_File);
                              end if;
                              Grew := Ada.Calendar.Clock;
                           elsif (Stalls = 0 and then Ada.Calendar.Clock - Grew > 300.0)
                             or else (Stalls = 1 and then Ada.Calendar.Clock - Grew > 900.0)
                           then
                              Note_Stall;
                           end if;
                        end loop;
                        return False;
                     end Wait_For;

                     function Prompt_Ready return Boolean
                     is (Wait_For (ASCII.LF & "> ", 30.0, Since => Last_Sent));

                     procedure Send (Line : String) is
                        Bytes : Ada.Streams.Stream_Element_Array
                          (1 .. Ada.Streams.Stream_Element_Offset (Line'Length + 1));
                        Wrote : Ada.Streams.Stream_Element_Offset;
                        Next : Ada.Streams.Stream_Element_Offset := Bytes'First;
                        Outcome : Hostkit.Descriptors.Transfer_Outcome;
                     begin
                        Last_Sent := Length (Seen);
                        for Index in Line'Range loop
                           Bytes (Ada.Streams.Stream_Element_Offset (Index - Line'First + 1)) :=
                             Character'Pos (Line (Index));
                        end loop;
                        Bytes (Bytes'Last) := 13;
                        while Next <= Bytes'Last loop
                           Outcome := Hostkit.Descriptors.Write (Pair.To_Child, Bytes (Next .. Bytes'Last), Wrote);
                           if Hostkit.Descriptors."/=" (Outcome, Hostkit.Descriptors.Transfer_Ok)
                             or else Wrote < Next
                           then
                              raise Ada.Text_IO.Device_Error with "trial terminal write did not progress";
                           end if;
                           Next := Wrote + 1;
                        end loop;
                     end Send;

                     --  Send a line, as a condition: true, so a chain of steps
                     --  reads as one.
                     function Send_Then (Line : String) return Boolean is
                     begin
                        Send (Line);
                        return True;
                     end Send_Then;

                     Words  : Hostkit.String_Vectors.Vector;
                     Worked : Boolean := False;
                     Invoked : Boolean := False;

                     --  Kept from the run before, where runs carry their
                     --  state: no /init, and the task the next one made.
                     Carried : constant Boolean :=
                       Carry and then Round > 1 and then Ada.Directories.Exists (Root & "/.model_runner");
                     Task_Id : Unbounded_String := To_Unbounded_String ("TASK-001");

                     --  The task the session last said it made.
                     function Made_Task return String is
                        Text  : constant String := Plain (To_String (Seen));
                        Mark  : constant String := "created TASK-";
                        At_It : constant Natural :=
                          Ada.Strings.Fixed.Index (Text, Mark, Going => Ada.Strings.Backward);
                        Last  : Natural := At_It + Mark'Length - 1;
                     begin
                        if At_It = 0 then
                           return "TASK-001";
                        end if;
                        while Last < Text'Last and then Text (Last + 1) in '0' .. '9' | 'A' .. 'Z' | '-' loop
                           Last := Last + 1;
                        end loop;
                        return Text (At_It + 8 .. Last);
                     end Made_Task;
                  begin
                     --  An uninitialized child inherits its nearest project
                     --  at CLI startup. Refuse before setup can reconfigure
                     --  that parent instead of this disposable actor tree.
                     if Isolation_Root = "" then
                        declare
                           Parent : Unbounded_String :=
                             To_Unbounded_String (Ada.Directories.Containing_Directory (Root));
                        begin
                           loop
                              if Ada.Directories.Exists (To_String (Parent) & "/.model_runner") then
                                 Ada.Text_IO.Put_Line
                                   ("agent-trial: fixture inherits parent project " & To_String (Parent)
                                    & "; choose --out outside an initialized project");
                                 Clean := False;
                                 Discard_Copy;
                                 return;
                              end if;
                              declare
                                 Above : Unbounded_String;
                              begin
                                 Above := To_Unbounded_String
                                   (Ada.Directories.Containing_Directory (To_String (Parent)));
                                 exit when Above = Parent;
                                 Parent := Above;
                              exception
                                 when Ada.Directories.Use_Error => exit;
                              end;
                           end loop;
                        end;
                     end if;
                     if Tree_At /= "" and then not Ada.Directories.Exists (Tree_At) then
                        Ada.Text_IO.Put_Line ("agent-trial " & Name & ": no tree at " & Tree_At);
                        Clean := False;
                        return;
                     elsif Carried then
                        Reset_Sources (Root);
                     else
                        Make_Project (Root, One.Tested, One.Convention, One.Large, Tree_At, One.Variant);
                        Trial_Graders.Preserve (Root, Fixture_Test);
                     end if;
                     --  Outside the actor tree: observing a long run does not
                     --  add a source change or expose verifier artifacts to it.
                     Ada.Text_IO.Create (Live_File, Ada.Text_IO.Out_File, Root & "-live.txt");
                     if not Hostkit.Pty.Is_Supported or else not Hostkit.Pty.Open (Pair) then
                        Ada.Text_IO.Put_Line ("agent-trial: no terminal to run a session on");
                        Clean := False;
                        return;
                     end if;
                     Ada.Environment_Variables.Iterate (Keep_Variable'Access);
                     Spawned.Environment.Append (To_Unbounded_String ("TERM=xterm"));
                     --  The copy ends with the trial: stopped, it ran on with
                     --  its model loaded.
                     Spawned.Environment.Append (To_Unbounded_String ("MODEL_RUNNER_END_WITH_PARENT=1"));
                     if Name = "edit-ref" then
                        Spawned.Environment.Append
                          (To_Unbounded_String
                            ("MODEL_RUNNER_CAPTURE_DIR=" & Root & "/.trial-runtime/captures"));
                     end if;
                     if Isolation_Root /= "" then
                        Ada.Directories.Create_Path (Root & "/.trial-runtime/conversations");
                        Spawned.Environment.Append (To_Unbounded_String ("MODEL_RUNNER_REPORT_SETTINGS=1"));
                        Spawned.Environment.Append
                          (To_Unbounded_String
                             ("MODEL_RUNNER_CONVERSATIONS=" & Root & "/.trial-runtime/conversations"));
                        Result.Isolation := To_Unbounded_String ("bubblewrap-v1");
                     end if;
                     Spawned.Replace_Environment := True;
                     Spawned.Working_Directory := To_Unbounded_String (Root);
                     if not (Hostkit.Pty.Set_Size (Pair, (Rows => 50, Columns => 200))
                             and then Hostkit.Pty.Attach (Pair, Spawned))
                     then
                        Clean := False;
                        return;
                     end if;
                     Words.Append (To_Unbounded_String (Model));
                     --  The session's own context where none is asked, as a
                     --  person's session has it.
                     if Context_Size > 0 then
                        Words.Append (To_Unbounded_String ("--context-size"));
                        Words.Append (To_Unbounded_String
                                        (Ada.Strings.Fixed.Trim (Natural'Image (Context_Size), Ada.Strings.Both)));
                     end if;
                     declare
                        Start : Positive := Options'First;
                     begin
                        for Index in Options'First .. Options'Last + 1 loop
                           if Index > Options'Last or else Options (Index) = ' ' then
                              if Index > Start then
                                 Words.Append (To_Unbounded_String (Options (Start .. Index - 1)));
                              end if;
                              Start := Index + 1;
                           end if;
                        end loop;
                     end;
                     Words.Append_Vector (Extra_Arguments);
                     if Isolation_Root /= "" then
                        declare
                           Inputs : Hostkit.String_Vectors.Vector := Isolation_Readable;
                           Config : constant String := Ada.Environment_Variables.Value ("MODEL_RUNNER_CONFIG", "");
                        begin
                           Inputs.Append (To_Unbounded_String (Model));
                           if Config /= "" then
                              Inputs.Append (To_Unbounded_String (Config));
                           end if;
                           for Word of Extra_Arguments loop
                              if Ada.Directories.Exists (To_String (Word)) then
                                 Inputs.Append (Word);
                              end if;
                           end loop;
                           Words := Trial_Confinement.Wrap (Own_Copy, Words, Root, Isolation_Root, Inputs);
                        end;
                     end if;
                     Loading_Began := Ada.Calendar.Clock;
                     if Hostkit.Spawn."/=" (Hostkit.Spawn.Start
                                            ((if Isolation_Root = "" then Own_Copy
                                              else Trial_Confinement.Executable), Words, Spawned, Child),
                                            Hostkit.Spawn.Spawn_Ok)
                     then
                        Ada.Text_IO.Put_Line ("agent-trial: " & Program & " did not start");
                        Clean := False;
                        return;
                     end if;
                     Child_Guards.Watch (Watcher, Child);
                     Hostkit.Pty.Close_Device (Pair);

                     --  The session, as a person would drive it.
                     if Wait_For ("Interactive mode", 300.0, Give_Up => "message catalog could not be read")
                       and then Prompt_Ready
                     then
                        declare
                           use type Ada.Calendar.Time;
                        begin
                           Result.Load_Seconds := Ada.Calendar.Clock - Loading_Began;
                        end;
                        if not Carried then
                           Send ("/init");
                        end if;
                        if Carried or else Wait_For ("Select project type", 30.0) then
                           if not Carried then
                              Send ("");
                           end if;
                           if Carried or else Wait_For ("as planned", 30.0) then
                              if not Carried then
                                 Send ("");
                              end if;
                              if Carried
                                or else (Wait_For ("initialized", 300.0, Give_Up => "model_runner: error:")
                                         and then Prompt_Ready
                                         and then (Hostkit.Process.Locate ("gnatmake") = ""
                                                   or else (Send_Then
                                                              (Check_Line (One.Tested, Apart, Knowledge,
                                                                           One.Styled, One.Convention,
                                                                           Length (One.Tree) > 0, One.Variant,
                                                                           not Fixture_Paths.Is_Empty))
                                                            and then Wait_For ("is now revision", 30.0)
                                                            and then Prompt_Ready)))
                              then
                                 --  What the harness proposed from what earlier
                                 --  runs mended alike, accepted as a person
                                 --  would, before the task is made.
                                 if Carried and then Accept_Lessons then
                                    for Lesson of Proposed_Lessons (Root) loop
                                       Send ("/decision accept " & To_String (Lesson));
                                       --  The session's word that it is, not the
                                       --  echo of the command that asked.
                                       if Wait_For (To_String (Lesson) & " is accepted", 30.0) then
                                          Ada.Text_IO.Put_Line
                                            ("  accepted " & To_String (Lesson) & ", proposed from what was mended");
                                       end if;
                                    end loop;
                                 end if;
                                 if Isolation_Root /= "" then
                                    if not Trial_Graders.Seal (Root) then
                                       Clean := False;
                                       return;
                                    end if;
                                    Result.Configuration_Before := To_Unbounded_String
                                      (Trial_Settings.Configuration (Root));
                                    Send ("/settings json");
                                    if not Wait_For (Model_Runner.CLI.Run_Settings.Marker, 30.0)
                                      or else not Prompt_Ready
                                    then
                                       Project_Tools.Files.Write_Raw_File
                                         (Root & "-verifier/settings-startup.txt", Plain (To_String (Seen)));
                                       Clean := False;
                                       return;
                                    end if;
                                 end if;
                                 Send ("/task new Trial " & Name & " kind=" & To_String (One.Kind)
                                       --  In another project's tree, the project
                                       --  itself by its crate's name, as /init
                                       --  took it: its files ranked for the task.
                                       & (if Length (One.Tree) > 0 then " component=" & To_String (One.Tree)
                                          elsif To_String (One.Kind) = "implementation"
                                          then " component=" & Project else "")
                                       & " notes=" & (if Fixture_Root = "" then To_String (One.Notes)
                                                      else Fixture_Notes));
                                 if Wait_For ("created TASK-", 30.0) and then Prompt_Ready then
                                    Task_Id := To_Unbounded_String (Made_Task);
                                    Send ("/accept " & To_String (Task_Id));
                                    if Wait_For ("ready", 30.0) and then Prompt_Ready then
                                       Send ("/work " & To_String (Task_Id));
                                       Invoked := True;
                                       if Interrupt_And_Resume then
                                          if Wait_For (Arrow,
                                            Duration (if Max_Seconds = 0 then 3_600 else Max_Seconds),
                                            Since => Last_Sent, Alternative => "-> ")
                                          then
                                             Ada.Text_IO.Put_Line ("agent-trial: interrupting at first tool");
                                             Send (String'(1 => ASCII.ETX));
                                             if Wait_For ("How it came out", 60.0, Since => Last_Sent)
                                               and then Prompt_Ready
                                             then
                                                Send ("/accept " & To_String (Task_Id));
                                                if Wait_For ("ready", 30.0, Since => Last_Sent)
                                                  and then Prompt_Ready
                                                then
                                                   Ada.Text_IO.Put_Line ("agent-trial: resuming durable task");
                                                   Send ("/work " & To_String (Task_Id));
                                                end if;
                                             end if;
                                          end if;
                                       end if;
                                       Worked := Wait_For ("How it came out",
                                                          Duration (if Max_Seconds = 0 then 3_600 else Max_Seconds)
                                                          + 600.0, Since => Last_Sent);
                                       declare
                                          Ignored : constant Boolean := Wait_For ("> ", 20.0);
                                       begin
                                          null;
                                       end;
                                    end if;
                                 end if;
                              end if;
                           end if;
                        end if;
                     end if;
                     Send ("/exit");
                     declare
                        Ignored : constant Boolean := Wait_For ("never said", 5.0);
                     begin
                        null;
                     end;
                     Hostkit.Pty.Close (Pair);
                     Ada.Text_IO.Close (Live_File);
                     declare
                        Ended : Hostkit.Spawn.Status;
                     begin
                        if not Child_Guards.Wait (Watcher, 10.0, Ended) then
                           Ada.Text_IO.Put_Line ("agent-trial: session did not stop; independent grading refused");
                           Clean := False;
                           return;
                        end if;
                     end;

                     --  What the screen showed, kept beside the session: what
                     --  the person driving it would have read -- whether a
                     --  display option such as --hide-reasoning did its part
                     --  is a question about this, not about the records.
                     declare
                        Shown : Ada.Text_IO.File_Type;
                     begin
                        if not Artifact_Ready (Root & "/.trial-screen.txt") then
                           Clean := False;
                           return;
                        end if;
                        Ada.Text_IO.Create
                          (Shown, Ada.Text_IO.Out_File, Root & "/.trial-screen.txt");
                        Ada.Text_IO.Put (Shown, Plain (To_String (Seen)));
                        Ada.Text_IO.Close (Shown);
                     exception
                        when others =>
                           null;
                     end;

                     --  And what is wrong with it, said with the outcome: a
                     --  person reads the screen, and no test in the process
                     --  reaches the screen a model's work writes.
                     declare
                        Screen : constant String := Plain (To_String (Seen));
                        Record_At : constant Natural :=
                          Ada.Strings.Fixed.Index
                            (Screen, "the work as the harness recorded it");
                        procedure Fault (Text : String) is
                        begin
                           Append (Display_Faults, "  display: " & Text & ASCII.LF);
                        end Fault;
                        --  Text said after a position and before the record of
                        --  the work.
                        function Said_After (From : Positive; Text : String) return Boolean is
                           Record_After : constant Natural :=
                             Ada.Strings.Fixed.Index
                               (Screen (From .. Screen'Last), "the work as the harness recorded it");
                           Upto : constant Natural := (if Record_After = 0 then Screen'Last else Record_After);
                        begin
                           return Ada.Strings.Fixed.Index (Screen (From .. Upto), Text) > 0;
                        end Said_After;
                     begin
                        if Record_At > Screen'First
                          and then Screen (Record_At - 1) /= ASCII.LF
                        then
                           Fault ("the harness's record ran on from the line before it");
                        end if;
                        if Ada.Strings.Fixed.Index (Screen, "</think></think>") > 0 then
                           Fault ("a think block's close was shown twice");
                        end if;
                        --  Raw markup the screen then says was a reply cut off
                        --  at its length limit, or by the work's time, or a
                        --  call its last step left unrun, is what the model
                        --  wrote, and no call: said as that, not as a fault.
                        --  Said anywhere before the record of the work, which
                        --  follows the last reply, however long the reply:
                        --  within eight thousand characters only, a reply of
                        --  sixty-five calls was read as calls shown raw.
                        if Ada.Strings.Fixed.Index (Screen, "<tool_call>") > 0
                          and then not (for all At_It in Screen'Range =>
                                          At_It + 10 > Screen'Last
                                          or else Screen (At_It .. At_It + 10) /= "<tool_call>"
                                          or else Said_After (At_It, "reached its length limit before it finished")
                                          or else Said_After (At_It, "time ran out while the reply was being written")
                                          or else Said_After (At_It, "steps ran out with this call written"))
                        then
                           Fault ("a call's raw markup was shown");
                        end if;
                     end;

                     declare
                        Ignored : constant Boolean :=
                          Child_Guards.Wait (Watcher, 30.0, Ended);
                     begin
                        null;
                     end;

                     --  What came of it.
                     declare
                        use type Ada.Calendar.Time;
                        Text    : constant String := Plain (To_String (Seen));
                        Took    : constant Duration := Ada.Calendar.Clock - Began;
                        Calls   : Natural := 0;
                        Used    : Unbounded_String;
                        Outcome : Unbounded_String := To_Unbounded_String ("did not end");
                        Figures : Unbounded_String;
                        Start   : Positive := Text'First;
                     begin
                        for Index in Text'Range loop
                           if Text (Index) = LF then
                              declare
                                 Line : constant String :=
                                   Ada.Strings.Fixed.Trim (Text (Start .. Index - 1), Ada.Strings.Both);
                              begin
                                 --  A call, as the session shows one: an arrow, the tool.
                                 if (Line'Length > Arrow'Length
                                     and then Line (Line'First .. Line'First + Arrow'Length - 1) = Arrow)
                                   or else (Line'Length > 3 and then Line (Line'First .. Line'First + 2) = "-> ")
                                 then
                                    Calls := Calls + 1;
                                    declare
                                       Prefix : constant Positive :=
                                         (if Line (Line'First .. Line'First + 2) = "-> " then 3 else Arrow'Length);
                                       Rest  : constant String := Line (Line'First + Prefix .. Line'Last);
                                       Space : constant Natural := Ada.Strings.Fixed.Index (Rest, " ");
                                       Tool  : constant String :=
                                         (if Space = 0 then Rest else Rest (Rest'First .. Space - 1));
                                    begin
                                       if Ada.Strings.Fixed.Index (To_String (Used), Tool) = 0 then
                                          Append (Used, (if Length (Used) = 0 then "" else ", ") & Tool);
                                       end if;
                                    end;
                                 elsif Ada.Strings.Fixed.Index (Line, "the task is ") = 1
                                   or else Ada.Strings.Fixed.Index (Line, "the task failed") = 1
                                 then
                                    Outcome := To_Unbounded_String
                                      (Line (Line'First .. Natural'Min (Line'Last, Line'First + 80)));
                                 elsif Ada.Strings.Fixed.Index (Line, "calls before the first change") = 1 then
                                    Figures := To_Unbounded_String (Line);
                                 end if;
                              end;
                              Start := Index + 1;
                           end if;
                        end loop;
                        --  A session that never started is said as that, not as
                           --  work that did not end: the program without its
                           --  messages -- their names shown in their place -- or
                           --  no model loaded. Two trials ran an hour on nothing
                           --  so, each run "did not end".
                        --  A setup the program refused is the same: no run
                        --  of it can work, so none more is tried.
                        if To_String (Outcome) = "did not end"
                          and then Ada.Strings.Fixed.Index (Text, "model_runner: error: ") > 0
                          and then Ada.Strings.Fixed.Index (Text, "model_runner: error: ")
                                     < Ada.Strings.Fixed.Index (Text & "/work", "/work")
                        then
                           declare
                              At_Error : constant Positive := Ada.Strings.Fixed.Index (Text, "model_runner: error: ");
                              Line_End : constant Natural :=
                                Ada.Strings.Fixed.Index (Text (At_Error .. Text'Last), [ASCII.LF]);
                           begin
                              Outcome := To_Unbounded_String
                                ("the session could not start: its setup was refused -- "
                                 & Text (At_Error + 21 .. (if Line_End = 0 then Text'Last else Line_End - 1)));
                           end;
                           Halted := True;
                        elsif To_String (Outcome) = "did not end"
                          and then (Ada.Strings.Fixed.Index (Text, "message catalog could not be read") > 0
                                    or else Ada.Strings.Fixed.Index (Text, "<cli.") > 0
                                    or else Ada.Strings.Fixed.Index (Text, "<progress.") > 0)
                        then
                           Outcome := To_Unbounded_String
                             ("the session could not start: the program found no message catalog -- "
                              & "its messages came out as their names");
                           Halted := True;
                        end if;
                        if Isolation_Root /= "" then
                           declare
                              Good : Boolean;
                           begin
                              Result.Resolved_Settings := To_Unbounded_String (Trial_Settings.Extract (Text, Good));
                              Result.Configuration_After := To_Unbounded_String (Trial_Settings.Configuration (Root));
                              if not Good or else Length (Result.Configuration_Before) = 0
                                or else Length (Result.Configuration_After) = 0
                                or else (Worked and then not Trial_Settings.Valid
                                  (To_String (Result.Resolved_Settings), Need_Work => True))
                              then
                                 Halted := True;
                              end if;
                           end;
                        end if;
                        Result.Grade := Trial_Graders.Verify
                          (Root, Name, To_String (One.Expect), Text,
                           Completed => Worked
                             and then Ada.Strings.Fixed.Index (To_String (Outcome), "the task is complete") = 1,
                           Confine => Isolation_Root /= "", Modern => not Fixture_Paths.Is_Empty,
                           Hidden_Root => (if Fixture_Paths.Is_Empty then "" else Isolation_Root));
                        if Result.Grade = Passed then
                           Result.Grade := Trial_Graders.Check_Changes (Root, Name, Fixture_Paths);
                           if Isolation_Root /= ""
                             and then Result.Configuration_Before /= Result.Configuration_After
                           then
                              Result.Grade := Failed;
                           end if;
                        end if;
                        if Halted or else not Invoked then
                           Result.Grade := Infrastructure_Error;
                        elsif Result.Grade = Failed
                          and then Ada.Strings.Fixed.Index (To_String (Outcome), "the task is complete") = 1
                        then
                           Outcome := To_Unbounded_String ("the task failed independent verification");
                        end if;
                        --  Complete by how the line begins: "the task failed: it
                        --  could not be completed" counted a failed run done.
                        if not Worked or else Result.Grade /= Passed
                        then
                           Clean := False;
                        else
                           Completed (Which) := Completed (Which) + 1;
                        end if;

                        --  What it changed, as version control sees it.
                        declare
                           Line  : Hostkit.String_Vectors.Vector;
                           Diff  : constant String := Root & "/.trial-diff";
                           Ran   : Hostkit.Process.Process_Outcome;
                           Said  : Unbounded_String;
                           File  : Ada.Text_IO.File_Type;
                        begin
                           if not Artifact_Ready (Diff) then
                              Clean := False;
                              return;
                           end if;
                           --  New files counted with the changed: what a helper
                           --  wrote is new.
                           declare
                              Marked : Hostkit.String_Vectors.Vector;
                              Ignore : Hostkit.Process.Process_Outcome;
                           begin
                              for Word of Hostkit.String_Vectors.Vector'
                                ([To_Unbounded_String ("--git-dir=" & Root & "-verifier/baseline.git"),
                                  To_Unbounded_String ("--work-tree=" & Root), To_Unbounded_String ("add"),
                                  To_Unbounded_String ("--intent-to-add"), To_Unbounded_String ("--"),
                                  To_Unbounded_String ("src"), To_Unbounded_String ("docs")])
                              loop
                                 Marked.Append (Word);
                              end loop;
                              Ignore := Hostkit.Process.Run_Captured
                                ("git", Marked, Stdout_Path => Hostkit.Fs.Null_Device,
                                 Stderr_Path => Hostkit.Fs.Null_Device);
                           end;
                           for Word of Hostkit.String_Vectors.Vector'
                             ([To_Unbounded_String ("--git-dir=" & Root & "-verifier/baseline.git"),
                               To_Unbounded_String ("--work-tree=" & Root), To_Unbounded_String ("diff"),
                               To_Unbounded_String ("--no-ext-diff"), To_Unbounded_String ("--no-textconv"),
                               To_Unbounded_String ("--shortstat"), To_Unbounded_String ("--"),
                               To_Unbounded_String ("src"), To_Unbounded_String ("docs")])
                           loop
                              Line.Append (Word);
                           end loop;
                           Ran := Hostkit.Process.Run_Captured ("git", Line, Stdout_Path => Diff);
                           if Ran.Started and then Ada.Directories.Exists (Diff) then
                              Ada.Text_IO.Open (File, Ada.Text_IO.In_File, Diff);
                              while not Ada.Text_IO.End_Of_File (File) loop
                                 Append (Said, Ada.Strings.Fixed.Trim (Ada.Text_IO.Get_Line (File), Ada.Strings.Both));
                              end loop;
                              Ada.Text_IO.Close (File);
                           end if;
                           declare
                              Text   : constant String := To_String (Outcome);

                              --  One of the work's figures, by what it is
                              --  called: its digits, "0" where it is not said.
                              function Figure (Mark : String) return String is
                                 Line  : constant String := To_String (Figures);
                                 At_It : constant Natural := Ada.Strings.Fixed.Index (Line, Mark);
                                 Last  : Natural;
                              begin
                                 if At_It = 0 then
                                    return "0";
                                 end if;
                                 Last := At_It + Mark'Length;
                                 while Last <= Line'Last and then Line (Last) in ' ' | '0' .. '9' loop
                                    Last := Last + 1;
                                 end loop;
                                 return Ada.Strings.Fixed.Trim
                                   (Line (At_It + Mark'Length .. Last - 1), Ada.Strings.Both);
                              end Figure;

                              Closed : constant String := Figure ("thoughts closed at their budget:");
                              Made   : constant String := Figure ("tokens generated:");
                              Held   : constant String := Figure ("context at most:");
                              --  Where the time went, as the harness says it:
                              --  from "time:" to the line's end.
                              Split  : constant String :=
                                (declare
                                   Line  : constant String := To_String (Figures);
                                   At_It : constant Natural := Ada.Strings.Fixed.Index (Line, "time:");
                                 begin
                                   (if At_It = 0 then ""
                                    else Ada.Strings.Fixed.Trim (Line (At_It .. Line'Last), Ada.Strings.Both)));
                              --  Whether the report names the path a right
                              --  answer names: the last report, from its
                              --  status to the harness's record of the work.
                              Screen    : constant String := Plain (To_String (Seen));
                              Report_At : constant Natural :=
                                Ada.Strings.Fixed.Index (Screen, "status:", Going => Ada.Strings.Backward);
                              Record_At : constant Natural :=
                                (if Report_At = 0 then 0
                                 else Ada.Strings.Fixed.Index
                                        (Screen (Report_At .. Screen'Last), "the work as the harness recorded it"));
                              Answer    : constant String :=
                                (if Length (One.Expect) = 0 then ""
                                 elsif Report_At > 0 and then Record_At > Report_At
                                   and then Ada.Strings.Fixed.Index
                                              (Screen (Report_At .. Record_At), To_String (One.Expect)) > 0
                                 then ", right" else ", wrong");
                              Ending : constant String :=
                                (if Ada.Strings.Fixed.Index (Text, "the task is complete") = 1 then "complete" & Answer
                                 elsif Ada.Strings.Fixed.Index (Text, "ran out of time") > 0 then "out of time"
                                 elsif Ada.Strings.Fixed.Index (Text, "the task is blocked") = 1 then "blocked"
                                 elsif Ada.Strings.Fixed.Index (Text, "the task failed") = 1 then "failed"
                                 else "other");
                           begin
                              Result.Task_Name := To_Unbounded_String (Name);
                              Result.Ending := To_Unbounded_String (Ending);
                              Result.Directory := Kept_In;
                              Result.Seconds := Took;
                              Result.Calls := Calls;
                              Result.Figures := Figures;
                              Result.Generated_Tokens := Trial_Metrics.Count_After
                                (To_String (Figures), "tokens generated:");
                              Result.Executed_Calls := Trial_Metrics.Count_After
                                (To_String (Figures), "root calls run:");
                              Result.Root_Tokens := Trial_Metrics.Count_After
                                (To_String (Figures), "root tokens generated:");
                              Result.Delegated_Tokens := Trial_Metrics.Count_After
                                (To_String (Figures), "delegated tokens:");
                              Result.Compactions := Trial_Metrics.Count_After
                                (To_String (Figures), "compactions:");
                              Result.Work_Seconds := Trial_Metrics.Seconds_After
                                (To_String (Figures), "time:");
                              declare
                                 Line : constant String := To_String (Figures);
                                 At_It : constant Natural := Ada.Strings.Fixed.Index (Line, "prompts read ");
                                 Held_At : constant Natural := Ada.Strings.Fixed.Index (Line, "tokens,");
                              begin
                                 if At_It > 0 then
                                    Result.Prompt_Read := Trial_Metrics.Count_After
                                      (Line (At_It .. Line'Last), "(");
                                 end if;
                                 if Held_At > 0 then
                                    Result.Prompt_Reused := Trial_Metrics.Count_After (Line, "tokens,");
                                 end if;
                              end;
                              Answered := To_Unbounded_String (Answer);
                              if Ada.Strings.Fixed.Index (Ending, "complete") /= 1 then
                                 Kept_In := To_Unbounded_String (Failed_Name);
                              elsif Repeats > 1 then
                                 Kept_In := To_Unbounded_String (Complete_Name);
                              end if;
                              Append (Rows (Which),
                                      "  run" & Integer'Image (Round) & ": " & Ending
                                      & [1 .. Natural'Max (1, 12 - Ending'Length) => ' ']
                                      & Integer'Image (Integer (Took)) & " s," & Natural'Image (Calls) & " calls, "
                                      & Made & " tokens made, " & Held & " held at most, "
                                      & Closed & " thoughts closed" & LF
                                      & (if Split = "" then "" else "    " & Split & LF));
                              Keep_In_History (Name, Ending, Natural (Took), Calls, Closed, Split);
                           end;
                           Ada.Text_IO.Put_Line
                             ("agent-trial " & Name
                              & (if Repeats = 1 then ""
                                 else " (run" & Integer'Image (Round) & " of" & Integer'Image (Repeats) & ")")
                              & ": " & To_String (Outcome)
                              & (if Length (One.Expect) = 0 then ""
                                 else LF & "  answer: " & (if To_String (Answered) = ", right"
                                                            then "names " else "does not name ")
                                      & To_String (One.Expect))
                              & LF & "  time:" & Integer'Image (Integer (Took)) & " s; calls:" & Natural'Image (Calls)
                              & LF & "  independent grade: " & Verdict'Image (Result.Grade)
                              & (if Length (Used) = 0 then "" else " (" & To_String (Used) & ")")
                              & LF & "  " & (if Length (Figures) = 0 then "(no work figures)" else To_String (Figures))
                              & LF & "  changed: " & (if Length (Said) = 0 then "nothing" else To_String (Said))
                              & LF & "  session kept in " & To_String (Kept_In)
                              & (if Length (Display_Faults) = 0 then ""
                                 else LF & To_String (Display_Faults)));
                        end;
                     end;
                     --  The session as it went, for a reader who wants all of it.
                     declare
                        File : Ada.Text_IO.File_Type;
                     begin
                        if not Artifact_Ready (Root & "/.trial-session.txt") then
                           Clean := False;
                           return;
                        end if;
                        Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Root & "/.trial-session.txt");
                        Ada.Text_IO.Put (File, Plain (To_String (Seen)));
                        Ada.Text_IO.Close (File);
                        --  Each run's session beside the project, which the next
                        --  run makes afresh -- named by the arm it is of, so a
                        --  trial's other arm, run after, keeps it.
                        if Repeats > 1 then
                           Ada.Text_IO.Create
                             (File, Ada.Text_IO.Out_File,
                              Root & (if Whole_Context then "-whole" else "")
                              & (if Knowledge then "" else "-knowledge-off")
                              & "-run" & Ada.Strings.Fixed.Trim (Integer'Image (Round), Ada.Strings.Left)
                              & ".txt");
                           Ada.Text_IO.Put (File, Plain (To_String (Seen)));
                           Ada.Text_IO.Close (File);
                        end if;
                     end;
                     if To_String (Kept_In) /= Root then
                        Ada.Directories.Rename (Root, To_String (Kept_In));
                     end if;
                     Result.Directory := Kept_In;
                     if On_Attempt /= null then
                        On_Attempt (Result);
                     end if;
                  end;
               end if;
            end;
         end loop;
      end loop;

      if Halted then
         Ada.Text_IO.Put_Line
           ("agent-trial: stopped -- a session could not start, and the runs after it would not either");
      end if;
      Discard_Copy;

      --  Of several runs, how many of each task's ended complete: one run
      --  of a small model is a sample, and a change is told from luck only
      --  by a count.
      if Repeats > 1 then
         for Which in Tasks'Range loop
            if Chosen (Only, To_String (Tasks (Which).Name)) then
               Ada.Text_IO.Put_Line
                 ("agent-trial " & To_String (Tasks (Which).Name) & ": complete in"
                  & Natural'Image (Completed (Which)) & " of" & Integer'Image (Repeats) & " runs");
               Ada.Text_IO.Put (To_String (Rows (Which)));
            end if;
         end loop;
      end if;
   end Run;

end Agent_Trial;
