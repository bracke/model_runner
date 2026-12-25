with Quality_Manager.Model;
with Ada.Calendar.Conversions;
with Ada.Strings.Unbounded; use Ada.Strings.Unbounded;
with GNAT.SHA256;
with Jsonlib.Documents;
with Jsonlib.Errors;
with Jsonlib.Parsers;
with Quality_Manager.Production;
with Quality_Manager.Release_Artifacts;
with Quality_Manager.Release_Policy;
with Quality_Manager.Results;
with Audit_Scope;

package body Repair_Authority is
   function Allows
     (Path, Public_Key : String; Work : Quality_Manager.Storage.Schema.Work_Item;
      Maximum_Attempts : Positive; Through_Time : Interfaces.Unsigned_64;
      Low_Risk_Only : Boolean := False) return Boolean is
     (Ceiling (Path, Public_Key, Work, Maximum_Attempts, Through_Time, Low_Risk_Only) > 0);

   function Ceiling
     (Path, Public_Key : String; Work : Quality_Manager.Storage.Schema.Work_Item;
      Maximum_Attempts : Positive; Through_Time : Interfaces.Unsigned_64;
      Low_Risk_Only : Boolean := False) return Natural is
      use Quality_Manager.Results;
      use type Quality_Manager.Model.Workflow_Kind;
      subtype Seconds is Interfaces.Unsigned_64;
      use type Seconds;
      Operator : constant String := "87bea2221843aeb03a0b1c404b289bc1cc62776dda803f37163ac7793cf8b298";
      Doc : Jsonlib.Documents.Document;
      Error : Jsonlib.Errors.Error_Info;
      Status : Operation_Result;
      function Text (Name : String) return String is (Doc.As_String (Doc.Member (Doc.Root, Name)));
      function Number (Name : String) return Seconds is (Seconds (Doc.As_Integer (Doc.Member (Doc.Root, Name))));
   begin
      if Work.Finding_Identities = Audit_Scope.Reference or else Length (Work.Finding_Identities) = 0
        or else not Quality_Manager.Production.Hex (To_String (Work.Work_Id))
        or else Length (Work.Improve_Task_Id) = 0 or else Work.Improve_Revision = 0
      then return 0; end if;
      declare
         Data : constant String := Quality_Manager.Release_Policy.Read_Regular_File (Path);
      begin
         Jsonlib.Parsers.Parse (Data, Doc, Error, (Max_Depth => 3, Max_Length => 4096,
                                                 Duplicates => Jsonlib.Parsers.Refuse_Duplicates));
         if Jsonlib.Errors.Failed (Error) or else Doc.Length (Doc.Root) not in 9 .. 10
           or else Number ("schema_version") /= 1 or else
             (if Text ("kind") = "low-risk-repair-v1" then
                Work.Origin /= Quality_Manager.Model.Campaign or else
                Project_Number (To_String (Work.Project.Canonical_Path)) /= Work.Project.Quality_Project_Id
              else Low_Risk_Only or else Text ("kind") /= "isolated-remediation-v1")
           or else Work.Work_Id /= Text ("work") or else Work.Improve_Content_SHA256 /= Text ("content_sha256")
           or else Work.Improve_Task_Id /= Text ("task") or else Work.Effective_Policy_Digest /= Text ("policy")
           or else Number ("maximum_attempts") /= Seconds (Maximum_Attempts)
         then return 0; end if;
         Quality_Manager.Release_Artifacts.Verify_Exact
           (Path, Public_Key, Operator, GNAT.SHA256.Digest (Data), Status);
         if Status.Kind /= Success then return 0; end if;
         declare
            Now : constant Seconds := Seconds (Ada.Calendar.Conversions.To_Unix_Time_64 (Ada.Calendar.Clock));
         begin
            if Number ("issued") > Now or else Seconds'Max (Now, Through_Time) >= Number ("expires") then
               return 0;
            end if;
            if Doc.Length (Doc.Root) = 9 then return Maximum_Attempts; end if;
            declare
               Base : constant Seconds := Number ("attempt_base");
            begin
               if Text ("kind") /= "low-risk-repair-v1" or else Base = 0
                 or else Base mod Seconds (Maximum_Attempts) /= 0
                 or else Base > Seconds (Positive'Last - Maximum_Attempts)
               then return 0; end if;
               return Natural (Base) + Maximum_Attempts;
            end;
         end;
      end;
   exception
      when others => return 0;
   end Ceiling;
end Repair_Authority;
