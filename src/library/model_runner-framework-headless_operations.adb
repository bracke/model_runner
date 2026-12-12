with Ada.Strings.Fixed;
with Model_Runner.Framework.Results;

package body Model_Runner.Framework.Headless_Operations is
   use Ada.Strings.Unbounded;
   package E renames Model_Runner.Errors;
   package R renames Model_Runner.Framework.Results;

   procedure Read
     (Store : Stores.Store; Operation : String; Value : out Operation_View; Status : out E.Error_Info)
   is
      Names : constant Name_Lists.Vector := Stores.Names (Store, Results_Area);
   begin
      Value := (others => <>);
      Status := E.Success;
      if Natural (Names.Length) > Maximum_Operation_Results then
         Status := E.Make (E.Framework_Limit_Exceeded);
         E.Add_Text (Status, "name", "headless operation history");
         return;
      end if;
      for Name of Names loop
         declare
            Item : R.Result;
         begin
            R.Read (Store, Name, Item, Status);
            if E.Is_Error (Status) then
               return;
            end if;
            if To_String (Item.Provenance) = Operation
              and then Ada.Strings.Fixed.Index (To_String (Item.Producer), Producer_Prefix) = 1
            then
               declare
                  Producer : constant String := To_String (Item.Producer);
                  Stage : constant String := Producer (Producer_Prefix'Length + 1 .. Producer'Last);
               begin
                  if Stage = "intent" then
                     if Value.Has_Intent
                       and then (Value.Request_Text /= Item.Payload or else Value.Task_Id /= Item.References)
                     then
                        Status := E.Make (E.Framework_Integrity_Failed);
                        E.Add_Text (Status, "detail", "operation identity has conflicting intents");
                        return;
                     end if;
                     Value.Has_Intent := True;
                     Value.Intent_Id := Item.Id;
                     Value.Request_Text := Item.Payload;
                     Value.Task_Id := Item.References;
                  elsif Stage = "invoking" then
                     Value.Has_Invoking := True;
                  elsif Stage = "outcome" then
                     if Value.Has_Outcome and then Value.Outcome /= Item.Payload then
                        Status := E.Make (E.Framework_Integrity_Failed);
                        E.Add_Text (Status, "detail", "operation identity has conflicting outcomes");
                        return;
                     end if;
                     Value.Has_Outcome := True;
                     Value.Outcome_Id := Item.Id;
                     Value.Outcome := Item.Payload;
                  end if;
               end;
            end if;
         end;
      end loop;
   end Read;

   procedure Decode_Request
     (Payload : String; Value : out Request_Binding; Status : out E.Error_Info) is
      Cursor : Positive := Payload'First;
      Decoded : Request_Binding;

      function Frame (Expected : String) return String is
         Equal : constant Natural := Ada.Strings.Fixed.Index (Payload, "=", From => Cursor);
         Colon : Natural;
         Size : Natural;
      begin
         if Equal = 0 or else Payload (Cursor .. Equal - 1) /= Expected then
            raise Constraint_Error;
         end if;
         Colon := Ada.Strings.Fixed.Index (Payload, ":", From => Equal + 1);
         if Colon = 0 then
            raise Constraint_Error;
         end if;
         Size := Natural'Value (Payload (Equal + 1 .. Colon - 1));
         if Ada.Strings.Fixed.Trim (Size'Image, Ada.Strings.Both) /= Payload (Equal + 1 .. Colon - 1)
           or else Size > 4_096 or else Size >= Payload'Last - Colon + 1
           or else Payload (Colon + Size + 1) /= ASCII.LF
         then
            raise Constraint_Error;
         end if;
         Cursor := Colon + Size + 2;
         return Payload (Colon + 1 .. Colon + Size);
      end Frame;

      function Text_Frame (Name : String) return String is
         Image : constant String := Frame (Name);
      begin
         if Image'Length = 0 or else
           (for some Byte of Image => Byte < ' ' or else Byte = ASCII.DEL)
           or else (for all Byte of Image => Byte = ' ')
         then
            raise Constraint_Error;
         end if;
         return Image;
      end Text_Frame;

      function Read_Number (Name : String) return Natural is
         Image : constant String := Frame (Name);
         Number : constant Natural := Natural'Value (Image);
      begin
         if Ada.Strings.Fixed.Trim (Number'Image, Ada.Strings.Both) /= Image then
            raise Constraint_Error;
         end if;
         return Number;
      end Read_Number;
   begin
      Value := (others => <>);
      if Payload'Length not in 1 .. 16_384 then
         raise Constraint_Error;
      end if;
      if Frame ("schema_version") /= "1" then
         Status := E.Make (E.Framework_Format_Unsupported);
         E.Add_Text (Status, "detail", "unsupported native headless request contract");
         return;
      end if;
      Decoded.Operation_Id := To_Unbounded_String (Text_Frame ("operation_id"));
      Decoded.Project_Directory := To_Unbounded_String (Text_Frame ("project"));
      Decoded.Task_Id := To_Unbounded_String (Text_Frame ("task_id"));
      Decoded.Task_Revision := To_Unbounded_String (Text_Frame ("expected_task_revision"));
      Decoded.Project_Identity := To_Unbounded_String (Text_Frame ("expected_project_identity"));
      Decoded.Source_Fingerprint := To_Unbounded_String (Text_Frame ("expected_source_fingerprint"));
      Decoded.Execution_Policy := To_Unbounded_String (Text_Frame ("execution_policy"));
      Decoded.Timeout_Seconds := Read_Number ("timeout_seconds");
      declare
         Noninteractive : constant String := Frame ("noninteractive");
      begin
         if Noninteractive not in "true" | "false" then
            raise Constraint_Error;
         end if;
         Decoded.Noninteractive := Noninteractive = "true";
      end;
      if Cursor /= Payload'Last + 1 then
         raise Constraint_Error;
      end if;
      Value := Decoded;
      Status := E.Success;
   exception
      when Constraint_Error =>
         Status := E.Make (E.Framework_Integrity_Failed);
         E.Add_Text (Status, "detail", "malformed or incomplete native headless request binding");
   end Decode_Request;
end Model_Runner.Framework.Headless_Operations;
