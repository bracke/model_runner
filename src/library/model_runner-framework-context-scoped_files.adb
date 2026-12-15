separate (Model_Runner.Framework.Context)
function Scoped_Files
  (Project : String; Scope : Permissions.Permission_Set) return Item_Vectors.Vector
is
   Found : Item_Vectors.Vector;
   Named : Name_Lists.Vector;
   type Writers is array (Positive range <>) of Permissions.Capability;
begin
   --  An exact file in the effective write scope is useful source context even
   --  when a task describes evidence without naming that file. Directory grants
   --  do not select every file beneath them. This grants no new task authority.
   for Operation of Writers'[Permissions.Write_Source, Permissions.Write_Specs] loop
      if Scope (Operation).Granted then
         for Path of Scope (Operation).Roots loop
            if not Named.Contains (Path)
              and then Permissions.Path_Refusal (Project, Path, True, Scope) = ""
              and then Permissions.Path_Refusal (Project, Path, False, Scope) = ""
              and then Ada.Directories.Exists (Hostkit.Fs.Join (Project, Path))
              and then Ada.Directories."="
                (Ada.Directories.Kind (Hostkit.Fs.Join (Project, Path)), Ada.Directories.Ordinary_File)
            then
               declare
                  Text : Unbounded_String;
                  Got : E.Error_Info;
               begin
                  Files.Read_Text (Hostkit.Fs.Join (Project, Path), Text, Got);
                  if E.Is_Ok (Got) then
                     Found.Append (Context.Item'
                       (Id => To_Unbounded_String ("file:" & Path), Kind => To_Unbounded_String ("source"),
                        Rank => High, Text => Text));
                     Named.Append (Path);
                  end if;
               end;
            end if;
         end loop;
      end if;
   end loop;
   return Found;
end Scoped_Files;
