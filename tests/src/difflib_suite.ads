with AUnit.Test_Suites;

--  The difflib test suite.
package Difflib_Suite is

   --  @return Every difflib test.
   function Suite return AUnit.Test_Suites.Access_Test_Suite;

end Difflib_Suite;
