package Activity is
   procedure Refresh (Root : String; Walking : Boolean := False);
   function Busy (Name : String) return Boolean;
end Activity;
