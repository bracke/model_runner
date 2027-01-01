with Hostkit.Fs;

package body Tests is

   function Slashed (Path : String) return String is
   begin
      if Hostkit.Fs.Executable_Suffix = "" then
         return Path;
      end if;
      return [for Index in Path'Range => (if Path (Index) = '\' then '/' else Path (Index))];
   end Slashed;

end Tests;
