with Ada.Calendar;
with Ada.Calendar.Conversions;
with Ada.Command_Line;
with Ada.Directories;
with Ada.Environment_Variables;
with Ada.Strings.Fixed;
with Ada.Text_IO;
with GNAT.SHA256;
with Interfaces;
with Hostkit.Metadata;
with Jsonlib.Documents;
with Jsonlib.Errors;
with Jsonlib.Parsers;

--  Explicitly simulated independent authority for native boundary tests.
--  It is never a producer of real qualification evidence or an installed service.
procedure Qualification_Authority_Probe is
   package J renames Jsonlib.Documents;
   use type Interfaces.Unsigned_64;
   use type J.Value_Kind;
   Doc : J.Document;
   Error : Jsonlib.Errors.Error_Info;
   Now : constant Interfaces.Unsigned_64 := Interfaces.Unsigned_64
     (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock));
   Inherited : Boolean := False;

   procedure Check_Environment (Name, Value : String) is
      pragma Unreferenced (Value);
   begin
      --  macOS' own libraries set this one in a program as it starts.
      if Name /= "__CF_USER_TEXT_ENCODING" then
         Inherited := True;
      end if;
   end Check_Environment;

   function Action return String
   is (if Ada.Command_Line.Argument (1) = "authorize-recovery" then "recovery" else "integration");

   function Read (Path : String) return String is
      File : Ada.Text_IO.File_Type;
   begin
      Ada.Text_IO.Open (File, Ada.Text_IO.In_File, Path);
      declare
         Text : constant String := Ada.Text_IO.Get_Line (File);
      begin
         Ada.Text_IO.Close (File);
         return Text;
      end;
   end Read;

   function Image (Value : Interfaces.Unsigned_64) return String
   is (Ada.Strings.Fixed.Trim (Value'Image, Ada.Strings.Both));
begin
   Ada.Environment_Variables.Iterate (Check_Environment'Access);
   if Inherited then
      Ada.Text_IO.Put_Line (Ada.Text_IO.Standard_Error, "authority probe requires an empty environment");
      Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
      return;
   end if;
   if Ada.Command_Line.Argument_Count /= 7
     or else Ada.Command_Line.Argument (1) not in "authorize-integration" | "authorize-recovery"
     or else Ada.Command_Line.Argument (2) /= "--database" or else Ada.Command_Line.Argument (4) /= "--request"
     or else Ada.Command_Line.Argument (6) /= "--format" or else Ada.Command_Line.Argument (7) /= "json"
   then
      Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
      return;
   end if;
   declare
      Mode : constant String := Read (Ada.Command_Line.Argument (3));
      Input : constant String := Read (Ada.Command_Line.Argument (5));
   begin
      if Mode = "refuse" then
         Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         return;
      elsif Mode = "timeout" then
         delay 2.0;
      elsif Mode = "malformed" then
         Ada.Text_IO.Put_Line ("{}");
         return;
      elsif Mode = "oversized" then
         Ada.Text_IO.Put_Line (String'(1 .. 16_385 => 'x'));
         return;
      end if;
      Jsonlib.Parsers.Parse (Input, Doc, Error);
      if Jsonlib.Errors.Failed (Error) or else J.Kind (Doc, J.Root (Doc)) /= J.Object_Value then
         Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
         return;
      end if;
      declare
         Hash : constant String := J.As_String (Doc, J.Member (Doc, J.Root (Doc), "request_sha256"));
         Binding : constant J.Node := J.Member (Doc, J.Root (Doc), "binding");
         Issuer : constant String := J.As_String (Doc, J.Member (Doc, Binding, "issuer"));
         Cached : constant String := Ada.Command_Line.Argument (3) & "-" & Hash & ".reply";
         Kind : constant String := "qualified-" & (if Mode = "wrong-domain" then "integration" else Action)
           & "-authorization-v1";
      begin
         if Mode = "original-mode-drift" then
            declare
               Project : constant String := J.As_String (Doc, J.Member (Doc, Binding, "project_directory"));
            begin
               if not Hostkit.Metadata.Set_Permissions (Project & "/src/run.dat", 8#751#) then
                  Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
                  return;
               end if;
            end;
         end if;
         if Mode = "expired" then
            Ada.Text_IO.Put_Line
              ("{""schema_version"":1,""kind"":""" & Kind & """,""request_sha256"":"""
               & Hash & """,""issuer"":""" & Issuer & """,""decision"":""authorized"",""issued_at"":"""
               & Image (Now - 100) & """,""expires_at"":""" & Image (Now - 1)
               & """,""authorization_id"":""" & GNAT.SHA256.Digest (Hash) & """}");
         elsif Mode /= "wrong-domain" and then Ada.Directories.Exists (Cached) then
            Ada.Text_IO.Put_Line (Read (Cached));
         else
            declare
               --  Recovery exercises a sequence of separate CLI replays before
               --  checking the terminal refusal. Allow the full contract window
               --  for that fixture on instrumented and emulated builds.
               Lifetime : constant Interfaces.Unsigned_64 := (if Action = "recovery" then 300 else 60);
               Output : constant String :=
                 "{""schema_version"":1,""kind"":""" & Kind & """,""request_sha256"":"""
                 & Hash & """,""issuer"":""" & Issuer & """,""decision"":""authorized"",""issued_at"":"""
                 & Image (Now) & """,""expires_at"":""" & Image (Now + Lifetime)
                 & """,""authorization_id"":""" & GNAT.SHA256.Digest (Hash) & """}";
               File : Ada.Text_IO.File_Type;
            begin
               if Mode /= "wrong-domain" then
                  Ada.Text_IO.Create (File, Ada.Text_IO.Out_File, Cached);
                  Ada.Text_IO.Put_Line (File, Output);
                  Ada.Text_IO.Close (File);
               end if;
               Ada.Text_IO.Put_Line (Output);
            end;
         end if;
      end;
   end;
end Qualification_Authority_Probe;
