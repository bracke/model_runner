separate (Tests.Framework_Cases.Qualified_Decisions_Are_Exact.Check_Authority_Domains)
procedure Check_Source_Version is
   --  Codec-only fixtures do not establish source freshness or create an integration permit.
   function Binding (Version : Positive) return R.Item is
      Result : R.Item := R.Create
        ("model_runner.qualified-integration-request", Version, R.Entity_Id (Original), 1);
   begin
      for Index in 1 .. R.Field_Count (Original) loop
         R.Set (Result, R.Field_Name (Original, Index), R.Field_Value (Original, Index));
      end loop;
      R.Set (Result, "original_source_sha256", [1 .. 64 => 'e']);
      return Result;
   end Binding;
   Current : R.Item := Binding (2);
   Source_Hash : constant String := C.Request_SHA256 (C.Integration, Current);
   Raw : constant String := C.Encode_Request (C.Integration, Current);

   procedure Reject (Value : R.Item) is
      Raised : Boolean := False;
   begin
      Assert (not C.Request_Binding_Valid (C.Integration, Value), "invalid source-bound request shape accepted");
      begin
         declare Text : constant String := C.Encode_Request (C.Integration, Value); begin
            Assert (Text = "", "invalid source request returned an envelope");
         end;
      exception
         when Constraint_Error => Raised := True;
      end;
      Assert (Raised, "invalid source-bound request was encoded");
   end Reject;
begin
   Assert (Ada.Strings.Fixed.Index
             (Model_Runner.CLI.Headless_Work.Capabilities,
              """qualified_integration_contract"":""qualified-integration-v2""") > 0,
           "native capabilities advertise a weaker integration authority contract");
   Assert (C.Request_Binding_Valid (C.Integration, Current) and then R.Field_Count (Current) = 22,
           "current complete source binding is unsupported");
   Assert (Ada.Strings.Fixed.Index (Raw, """schema_version"":2") > 0
           and then Ada.Strings.Fixed.Index (Raw, "qualified-integration-request-v2") > 0
           and then Ada.Strings.Fixed.Index (Raw, "original_source_sha256") > 0
           and then Source_Hash /= Golden, "source binding reused a legacy domain or omitted the original digest");
   Assert (Ada.Strings.Fixed.Index (C.Encode_Request (C.Integration, Original),
                                  "qualified-integration-request-v1") > 0,
           "historical request encoding was upgraded or relabelled");
   R.Set (Current, "original_source_sha256", [1 .. 64 => 'f']);
   Assert (C.Request_SHA256 (C.Integration, Current) /= Source_Hash, "original source digest was not bound");
   for Invalid of F.Name_Lists.Vector'(["", "not-sha256", String'[1 .. 63 => 'e'], String'[1 .. 64 => 'E']]) loop
      R.Set (Current, "original_source_sha256", Invalid);
      Reject (Current);
   end loop;
   Current := Binding (2);
   R.Remove (Current, "original_source_sha256");
   Reject (Current);
   Current := Binding (2);
   R.Set (Current, "unknown", "extra");
   Reject (Current);
   Current := Binding (2);
   R.Remove (Current, "baseline");
   R.Set (Current, "unknown", "same member count");
   Reject (Current);
   Reject (Binding (1));
   Reject (Binding (3));
   Current := Binding (2);
   Assert (not C.Request_Binding_Valid (C.Integration, Current, Retained_Authorization => True),
           "request without an original reply was treated as retained authorization");
   R.Set (Current, "authorization_reply", Good);
   Assert (C.Request_Binding_Valid (C.Integration, Current, Retained_Authorization => True)
           and then not C.Request_Binding_Valid (C.Recovery, Current, Retained_Authorization => True),
           "retained current integration shape was lost or confused with recovery");
   Assert (C.Request_SHA256 (C.Integration, Original) = Golden and then R.Field_Count (Original) = 21,
           "historical request bytes or SHA-256 changed after current request validation");
end Check_Source_Version;
