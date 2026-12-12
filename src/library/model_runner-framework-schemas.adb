with Ada.Strings.Unbounded;
with Ada.Containers.Vectors;
with Model_Runner.Framework.Identifiers;

package body Model_Runner.Framework.Schemas is

   package E renames Model_Runner.Errors;

   --  What a field holds.
   type Field_Kind is (Text_Field, Number_Field, Identifier_Field, Choice_Field);

   --  What becomes of a field the schema does not name.
   type Unknown_Policy is (Preserve_Unknown, Reject_Unknown);

   type Text_Access is access constant String;

   --  One field a schema names. A name ending in * names every field that
   --  begins with what comes before it. Choices are the words a choice
   --  field may hold, each followed by a space.
   type Field_Rule is record
      Name     : Text_Access;
      Kind     : Field_Kind;
      Required : Boolean;
      Choices  : Text_Access;
   end record;

   type Rule_List is array (Positive range <>) of Field_Rule;
   type Rule_Access is access constant Rule_List;

   type Schema is record
      Id      : Text_Access;
      Version : Positive;
      Policy  : Unknown_Policy;
      Rules   : Rule_Access;
   end record;

   None : constant Text_Access := new String'("");

   function Rule
     (Name     : String;
      Kind     : Field_Kind;
      Required : Boolean;
      Choices  : String := "") return Field_Rule
   is (Name     => new String'(Name),
       Kind     => Kind,
       Required => Required,
       Choices  => (if Choices = "" then None else new String'(Choices)));

   Schemas_Known : constant array (Positive range <>) of Schema :=
     [(Id      => new String'(Root_Schema),
       Version => 1,
       Policy  => Preserve_Unknown,
       Rules   => new Rule_List'
         [Rule ("format", Choice_Field, True, Format_Name & " "),
          Rule ("state_version", Number_Field, True),
          Rule ("created_by", Text_Field, False)]),

      (Id      => new String'(Identity_Schema),
       Version => 1,
       Policy  => Preserve_Unknown,
       Rules   => new Rule_List'
         [Rule ("project_id", Identifier_Field, True),
          Rule ("name", Text_Field, True),
          Rule ("created_at", Text_Field, True)]),

      --  Every field of the counters is a count somebody relies on, so a
      --  field that is not one is refused rather than carried.
      (Id      => new String'(Identifiers.Counters_Schema),
       Version => 1,
       Policy  => Reject_Unknown,
       Rules   => new Rule_List'
         [1 => Rule ("next.*", Number_Field, False)]),

      (Id      => new String'(Fact_Schema),
       Version => 1,
       Policy  => Preserve_Unknown,
       Rules   => new Rule_List'
         [Rule ("key", Text_Field, True),
          Rule ("value", Text_Field, True),
          Rule ("source", Choice_Field, True,
                "explicit template semantic_analysis build_metadata "
                & "naming_convention heuristic observation "),
          Rule ("confidence", Choice_Field, True,
                "authoritative certain probable uncertain "),
          Rule ("origin", Text_Field, False)]),

      (Id      => new String'(Result_Schema),
       Version => 1,
       Policy  => Preserve_Unknown,
       Rules   => new Rule_List'
         [Rule ("result_type", Choice_Field, True,
                "analysis implementation verification diagnostic "
                & "decision_proposal task_proposal impact_report "
                & "integration_report child_result context_report "
                & "bootstrap_report derived_artifact "),
          Rule ("producer", Text_Field, True),
          Rule ("created_at", Text_Field, True),
          Rule ("summary", Text_Field, True),
          Rule ("payload", Text_Field, False),
          Rule ("payload_fingerprint", Text_Field, True),
          Rule ("provenance", Text_Field, False),
          Rule ("references", Text_Field, False),
          Rule ("retired", Text_Field, False),
          Rule ("retired_at", Text_Field, False),
          Rule ("retired_print", Text_Field, False)]),

      --  What a template resolved to. Its declarations are fields named
      --  by their kind and key, which no schema can list ahead of time, so
      --  only the provenance and the fingerprint are required.
      (Id      => new String'(Configuration_Schema),
       Version => 1,
       Policy  => Preserve_Unknown,
       Rules   => new Rule_List'
         [Rule ("template_id", Text_Field, True),
          Rule ("template_version", Text_Field, True),
          Rule ("template_fingerprint", Text_Field, True),
          Rule ("template_origin", Text_Field, True),
          Rule ("template_order", Text_Field, True),
          Rule ("configuration_fingerprint", Text_Field, True)]),

      (Id      => new String'(Qualified_Configuration_Schema),
       Version => 1,
       Policy  => Preserve_Unknown,
       Rules   => new Rule_List'
         [Rule ("template_id", Text_Field, True),
          Rule ("template_version", Text_Field, True),
          Rule ("template_fingerprint", Text_Field, True),
          Rule ("template_origin", Text_Field, True),
          Rule ("template_order", Text_Field, True),
          Rule ("configuration_fingerprint", Text_Field, True),
          Rule ("scalar.work.integrate", Choice_Field, True, "qualified "),
          Rule ("scalar.work.isolation", Choice_Field, True, "workspace "),
          Rule ("scalar.execution.confine_writes", Choice_Field, True, "true "),
          Rule ("scalar.work.qualification_program", Text_Field, True),
          Rule ("scalar.work.qualification_program_sha256", Text_Field, True),
          Rule ("scalar.work.qualification_database", Text_Field, True),
          Rule ("scalar.work.qualification_issuer", Text_Field, True),
          Rule ("scalar.work.qualification_timeout", Number_Field, False)]),

      (Id      => new String'(Index_Schema),
       Version => 1,
       Policy  => Reject_Unknown,
       Rules   => new Rule_List'
         [Rule ("entries", Number_Field, True),
          Rule ("entity.*", Text_Field, False)]),

      (Id      => new String'(Instruction_Schema),
       Version => 1,
       Policy  => Reject_Unknown,
       Rules   => new Rule_List'
         [Rule ("subject", Text_Field, True),
          Rule ("value", Text_Field, True),
          Rule ("overrides", Text_Field, False),
          Rule ("state", Text_Field, True),
          Rule ("given_by", Text_Field, True),
          Rule ("given_at", Text_Field, True),
          Rule ("withdrawn_by", Text_Field, False),
          Rule ("withdrawn_at", Text_Field, False)]),

      (Id      => new String'(Derived_Index_Schema),
       Version => 1,
       Policy  => Reject_Unknown,
       Rules   => new Rule_List'
         [Rule ("source", Text_Field, True),
          Rule ("parts", Text_Field, False),
          Rule ("print", Text_Field, False),
          Rule ("entry.*", Text_Field, False)]),

      --  A derivation: what it is, what it was made from, and its answer.
      --  Its every field means something to its key, so one it does not
      --  name is refused rather than carried.
      (Id      => new String'(Derivation_Schema),
       Version => 1,
       Policy  => Reject_Unknown,
       Rules   => new Rule_List'
         [Rule ("kind", Text_Field, True),
          Rule ("subject", Text_Field, True),
          Rule ("algorithm", Text_Field, True),
          Rule ("version", Text_Field, True),
          Rule ("created_at", Text_Field, True),
          Rule ("result", Identifier_Field, True),
          Rule ("need.*", Text_Field, False),
          Rule ("confirm.*", Text_Field, False)]),

      (Id      => new String'(Observation_Schema),
       Version => 1,
       Policy  => Preserve_Unknown,
       Rules   => new Rule_List'
         [Rule ("kind", Choice_Field, True,
                "finding experiment failure_pattern environment_constraint tool_behavior "
                & "implementation_note "),
          Rule ("summary", Text_Field, False),
          Rule ("status", Choice_Field, True, "active superseded dismissed promoted "),
          Rule ("grounding", Choice_Field, True, "observed reported "),
          Rule ("producer", Choice_Field, True, "agent harness user "),
          Rule ("claim", Text_Field, True),
          Rule ("created_at", Text_Field, True),
          Rule ("seen_at", Text_Field, True),
          Rule ("occurrences", Number_Field, True),
          Rule ("task", Text_Field, False),
          Rule ("generation", Text_Field, False),
          Rule ("agent", Text_Field, False),
          Rule ("parent", Text_Field, False),
          Rule ("invocation", Text_Field, False),
          Rule ("sightings", Text_Field, False),
          Rule ("component", Text_Field, False),
          Rule ("evidence", Text_Field, False),
          Rule ("files", Text_Field, False),
          Rule ("symbols", Text_Field, False),
          Rule ("configuration", Text_Field, False),
          Rule ("superseded_by", Text_Field, False),
          Rule ("similar_to", Text_Field, False),
          Rule ("promoted_to", Text_Field, False),
          Rule ("reason", Text_Field, False),
          Rule ("retired", Text_Field, False)]),

      (Id      => new String'(Derivation_Head_Schema),
       Version => 1,
       Policy  => Reject_Unknown,
       Rules   => new Rule_List'
         [Rule ("kind", Text_Field, True),
          Rule ("subject", Text_Field, True),
          Rule ("key", Identifier_Field, True)]),

      (Id      => new String'(Manifest_Schema),
       Version => 1,
       Policy  => Reject_Unknown,
       Rules   => new Rule_List'
         [Rule ("operations", Number_Field, True),
          Rule ("transaction", Text_Field, False),
          Rule ("op.*", Text_Field, False)]),

      --  An event. What kind it is is checked where it is made, against
      --  the kinds this build knows; a later build's kind is kept and
      --  read back as the word it is.
      (Id      => new String'(Event_Schema),
       Version => 1,
       Policy  => Preserve_Unknown,
       Rules   => new Rule_List'
         [Rule ("event_kind", Text_Field, True),
          Rule ("sequence", Number_Field, True),
          Rule ("subject", Identifier_Field, True),
          Rule ("transaction", Identifier_Field, True),
          Rule ("occurred_at", Text_Field, True),
          Rule ("detail", Text_Field, False)]),

      --  Specifications, requirements and decisions, and each kept
      --  revision of one. Links and what an entity governs are optional
      --  fields; a later build's are kept.
      (Id      => new String'(Intent_Schema),
       Version => 1,
       Policy  => Preserve_Unknown,
       Rules   => new Rule_List'
         [Rule ("kind", Choice_Field, True,
                "specification requirement decision "),
          Rule ("state", Text_Field, True),
          Rule ("title", Text_Field, True),
          Rule ("text", Text_Field, True),
          Rule ("criteria", Text_Field, False),
          Rule ("source", Text_Field, True),
          Rule ("provenance", Text_Field, False),
          Rule ("scope", Text_Field, True),
          Rule ("meaning", Text_Field, True),
          Rule ("supersedes", Text_Field, False),
          Rule ("superseded_by", Text_Field, False),
          Rule ("governs", Text_Field, False),
          Rule ("ruling", Text_Field, False),
          Rule ("overrides", Text_Field, False),
          Rule ("revision_of", Identifier_Field, False),
          Rule ("moved_by", Text_Field, False),
          Rule ("accepted_by", Text_Field, False),
          Rule ("rejected_by", Text_Field, False),
          Rule ("links.*", Text_Field, False)]),

      --  A task's definition: its core fields, and its kind's own as
      --  field.NAME, which the kind's schema in the configuration checks.
      (Id      => new String'(Task_Definition_Schema),
       Version => 1,
       Policy  => Preserve_Unknown,
       Rules   => new Rule_List'
         [Rule ("title", Text_Field, True),
          Rule ("kind", Text_Field, True),
          Rule ("created_by", Text_Field, True),
          --  The order tasks were made in, counted apart from their names,
          --  which are names: TASK-1000 sorts before TASK-999 as text.
          Rule ("created_sequence", Number_Field, False),
          Rule ("origin", Text_Field, False),
          Rule ("component", Text_Field, False),
          Rule ("requirements", Text_Field, False),
          Rule ("depends_on", Text_Field, False),
          Rule ("priority", Number_Field, False),
          Rule ("acceptance", Text_Field, False),
          Rule ("parent", Identifier_Field, False),
          Rule ("notes", Text_Field, False),
          Rule ("derivation_key", Text_Field, False),
          Rule ("field.*", Text_Field, False)]),

      (Id      => new String'(Task_Runtime_Schema),
       Version => 1,
       Policy  => Preserve_Unknown,
       Rules   => new Rule_List'
         [Rule ("state", Text_Field, True),
          Rule ("generation", Number_Field, True),
          Rule ("blocking_reasons", Text_Field, False),
          Rule ("current_failure", Text_Field, False),
          Rule ("failed_files", Text_Field, False),
          Rule ("moved_by", Text_Field, False),
          Rule ("accepted_by", Text_Field, False),
          Rule ("rejected_by", Text_Field, False)]),

      (Id      => new String'(Repository_Schema),
       Version => 1,
       Policy  => Reject_Unknown,
       Rules   => new Rule_List'
         [Rule ("fingerprint", Text_Field, True),
          Rule ("reader", Text_Field, False),
          Rule ("parts", Text_Field, False),
          Rule ("buckets", Text_Field, False),
          Rule ("bucket.*", Text_Field, False),
          Rule ("file.*", Text_Field, False),
          Rule ("symbol.*", Text_Field, False),
          Rule ("relation.*", Text_Field, False)]),

      (Id      => new String'(Manifest_Record_Schema),
       Version => 1,
       Policy  => Preserve_Unknown,
       Rules   => new Rule_List'
         [Rule ("task", Identifier_Field, True),
          Rule ("model_profile", Text_Field, True),
          Rule ("configuration_revision", Number_Field, True),
          Rule ("retrieval", Choice_Field, True, "semantic textual "),
          Rule ("retrieval_derivation", Identifier_Field, False),
          Rule ("retrieval_strategy", Text_Field, False),
          Rule ("budget", Number_Field, True),
          Rule ("estimated_tokens", Number_Field, True),
          Rule ("fingerprint", Text_Field, True),
          Rule ("rendered", Identifier_Field, True),
          Rule ("included.*", Text_Field, False),
          Rule ("included_why.*", Text_Field, False),
          Rule ("excluded.*", Text_Field, False),
          Rule ("applies.*", Number_Field, False),
          Rule ("meaning.*", Text_Field, False),
          Rule ("knowledge.*", Text_Field, False),
          Rule ("knowledge_left.*", Text_Field, False)]),

      (Id      => new String'(Invocation_Schema),
       Version => 1,
       Policy  => Preserve_Unknown,
       Rules   => new Rule_List'
         [Rule ("state", Choice_Field, True,
                "started completed failed cancelled "),
          Rule ("agent", Text_Field, True),
          Rule ("model_profile", Text_Field, True),
          Rule ("context_manifest", Text_Field, True),
          Rule ("result_contract", Text_Field, True),
          Rule ("started_at", Text_Field, True)]),

      (Id      => new String'(Evidence_Schema),
       Version => 1,
       Policy  => Preserve_Unknown,
       Rules   => new Rule_List'
         [Rule ("profile", Text_Field, True),
          Rule ("task", Text_Field, True),
          Rule ("started_at", Text_Field, True),
          Rule ("ended_at", Text_Field, True),
          Rule ("repository_revision", Text_Field, True),
          Rule ("configuration_fingerprint", Text_Field, True),
          Rule ("passed", Choice_Field, True, "true false "),
          Rule ("check.*", Text_Field, False),
          Rule ("diagnostic.*", Text_Field, False),
          Rule ("requirement.*", Number_Field, False),
          Rule ("meaning.*", Text_Field, False),
          Rule ("selection", Identifier_Field, False)]),

      (Id      => new String'(Agent_Schema),
       Version => 1,
       Policy  => Preserve_Unknown,
       Rules   => new Rule_List'
         [Rule ("state", Choice_Field, True, "running completed failed cancelled "),
          Rule ("task", Identifier_Field, True),
          Rule ("started_at", Text_Field, True)]),

      (Id      => new String'(Workspace_Schema),
       Version => 1,
       Policy  => Preserve_Unknown,
       Rules   => new Rule_List'
         [Rule ("backend", Choice_Field, True, "git_worktree file_copy "),
          Rule ("path", Text_Field, True),
          Rule ("base", Text_Field, True),
          Rule ("agent", Text_Field, True),
          Rule ("task", Identifier_Field, True),
          Rule ("status", Choice_Field, True, "active integrated abandoned "),
          Rule ("baseline.*", Text_Field, False)]),

      (Id      => new String'(Readiness_Schema),
       Version => 1,
       Policy  => Reject_Unknown,
       Rules   => new Rule_List'
         [1 => Rule ("task.*", Choice_Field, False, "ready waiting ")]),

      (Id      => new String'(Lease_Schema),
       Version => 1,
       Policy  => Preserve_Unknown,
       Rules   => new Rule_List'
         [Rule ("resource", Text_Field, True),
          Rule ("owner", Text_Field, True),
          Rule ("acquired_at", Text_Field, True),
          Rule ("expires_at", Text_Field, True)]),

      --  The events one consumer has acted on, each a field of its own so
      --  that a record grows by one field an event and is never parsed.
      (Id      => new String'(Consumption_Schema),
       Version => 1,
       Policy  => Reject_Unknown,
       Rules   => new Rule_List'
         [Rule ("consumer", Text_Field, True),
          Rule ("done.*", Text_Field, False)])];

   --  Whether a rule names a field.
   function Names (Item : Field_Rule; Field : String) return Boolean is
      Name : String renames Item.Name.all;
   begin
      if Name (Name'Last) = '*' then
         declare
            Stem : constant String := Name (Name'First .. Name'Last - 1);
         begin
            return Field'Length > Stem'Length
              and then Field (Field'First .. Field'First + Stem'Length - 1)
                         = Stem;
         end;
      end if;
      return Field = Name;
   end Names;

   --  Whether a field's bytes are what its rule says they hold.
   function Holds (Item : Field_Rule; Text : String) return Boolean is
   begin
      case Item.Kind is
         when Text_Field =>
            return True;

         when Number_Field =>
            return Text'Length in 1 .. 9
              and then (for all Char of Text => Char in '0' .. '9');

         when Identifier_Field =>
            return Identifiers.Is_Valid (Text);

         when Choice_Field =>
            declare
               Choices : String renames Item.Choices.all;
               Wanted  : constant String := Text & " ";
            begin
               if Text'Length = 0
                 or else (for some Char of Text => Char = ' ')
               then
                  return False;
               end if;
               for Start in Choices'Range loop
                  if (Start = Choices'First or else Choices (Start - 1) = ' ')
                    and then Start + Wanted'Length - 1 <= Choices'Last
                    and then Choices (Start .. Start + Wanted'Length - 1)
                               = Wanted
                  then
                     return True;
                  end if;
               end loop;
               return False;
            end;
      end case;
   end Holds;

   --  The schema a record names, or zero.
   function Find (Schema_Id : String) return Natural is
   begin
      for Index in Schemas_Known'Range loop
         if Schemas_Known (Index).Id.all = Schema_Id then
            return Index;
         end if;
      end loop;
      return 0;
   end Find;

   ---------------------
   -- Current_Version --
   ---------------------

   function Current_Version (Schema_Id : String) return Natural is
      Which : constant Natural := Find (Schema_Id);
   begin
      return (if Which = 0 then 0 else Schemas_Known (Which).Version);
   end Current_Version;

   --  The registered steps, in the order registered.
   type Step_Entry is record
      Schema_Id : Ada.Strings.Unbounded.Unbounded_String;
      From      : Positive := 1;
      Step      : Migration_Step;
   end record;

   package Step_Vectors is new Ada.Containers.Vectors (Positive, Step_Entry);

   Steps : Step_Vectors.Vector;

   ------------------------
   -- Register_Migration --
   ------------------------

   procedure Register_Migration
     (Schema_Id : String;
      From      : Positive;
      Step      : Migration_Step) is
   begin
      Steps.Append (Step_Entry'(Ada.Strings.Unbounded.To_Unbounded_String (Schema_Id), From, Step));
   end Register_Migration;

   -------------
   -- Migrate --
   -------------

   procedure Migrate
     (Value      : in out Records.Item;
      To_Version : Positive;
      Status     : out Model_Runner.Errors.Error_Info)
   is
      function Refused (Detail : String) return E.Error_Info is
         Made : E.Error_Info := E.Make (E.Framework_Format_Unsupported);
      begin
         E.Add_Text (Made, "path", Records.Schema_Id (Value) & " " & Records.Entity_Id (Value),
                     E.Param_Path);
         E.Add_Integer (Made, "version", Long_Long_Integer (Records.Schema_Version (Value)));
         E.Add_Text (Made, "detail", Detail);
         return Made;
      end Refused;
   begin
      Status := E.Success;
      if Records.Schema_Version (Value) > To_Version then
         Status := Refused ("it is of a later version than wanted");
         return;
      end if;
      while Records.Schema_Version (Value) < To_Version loop
         declare
            Now   : constant Positive := Records.Schema_Version (Value);
            Found : Boolean := False;
         begin
            for One of Steps loop
               if Ada.Strings.Unbounded.To_String (One.Schema_Id) = Records.Schema_Id (Value)
                 and then One.From = Now
               then
                  One.Step (Value, Status);
                  if E.Is_Error (Status) then
                     return;
                  end if;
                  Found := True;
                  exit;
               end if;
            end loop;
            if not Found then
               Status := Refused ("nothing carries it from version" & Positive'Image (Now));
               return;
            elsif Records.Schema_Version (Value) /= Now + 1 then
               Status := Refused ("a step did not carry it one version on");
               return;
            end if;
         end;
      end loop;
   end Migrate;

   --------------
   -- Validate --
   --------------

   procedure Validate
     (Value  : Records.Item;
      Origin : String;
      Status : out Model_Runner.Errors.Error_Info)
   is
      Which : constant Natural := Find (Records.Schema_Id (Value));

      procedure Refuse (Detail : String) is
      begin
         Status := E.Make (E.Framework_Schema_Violation);
         E.Add_Text (Status, "name", Origin, E.Param_Path);
         E.Add_Text (Status, "detail", Detail);
      end Refuse;
   begin
      Status := E.Success;

      if Which = 0 then
         Refuse ("no schema is called " & Records.Schema_Id (Value));
         return;
      end if;

      declare
         Known : Schema renames Schemas_Known (Which);
      begin
         if Records.Schema_Version (Value) > Known.Version then
            Status := E.Make (E.Framework_Format_Unsupported);
            E.Add_Text (Status, "path", Origin, E.Param_Path);
            E.Add_Integer
              (Status, "version",
               Long_Long_Integer (Records.Schema_Version (Value)));
            return;
         end if;

         --  A record of an earlier version has been carried forward by
         --  Migrate before it is read here; one that was not is read
         --  against the current rules as it stands.

         if not Identifiers.Is_Valid (Records.Entity_Id (Value)) then
            Refuse ("its entity " & Records.Entity_Id (Value)
                    & " is not an identifier");
            return;
         elsif Records.Revision (Value) = 0 then
            Refuse ("it has no revision");
            return;
         end if;

         for Item of Known.Rules.all loop
            if Item.Required and then not Records.Has (Value, Item.Name.all)
            then
               Refuse ("it has no " & Item.Name.all);
               return;
            end if;
         end loop;

         for Index in 1 .. Records.Field_Count (Value) loop
            declare
               Field : constant String := Records.Field_Name (Value, Index);
               Named : Boolean := False;
            begin
               for Item of Known.Rules.all loop
                  if Names (Item, Field) then
                     Named := True;
                     --  Text holds anything: its value not fetched, a
                     --  graph's 2.5 million fields took seconds to check.
                     if Item.Kind /= Text_Field and then not Holds (Item, Records.Field_Value (Value, Index)) then
                        Refuse ("its " & Field & " is not what the field"
                                & " holds: it takes "
                                & (case Item.Kind is
                                     when Number_Field     => "a whole number",
                                     when Identifier_Field => "an identifier such as TASK-001",
                                     when Choice_Field     => "one of " & Item.Choices.all,
                                     when Text_Field       => "text"));
                        return;
                     end if;
                  end if;
               end loop;

               if not Named
                 and then Known.Policy = Reject_Unknown
                 and then (for all Char of Field => Char /= ':')
               then
                  Refuse ("it has a field " & Field & " its schema does not"
                          & " name");
                  return;
               end if;
            end;
         end loop;
      end;
   end Validate;

end Model_Runner.Framework.Schemas;
