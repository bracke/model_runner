separate (Tests.Framework_Cases)
procedure Store_Creation_Belongs_To_One_Session
  (T : in out AUnit.Test_Cases.Test_Case'Class)
is
   pragma Unreferenced (T);
   Project : constant String := Fresh ("creation-session");
   Store : S.Store;
   Reader : S.Store;
   Report : S.Recovery_Report;
   Status : E.Error_Info;
   Identity : Unbounded_String;
begin
   Assert (not S.Created_Here (Store), "an unopened store claims creation");
   S.Create (Store, Project, "", Status);
   Assert (E.Is_Error (Status) and then not S.Created_Here (Store),
           "a refused creation claims ownership");
   S.Create (Store, Project, "Creation session", Status);
   Assert (E.Is_Ok (Status) and then S.Created_Here (Store),
           "a fresh successful creation has no session provenance");
   Identity := To_Unbounded_String (S.Project_Id (Store));
   S.Open_To_Read (Reader, Project, Status);
   Assert (E.Is_Ok (Status) and then not S.Created_Here (Reader),
           "a reader claims another session's creation");
   S.Close (Reader);
   S.Close (Store);
   Assert (not S.Created_Here (Store), "closing a store retains creation ownership");
   S.Open (Store, Project, Report, Status);
   Assert (E.Is_Ok (Status) and then not S.Created_Here (Store),
           "opening existing state claims its creation");
   S.Close (Store);
   --  Simulate a creation interrupted after its identity was committed.
   --  The public recovery path must retain that identity without claiming it.
   Dirs.Delete_File (S.State_Root (Project) & "/format.rec");
   S.Create (Store, Project, "Recovered session", Status);
   Assert (E.Is_Ok (Status) and then S.Project_Id (Store) = To_String (Identity)
           and then not S.Created_Here (Store),
           "recovering a committed identity claims it as newly created");
   S.Close (Store);
   S.Create (Store, Project, "Refused duplicate", Status);
   Assert (Status.Code = E.Framework_Already_Initialized and then not S.Created_Here (Store),
           "a duplicate creation inherits earlier ownership");
end Store_Creation_Belongs_To_One_Session;
