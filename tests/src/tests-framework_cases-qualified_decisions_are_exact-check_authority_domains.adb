with Jsonlib.Documents;
with Jsonlib.Errors;
with Jsonlib.Parsers;

separate (Tests.Framework_Cases.Qualified_Decisions_Are_Exact)
procedure Check_Authority_Domains is
   package C renames Model_Runner.Framework.Authority_Contracts;
   Parsed : C.Decision;
   Original : R.Item := R.Create
     ("model_runner.qualified-integration-request", 1, "integration_operation-fixture", 1);
   Recovery : R.Item := R.Create ("model_runner.qualified-recovery-request", 1, "recovery-1", 1);
   Golden : constant String := "64a715783efbe8e68eeb4420b0e6d1c40a7fe96ca2383180c253598108c84419";
   Reply : constant String := Replaced
     ("qualified-integration-authorization-v1", "qualified-recovery-authorization-v1");

   procedure Refuse_Recovery (Payload : String; Now : Interfaces.Unsigned_64 := 150) is
   begin
      C.Decode_Decision (C.Recovery, Reply, Hash, "test authority", 150, Parsed, Status);
      C.Decode_Decision (C.Recovery, Payload, Hash, "test authority", Now, Parsed, Status);
      Assert (E.Is_Error (Status) and then Length (Parsed.Authorization_Id) = 0
              and then Parsed.Issued_At = 0 and then Parsed.Expires_At = 0,
              "invalid recovery reply leaked a decision or accepted integration authority");
   end Refuse_Recovery;
   procedure Check_Source_Version is separate;
begin
   Assert (C.Request_Kind (C.Integration) = "qualified-integration-request-v2"
           and then C.Request_Kind (C.Recovery) = "qualified-recovery-request-v1",
           "native authority request domains changed or were shared between integration and recovery");
   C.Decode_Decision (C.Recovery, Reply, Hash, "test authority", 150, Parsed, Status);
   Assert (E.Is_Ok (Status) and then To_String (Parsed.Authorization_Id) = Id,
           "separately named recovery authority cannot be decoded");
   Refuse_Recovery (Good);
   Assert (Status.Code = E.Framework_Format_Unsupported, "integration reply authorized native recovery");
   QI.Decode_Decision (Reply, Hash, "test authority", 150, Value, Status);
   Assert (Status.Code = E.Framework_Format_Unsupported and then Length (Value.Authorization_Id) = 0,
           "recovery reply authorized native integration");
   Refuse_Recovery (Reply, 99);
   Refuse_Recovery (Reply, 200);
   Refuse_Recovery ("{}");
   Refuse_Recovery (Reply (1 .. Reply'Last - 1) & ",""issuer"":""test authority""}");
   Refuse_Recovery (Reply (1 .. Reply'Last - 1) & ",""extra"":true}");
   C.Decode_Historical_Decision (C.Integration, Good, Hash, "test authority", Parsed, Status);
   Assert (E.Is_Ok (Status) and then Parsed.Issued_At = 100 and then Parsed.Expires_At = 200,
           "historical integration decoding changed the original authority deadline");
   C.Decode_Decision (C.Integration, Good, Hash, "test authority", 201, Parsed, Status);
   Assert (E.Is_Error (Status), "historical decoding made an expired integration decision fresh");
   C.Decode_Historical_Decision (C.Recovery, Reply, Hash, "test authority", Parsed, Status);
   Assert (E.Is_Ok (Status) and then Parsed.Issued_At = 100 and then Parsed.Expires_At = 200,
           "historical recovery decoding changed the original authority deadline");
   C.Decode_Historical_Decision (C.Recovery, Good, Hash, "test authority", Parsed, Status);
   Assert (E.Is_Error (Status) and then Length (Parsed.Authorization_Id) = 0,
           "historical recovery decoding accepted integration authority or leaked a partial decision");
   C.Decode_Historical_Decision
     (C.Integration, Replaced ("""issued_at"":""100""", """issued_at"":""0100"""),
      Hash, "test authority", Parsed, Status);
   Assert (E.Is_Error (Status) and then Parsed.Expires_At = 0, "historical issuance was not canonical");
   C.Decode_Historical_Decision
     (C.Integration, Good (1 .. Good'Last - 1) & ",""issued_at"":""100""}",
      Hash, "test authority", Parsed, Status);
   Assert (E.Is_Error (Status) and then Parsed.Expires_At = 0, "historical authority accepted duplicate issuance");
   for Key of F.Name_Lists.Vector'
     (["baseline", "candidate", "coordinator_policy", "execution_operation", "execution_policy", "fence", "generation",
       "integration_operation", "invocation", "issuer", "lease_owner", "lease_resource", "project", "project_directory",
       "qualification", "qualification_sha256", "task", "task_revision", "verifier_sha256", "workspace",
       "workspace_directory"])
   loop
      R.Set (Original, Key, Key & "-fixture");
   end loop;
   R.Set (Original, "candidate", [1 .. 64 => 'a']);
   R.Set (Original, "coordinator_policy", [1 .. 64 => 'b']);
   R.Set (Original, "qualification_sha256", [1 .. 64 => 'c']);
   R.Set (Original, "verifier_sha256", [1 .. 64 => 'd']);
   R.Set (Original, "generation", "18446744073709551615");
   R.Set (Original, "fence", "1");
   R.Set (Original, "project_directory", "/tmp/native-project");
   R.Set (Original, "workspace_directory", "/tmp/native-project/.model_runner/workspaces/one");
   Assert (C.Request_SHA256 (C.Integration, Original) = Golden,
           "shared codec changed the independently frozen A13 native request digest");
   Check_Source_Version;
   for Key of F.Name_Lists.Vector'
     (["integration_request", "integration_request_sha256", "integration_outcome_sha256", "preimage_sha256",
       "integrated_source", "failure_id", "failure_sha256", "recovery_operation", "coordinator_policy",
       "lease_resource", "lease_owner", "fence", "project", "project_directory", "task", "task_revision",
       "generation", "workspace", "invocation", "execution_operation", "integration_operation", "issuer",
       "verifier_sha256", "configuration"])
   loop
      R.Set (Recovery, Key, Key & "-fixture");
   end loop;
   R.Set (Recovery, "integration_request", R.Serialize (Original));
   R.Set (Recovery, "integration_request_sha256", Golden);
   R.Set (Recovery, "recovery_operation", "recovery-1");
   declare
      Doc : Jsonlib.Documents.Document;
      Error : Jsonlib.Errors.Error_Info;
      Raw : constant String := C.Encode_Request (C.Recovery, Recovery);
      Raised : Boolean := False;
   begin
      Jsonlib.Parsers.Parse (Raw, Doc, Error);
      Assert (not Jsonlib.Errors.Failed (Error) and then Jsonlib.Documents.Length (Doc, Doc.Root) = 4,
              "recovery request has incomplete or extended outer members");
      Assert (Jsonlib.Documents.As_String (Doc, Doc.Member (Doc.Root, "kind")) = "qualified-recovery-request-v1"
              and then Jsonlib.Documents.As_String (Doc, Doc.Member (Doc.Root, "request_sha256"))
                = C.Request_SHA256 (C.Recovery, Recovery),
              "recovery envelope does not bind its separate request domain");
      declare
         Reused : Unbounded_String;
      begin
         begin
            Reused := To_Unbounded_String (C.Encode_Request (C.Recovery, Original));
         exception
            when Constraint_Error => Raised := True;
         end;
         Assert (Raised and then Length (Reused) = 0, "an integration binding was reinterpreted as recovery");
      end;
      R.Set (Recovery, "extra", "not a supported native recovery binding");
      begin
         Raised := C.Encode_Request (C.Recovery, Recovery)'Length = 0;
      exception
         when Constraint_Error => Raised := True;
      end;
      Assert (Raised, "extended recovery binding was silently accepted or truncated");
   end;
end Check_Authority_Domains;
