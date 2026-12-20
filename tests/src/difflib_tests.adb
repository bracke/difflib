with Ada.Command_Line;
with AUnit.Reporter.Text;
with AUnit.Run;
with AUnit;
with Difflib_Suite;

procedure Difflib_Tests is
   use type AUnit.Status;
   function Run is new AUnit.Run.Test_Runner_With_Status (Difflib_Suite.Suite);
   Reporter : AUnit.Reporter.Text.Text_Reporter;
begin
   if Run (Reporter) /= AUnit.Success then
      Ada.Command_Line.Set_Exit_Status (Ada.Command_Line.Failure);
   end if;
end Difflib_Tests;
