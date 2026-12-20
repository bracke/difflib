with Ada.Containers;
with Ada.Numerics.Discrete_Random;
with Ada.Strings.Unbounded;
with AUnit.Assertions;
with AUnit.Test_Caller;
with AUnit.Test_Fixtures;
with Difflib;

package body Difflib_Suite is

   use Ada.Strings.Unbounded;
   use AUnit.Assertions;
   use type Ada.Containers.Count_Type;
   use type Difflib.Text_Change;

   LF : constant Character := Character'Val (10);

   type Fixture is new AUnit.Test_Fixtures.Test_Fixture with null record;
   package Caller is new AUnit.Test_Caller (Fixture);

   --  New_Text rebuilt from Old_Text and the changes between them: what
   --  any correct change script must give back.
   function Applied
     (Old_Text, New_Text : String;
      Changes            : Difflib.Text_Change_Vectors.Vector) return String
   is
      Old_Lines : constant Difflib.Line_Vectors.Vector := Difflib.Split_Lines (Old_Text);
      New_Lines : constant Difflib.Line_Vectors.Vector := Difflib.Split_Lines (New_Text);
      Result    : Unbounded_String;
      At_Old    : Natural := 0;
   begin
      for Change of Changes loop
         for I in At_Old .. Change.Old_First - 1 loop
            Append (Result, Old_Lines.Element (I));
         end loop;
         for I in Change.New_First .. Change.New_After - 1 loop
            Append (Result, New_Lines.Element (I));
         end loop;
         At_Old := Change.Old_After;
      end loop;
      for I in At_Old .. Natural (Old_Lines.Length) - 1 loop
         Append (Result, Old_Lines.Element (I));
      end loop;
      return To_String (Result);
   end Applied;

   procedure Test_Split_Lines (T : in out Fixture) is
      pragma Unreferenced (T);
      Lines : constant Difflib.Line_Vectors.Vector := Difflib.Split_Lines ("a" & LF & "b" & LF & "c");
   begin
      Assert (Difflib.Split_Lines ("").Is_Empty, "an empty text has no lines");
      Assert (Lines.Length = 3, "three lines");
      Assert (Lines.Element (0) = "a" & LF, "a line keeps its newline");
      Assert (Lines.Element (2) = "c", "an incomplete last line has none");
   end Test_Split_Lines;

   procedure Test_Simple_Changes (T : in out Fixture) is
      pragma Unreferenced (T);
      Old_Text : constant String := "one" & LF & "two" & LF & "three" & LF & "four" & LF;
      Changes  : Difflib.Text_Change_Vectors.Vector;
   begin
      Assert (Difflib.Text_Changes (Old_Text, Old_Text).Is_Empty, "equal texts have no changes");

      Changes := Difflib.Text_Changes (Old_Text, "one" & LF & "two" & LF & "2.5" & LF & "three" & LF & "four" & LF);
      Assert (Changes.Length = 1 and then Changes.First_Element = (2, 2, 2, 3), "an insertion after line two");

      Changes := Difflib.Text_Changes (Old_Text, "one" & LF & "three" & LF & "four" & LF);
      Assert (Changes.Length = 1 and then Changes.First_Element = (1, 2, 1, 1), "a deletion of line two");

      Changes := Difflib.Text_Changes (Old_Text, "one" & LF & "TWO" & LF & "three" & LF & "FOUR" & LF);
      Assert (Changes.Length = 2, "two separate changed lines are two changes");
      Assert (Changes.First_Element = (1, 2, 1, 2), "line two replaced");
      Assert (Changes.Last_Element = (3, 4, 3, 4), "line four replaced");

      Changes := Difflib.Text_Changes ("", Old_Text);
      Assert (Changes.Length = 1 and then Changes.First_Element = (0, 0, 0, 4), "everything added to nothing");
      Changes := Difflib.Text_Changes (Old_Text, "");
      Assert (Changes.Length = 1 and then Changes.First_Element = (0, 4, 0, 0), "everything removed");
   end Test_Simple_Changes;

   procedure Test_Whitespace_Modes (T : in out Fixture) is
      pragma Unreferenced (T);
      Old_Text : constant String := "a  b" & LF & "c" & LF;
      New_Text : constant String := "a b" & LF & "c " & LF;
   begin
      Assert (Difflib.Text_Changes (Old_Text, New_Text).Length = 1, "strictly, both lines differ (one run)");
      Assert
        (Difflib.Text_Changes (Old_Text, New_Text, Whitespace => Difflib.Whitespace_Ignore_Space_Change).Is_Empty,
         "ignoring changes in the amount of space, none");
      Assert
        (Difflib.Text_Changes (Old_Text, New_Text, Whitespace => Difflib.Whitespace_Ignore_All_Space).Is_Empty,
         "ignoring all space, none");
      Assert
        (Difflib.Text_Changes (Old_Text, New_Text, Whitespace => Difflib.Whitespace_Ignore_Space_At_EOL).Length = 1,
         "ignoring space at the end of a line, the first line still differs");
      Assert
        (Difflib.Text_Changes
           ("x" & Character'Val (13) & LF, "x" & LF,
            Whitespace => Difflib.Whitespace_Ignore_CR_At_EOL).Is_Empty,
         "ignoring a carriage return at the end of a line");
      Assert (Difflib.Normalize_Line ("a   b  " & LF, Difflib.Whitespace_Ignore_All_Space)
              = Difflib.Normalize_Line ("ab" & LF, Difflib.Whitespace_Ignore_All_Space),
              "lines equal under a mode fold to the same text");
   end Test_Whitespace_Modes;

   --  Every algorithm, with and without the indent heuristic, on generated
   --  texts: the changes are in order, never touch, and rebuild the new
   --  text from the old.
   procedure Test_Every_Algorithm_Rebuilds (T : in out Fixture) is
      pragma Unreferenced (T);
      subtype Word is Natural range 0 .. 11;
      package Words is new Ada.Numerics.Discrete_Random (Word);
      Gen : Words.Generator;

      function Text (Lines : Natural) return String is
         Result : Unbounded_String;
      begin
         for I in 1 .. Lines loop
            case Words.Random (Gen) is
               when 0      => Append (Result, "" & LF);
               when 1      => Append (Result, "   begin" & LF);
               when 2      => Append (Result, "   end;" & LF);
               when others => Append (Result, "      line" & Word'Image (Words.Random (Gen)) & LF);
            end case;
         end loop;
         return To_String (Result);
      end Text;

      --  Old_Text with a few lines dropped, replaced and added.
      function Edited (Old_Text : String) return String is
         Result : Unbounded_String;
      begin
         for Line of Difflib.Split_Lines (Old_Text) loop
            case Words.Random (Gen) is
               when 0      => null;
               when 1      => Append (Result, "      changed" & LF);
               when 2      => Append (Result, Line & "      added" & LF);
               when others => Append (Result, Line);
            end case;
         end loop;
         return To_String (Result);
      end Edited;
   begin
      Words.Reset (Gen, 20261220);
      for Round in 1 .. 60 loop
         declare
            Old_Text : constant String := Text (Round * 3);
            New_Text : constant String := (if Round mod 7 = 0 then Text (Round * 2) else Edited (Old_Text));
         begin
            for Algorithm in Difflib.Diff_Algorithm loop
               for Heuristic in Boolean loop
                  declare
                     Changes : constant Difflib.Text_Change_Vectors.Vector :=
                       Difflib.Text_Changes (Old_Text, New_Text, Algorithm, Heuristic);
                     Last_Old, Last_New : Integer := -1;
                  begin
                     for Change of Changes loop
                        Assert (Change.Old_First <= Change.Old_After and then Change.New_First <= Change.New_After,
                                "a change's ranges are well formed");
                        Assert (Change.Old_First < Change.Old_After or else Change.New_First < Change.New_After,
                                "a change changes something");
                        Assert (Change.Old_First > Last_Old and then Change.New_First > Last_New,
                                "changes are in order and do not touch");
                        Last_Old := Change.Old_After;
                        Last_New := Change.New_After;
                     end loop;
                     Assert (Applied (Old_Text, New_Text, Changes) = New_Text,
                             Algorithm'Image & " rebuilds the new text, round" & Round'Image);
                  end;
               end loop;
            end loop;
         end;
      end loop;
   end Test_Every_Algorithm_Rebuilds;

   function Suite return AUnit.Test_Suites.Access_Test_Suite is
      Result : constant AUnit.Test_Suites.Access_Test_Suite := AUnit.Test_Suites.New_Suite;
   begin
      Result.Add_Test (Caller.Create ("lines keep their newlines", Test_Split_Lines'Access));
      Result.Add_Test (Caller.Create ("insertions, deletions and replacements", Test_Simple_Changes'Access));
      Result.Add_Test (Caller.Create ("whitespace modes", Test_Whitespace_Modes'Access));
      Result.Add_Test (Caller.Create ("every algorithm rebuilds the new text", Test_Every_Algorithm_Rebuilds'Access));
      return Result;
   end Suite;

end Difflib_Suite;
