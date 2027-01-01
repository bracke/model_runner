with GNAT.Directory_Operations;

procedure Each_Entry (Path : String; Visit : not null access procedure (Name : String)) is
   package D renames GNAT.Directory_Operations;
   Dir : D.Dir_Type;
   Name : String (1 .. 4096);
   Last : Natural;
begin
   D.Open (Dir, Path);
   loop
      D.Read (Dir, Name, Last);
      exit when Last = 0;
      if Name (1 .. Last) not in "." | ".." then
         Visit (Name (1 .. Last));
      end if;
   end loop;
   D.Close (Dir);
exception
   when others =>
      if D.Is_Open (Dir) then
         D.Close (Dir);
      end if;
      raise;
end Each_Entry;
