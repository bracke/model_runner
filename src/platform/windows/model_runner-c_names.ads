--  Names of C functions that differ between hosts.
package Model_Runner.C_Names is
   --  The snprintf that writes a binary64 correctly rounded.
   --  MinGW's own: the system library's rounds a tie away from zero and knows
   --  seventeen digits at most.
   Formatted_Print : constant String := "__mingw_snprintf";

end Model_Runner.C_Names;
