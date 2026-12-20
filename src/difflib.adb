with Ada.Containers.Indefinite_Ordered_Maps;

package body Difflib is

   --  Line -> equivalence class, git's minimal-perfect-hash of a record.
   package Class_Maps is new Ada.Containers.Indefinite_Ordered_Maps
     (Key_Type     => String,
      Element_Type => Natural);

   function Split_Lines (Text : String) return Line_Vectors.Vector is
      Result : Line_Vectors.Vector;
      Start  : Natural := Text'First;
      Stop   : Natural;
   begin
      if Text'Length = 0 then
         return Result;
      end if;

      while Start <= Text'Last loop
         Stop := Start;
         while Stop <= Text'Last and then Text (Stop) /= Character'Val (10) loop
            Stop := Stop + 1;
         end loop;

         if Stop <= Text'Last then
            Result.Append (Text (Start .. Stop));
            Start := Stop + 1;
         else
            Result.Append (Text (Start .. Text'Last));
            Start := Text'Last + 1;
         end if;
      end loop;

      return Result;
   end Split_Lines;

   type Changed_Array is array (Integer range <>) of Boolean;

   --  git's xdl_fall_back_diff: run the classic (Myers) diff over one region
   --  of the two files as if it were a pair of standalone files, overwriting
   --  that region's changed flags.  Histogram diff falls back to this, and so
   --  does change compaction when it has merged two groups.
   procedure Myers_Region
     (Lines1, Lines2         : Line_Vectors.Vector;
      First1, Count1         : Integer;
      First2, Count2         : Integer;
      Changed1, Changed2     : in out Changed_Array);

   --  A group of changed lines: Start is the first changed line, Stop the
   --  first unchanged line after it (Stop = Start for an empty group).
   type Change_Group is record
      Start : Integer;
      Stop  : Integer;
   end record;

   function Is_Changed (Flags : Changed_Array; Index : Integer) return Boolean
   is (Index in Flags'Range and then Flags (Index));

   procedure Group_Init (Flags : Changed_Array; Group : out Change_Group) is
   begin
      Group := (Start => 0, Stop => 0);
      while Is_Changed (Flags, Group.Stop) loop
         Group.Stop := Group.Stop + 1;
      end loop;
   end Group_Init;

   function Group_Next
     (Flags : Changed_Array;
      Count : Natural;
      Group : in out Change_Group) return Boolean is
   begin
      if Group.Stop = Count then
         return False;
      end if;

      Group.Start := Group.Stop + 1;
      Group.Stop := Group.Start;
      while Is_Changed (Flags, Group.Stop) loop
         Group.Stop := Group.Stop + 1;
      end loop;

      return True;
   end Group_Next;

   function Group_Previous
     (Flags : Changed_Array;
      Group : in out Change_Group) return Boolean is
   begin
      if Group.Start = 0 then
         return False;
      end if;

      Group.Stop := Group.Start - 1;
      Group.Start := Group.Stop;
      while Is_Changed (Flags, Group.Start - 1) loop
         Group.Start := Group.Start - 1;
      end loop;

      return True;
   end Group_Previous;

   function Group_Slide_Down
     (Flags : in out Changed_Array;
      Lines : Line_Vectors.Vector;
      Count : Natural;
      Group : in out Change_Group) return Boolean is
   begin
      if Group.Stop < Count
        and then Lines.Element (Group.Start) = Lines.Element (Group.Stop)
      then
         Flags (Group.Start) := False;
         Group.Start := Group.Start + 1;
         Flags (Group.Stop) := True;
         Group.Stop := Group.Stop + 1;
         while Is_Changed (Flags, Group.Stop) loop
            Group.Stop := Group.Stop + 1;
         end loop;
         return True;
      else
         return False;
      end if;
   end Group_Slide_Down;

   function Group_Slide_Up
     (Flags : in out Changed_Array;
      Lines : Line_Vectors.Vector;
      Group : in out Change_Group) return Boolean is
   begin
      if Group.Start > 0
        and then Lines.Element (Group.Start - 1)
                 = Lines.Element (Group.Stop - 1)
      then
         Group.Start := Group.Start - 1;
         Flags (Group.Start) := True;
         Group.Stop := Group.Stop - 1;
         Flags (Group.Stop) := False;
         while Is_Changed (Flags, Group.Start - 1) loop
            Group.Start := Group.Start - 1;
         end loop;
         return True;
      else
         return False;
      end if;
   end Group_Slide_Up;

   --  git's indent heuristic (xdiff/xdiffi.c).  `git diff` enables it by
   --  default (diff.indentHeuristic, on since git 2.14); the merge machinery
   --  runs xdiff with flags = 0 and does not.  When a change group can slide,
   --  it scores every position it could sit at and picks the one that reads
   --  best -- preferring splits at blank lines and at sensible indentation.
   Max_Indent : constant := 200;
   Max_Blanks : constant := 20;

   Start_Of_File_Penalty : constant := 1;
   End_Of_File_Penalty   : constant := 21;
   Total_Blank_Weight    : constant := -30;
   Post_Blank_Weight     : constant := 6;
   Relative_Indent_Penalty            : constant := -4;
   Relative_Indent_With_Blank_Penalty : constant := 10;
   Relative_Outdent_Penalty            : constant := 24;
   Relative_Outdent_With_Blank_Penalty : constant := 17;
   Relative_Dedent_Penalty             : constant := 23;
   Relative_Dedent_With_Blank_Penalty  : constant := 17;
   Indent_Weight : constant := 60;
   Indent_Heuristic_Max_Sliding : constant := 100;

   --  Indent of a line in columns (TAB advances to the next multiple of 8),
   --  or -1 when the line is blank or all whitespace.
   function Get_Indent (Line : String) return Integer is
      Result : Integer := 0;
   begin
      for C of Line loop
         if not (C = ' ' or else C = ASCII.HT or else C = ASCII.LF
                 or else C = ASCII.CR or else C = ASCII.VT
                 or else C = ASCII.FF)
         then
            return Result;
         elsif C = ' ' then
            Result := Result + 1;
         elsif C = ASCII.HT then
            Result := Result + 8 - (Result mod 8);
         end if;
         if Result >= Max_Indent then
            return Max_Indent;
         end if;
      end loop;
      return -1;   --  whitespace only
   end Get_Indent;

   type Split_Measurement is record
      End_Of_File : Boolean := False;
      Indent      : Integer := -1;
      Pre_Blank   : Integer := 0;
      Pre_Indent  : Integer := -1;
      Post_Blank  : Integer := 0;
      Post_Indent : Integer := -1;
   end record;

   type Split_Score is record
      Effective_Indent : Integer := 0;
      Penalty          : Integer := 0;
   end record;

   procedure Measure_Split
     (Lines : Line_Vectors.Vector;
      Split : Integer;
      M     : out Split_Measurement)
   is
      Count : constant Integer := Integer (Lines.Length);
   begin
      M := (others => <>);

      if Split >= Count then
         M.End_Of_File := True;
         M.Indent := -1;
      else
         M.End_Of_File := False;
         M.Indent := Get_Indent (Lines.Element (Split));
      end if;

      M.Pre_Blank := 0;
      M.Pre_Indent := -1;
      for I in reverse 0 .. Split - 1 loop
         M.Pre_Indent := Get_Indent (Lines.Element (I));
         exit when M.Pre_Indent /= -1;
         M.Pre_Blank := M.Pre_Blank + 1;
         if M.Pre_Blank = Max_Blanks then
            M.Pre_Indent := 0;
            exit;
         end if;
      end loop;

      M.Post_Blank := 0;
      M.Post_Indent := -1;
      for I in Split + 1 .. Count - 1 loop
         M.Post_Indent := Get_Indent (Lines.Element (I));
         exit when M.Post_Indent /= -1;
         M.Post_Blank := M.Post_Blank + 1;
         if M.Post_Blank = Max_Blanks then
            M.Post_Indent := 0;
            exit;
         end if;
      end loop;
   end Measure_Split;

   procedure Score_Add_Split
     (M : Split_Measurement; S : in out Split_Score)
   is
      Post_Blank, Total_Blank, Indent : Integer;
      Any_Blanks : Boolean;
   begin
      if M.Pre_Indent = -1 and then M.Pre_Blank = 0 then
         S.Penalty := S.Penalty + Start_Of_File_Penalty;
      end if;

      if M.End_Of_File then
         S.Penalty := S.Penalty + End_Of_File_Penalty;
      end if;

      Post_Blank := (if M.Indent = -1 then 1 + M.Post_Blank else 0);
      Total_Blank := M.Pre_Blank + Post_Blank;

      S.Penalty := S.Penalty + Total_Blank_Weight * Total_Blank;
      S.Penalty := S.Penalty + Post_Blank_Weight * Post_Blank;

      Indent := (if M.Indent /= -1 then M.Indent else M.Post_Indent);
      Any_Blanks := Total_Blank /= 0;

      S.Effective_Indent := S.Effective_Indent + Indent;

      if Indent = -1 or else M.Pre_Indent = -1 then
         null;
      elsif Indent > M.Pre_Indent then
         S.Penalty := S.Penalty +
           (if Any_Blanks then Relative_Indent_With_Blank_Penalty
            else Relative_Indent_Penalty);
      elsif Indent = M.Pre_Indent then
         null;
      elsif M.Post_Indent /= -1 and then M.Post_Indent > Indent then
         S.Penalty := S.Penalty +
           (if Any_Blanks then Relative_Outdent_With_Blank_Penalty
            else Relative_Outdent_Penalty);
      else
         S.Penalty := S.Penalty +
           (if Any_Blanks then Relative_Dedent_With_Blank_Penalty
            else Relative_Dedent_Penalty);
      end if;
   end Score_Add_Split;

   function Score_Cmp (S1, S2 : Split_Score) return Integer is
      Cmp : constant Integer :=
        (if S1.Effective_Indent > S2.Effective_Indent then 1
         elsif S1.Effective_Indent < S2.Effective_Indent then -1
         else 0);
   begin
      return Indent_Weight * Cmp + (S1.Penalty - S2.Penalty);
   end Score_Cmp;

   --  git's xdl_change_compact (xdiff/xdiffi.c): slide every change group as
   --  far down as it will go, then back up to the last position where it lines
   --  up with a change group on the other side.  Both sides are compacted the
   --  same way, so the two change scripts agree on where a change begins --
   --  which is what keeps merge hunks (and rerere's preimage) aligned with
   --  git's.  git runs the merge diff with flags = 0, so the indent heuristic
   --  is deliberately not applied here.
   --  Indent_Lines are the lines the indent heuristic measures: the unfolded
   --  originals when a whitespace mode folded Lines for comparison (xdiff
   --  compares hashed records but measures the raw bytes).
   procedure Change_Compact
     (Flags            : in out Changed_Array;
      Lines            : Line_Vectors.Vector;
      Other_Flags      : in out Changed_Array;
      Other_Lines      : Line_Vectors.Vector;
      Histogram        : Boolean;
      Indent_Heuristic : Boolean := False;
      Indent_Lines     : Line_Vectors.Vector := Line_Vectors.Empty_Vector)
   is
      Measured    : constant Line_Vectors.Vector :=
        (if Indent_Lines.Is_Empty then Lines else Indent_Lines);
      Count       : constant Natural := Natural (Lines.Length);
      Other_Count : constant Natural := Natural (Other_Lines.Length);
      Group, Other_Group : Change_Group;
      Group_Origin       : Change_Group;
      Earliest_Stop      : Integer;
      Matching_Other     : Integer;
      Group_Size         : Integer;
   begin
      Group_Init (Flags, Group);
      Group_Init (Other_Flags, Other_Group);

      loop
         if Group.Stop /= Group.Start then
            Group_Origin := Group;

            loop
               Group_Size := Group.Stop - Group.Start;
               Matching_Other := -1;

               --  Shift the group as far up as it goes.
               while Group_Slide_Up (Flags, Lines, Group) loop
                  exit when not Group_Previous (Other_Flags, Other_Group);
               end loop;

               Earliest_Stop := Group.Stop;
               if Other_Group.Stop > Other_Group.Start then
                  Matching_Other := Group.Stop;
               end if;

               --  Then as far down as it goes, remembering the last stop that
               --  aligned with a non-empty group on the other side.
               while Group_Slide_Down (Flags, Lines, Count, Group) loop
                  exit when not Group_Next
                    (Other_Flags, Other_Count, Other_Group);
                  if Other_Group.Stop > Other_Group.Start then
                     Matching_Other := Group.Stop;
                  end if;
               end loop;

               --  Sliding may have swallowed a neighbouring group; redo.
               exit when Group_Size = Group.Stop - Group.Start;
            end loop;

            if Group.Stop = Earliest_Stop then
               null;   --  the group could not be shifted at all
            elsif Matching_Other /= -1 then
               --  Slide back up to line up with the other side's group, so a
               --  single change does not get split into an add and a delete.
               while Other_Group.Stop = Other_Group.Start loop
                  exit when not Group_Slide_Up (Flags, Lines, Group);
                  exit when not Group_Previous (Other_Flags, Other_Group);
               end loop;

            elsif Indent_Heuristic then
               --  Nothing to line up with, but the group can move: score every
               --  position it could sit at and slide back to the best one.
               --  (The group is currently as far down as it will go, so only
               --  upward shifts are considered.)
               declare
                  Shift      : Integer;
                  Best_Shift : Integer := -1;
                  Best_Score : Split_Score;
                  Size       : constant Integer := Group.Stop - Group.Start;
               begin
                  Shift := Earliest_Stop;
                  if Group.Stop - Size - 1 > Shift then
                     Shift := Group.Stop - Size - 1;
                  end if;
                  if Group.Stop - Indent_Heuristic_Max_Sliding > Shift then
                     Shift := Group.Stop - Indent_Heuristic_Max_Sliding;
                  end if;

                  while Shift <= Group.Stop loop
                     declare
                        M     : Split_Measurement;
                        Score : Split_Score;
                     begin
                        Measure_Split (Measured, Shift, M);
                        Score_Add_Split (M, Score);
                        Measure_Split (Measured, Shift - Size, M);
                        Score_Add_Split (M, Score);

                        if Best_Shift = -1
                          or else Score_Cmp (Score, Best_Score) <= 0
                        then
                           Best_Score := Score;
                           Best_Shift := Shift;
                        end if;
                     end;
                     Shift := Shift + 1;
                  end loop;

                  while Group.Stop > Best_Shift loop
                     exit when not Group_Slide_Up (Flags, Lines, Group);
                     exit when not Group_Previous (Other_Flags, Other_Group);
                  end loop;
               end;
            end if;

            --  Sliding may have merged groups, and the combined group can now
            --  have matching lines on both sides that the original groups did
            --  not.  git re-diffs it -- but only for histogram diff, whose LCS
            --  admits that; Myers is already minimal, so it cannot happen.
            if Histogram
              and then Other_Group.Stop /= Other_Group.Start
              and then (Group.Start /= Group_Origin.Start
                        or else Group.Stop /= Group_Origin.Stop)
            then
               Myers_Region
                 (Lines1   => Lines,
                  Lines2   => Other_Lines,
                  First1   => Group.Start,
                  Count1   => Group.Stop - Group.Start,
                  First2   => Other_Group.Start,
                  Count2   => Other_Group.Stop - Other_Group.Start,
                  Changed1 => Flags,
                  Changed2 => Other_Flags);
            end if;
         end if;

         exit when not Group_Next (Flags, Count, Group);
         exit when not Group_Next (Other_Flags, Other_Count, Other_Group);
      end loop;
   end Change_Compact;

   function Is_Space (C : Character) return Boolean is
     (C = ' ' or else C = ASCII.HT or else C = ASCII.LF
      or else C = ASCII.CR or else C = ASCII.VT or else C = ASCII.FF);

   --  The whitespace-folded form of a line: two lines compare equal under a
   --  given ignore-whitespace mode exactly when their folded forms are equal.
   --  This is git's xdl_recmatch expressed as a normalisation, which is how
   --  xdiff itself hashes records (whitespace flags feed the record hash), so
   --  every comparison downstream -- classification, change compaction,
   --  conflict refinement -- folds the same way.  Emission always uses the
   --  original, unfolded lines.
   function Normalize_Line
     (Line : String; Mode : Whitespace_Mode) return String is
   begin
      case Mode is
         when Whitespace_Strict =>
            return Line;

         when Whitespace_Ignore_All_Space =>
            declare
               Result : String (1 .. Line'Length);
               Last   : Natural := 0;
            begin
               for C of Line loop
                  if not Is_Space (C) then
                     Last := Last + 1;
                     Result (Last) := C;
                  end if;
               end loop;
               return Result (1 .. Last);
            end;

         when Whitespace_Ignore_Space_Change =>
            --  Every run of whitespace collapses to one space; trailing
            --  whitespace drops out entirely.
            declare
               Result : String (1 .. Line'Length);
               Last   : Natural := 0;
               I      : Natural := Line'First;
            begin
               while I <= Line'Last loop
                  if Is_Space (Line (I)) then
                     while I <= Line'Last and then Is_Space (Line (I)) loop
                        I := I + 1;
                     end loop;
                     if I <= Line'Last then
                        Last := Last + 1;
                        Result (Last) := ' ';
                     end if;
                  else
                     Last := Last + 1;
                     Result (Last) := Line (I);
                     I := I + 1;
                  end if;
               end loop;
               return Result (1 .. Last);
            end;

         when Whitespace_Ignore_Space_At_EOL =>
            declare
               Last : Natural := Line'Last;
            begin
               while Last >= Line'First and then Is_Space (Line (Last)) loop
                  Last := Last - 1;
               end loop;
               return Line (Line'First .. Last);
            end;

         when Whitespace_Ignore_CR_At_EOL =>
            --  Only a CR that terminates a complete line is ignorable; a CR
            --  ending an incomplete last line is content.
            if Line'Length >= 2
              and then Line (Line'Last) = ASCII.LF
              and then Line (Line'Last - 1) = ASCII.CR
            then
               return Line (Line'First .. Line'Last - 2) & ASCII.LF;
            end if;
            return Line;
      end case;
   end Normalize_Line;

   function Normalize_Lines
     (Lines : Line_Vectors.Vector; Mode : Whitespace_Mode)
      return Line_Vectors.Vector
   is
      Result : Line_Vectors.Vector;
   begin
      if Mode = Whitespace_Strict then
         return Lines;
      end if;

      for Line of Lines loop
         Result.Append (Normalize_Line (Line, Mode));
      end loop;
      return Result;
   end Normalize_Lines;

   --  git's xdl_bogosqrt: the shift-based integer square-root approximation
   --  xdiff uses to size its heuristic limits.
   function Bogosqrt (N : Natural) return Natural is
      Result    : Natural := 1;
      Remaining : Natural := N;
   begin
      while Remaining > 0 loop
         Result := Result * 2;
         Remaining := Remaining / 4;
      end loop;
      return Result;
   end Bogosqrt;

   --  git's xdl_do_diff (xdiff/xdiffi.c + xprepare.c): classify the lines into
   --  equivalence classes, trim the common head and tail, discard records that
   --  cannot possibly match (xdl_cleanup_records), then run Myers' O(ND)
   --  divide-and-conquer (xdl_recs_cmp/xdl_split) over what is left, marking
   --  the changed lines on each side.  Reproducing xdiff here -- rather than
   --  taking any equally minimal script -- is what makes version's hunks (and
   --  therefore its conflicts) land where git's do.
   procedure Myers_Changed
     (Lines1, Lines2 : Line_Vectors.Vector;
      Need_Min       : Boolean;
      Changed1       : in out Changed_Array;
      Changed2       : in out Changed_Array)
   is
      Snake_Cnt : constant := 20;    --  XDL_SNAKE_CNT
      Heur_Min  : constant := 256;   --  XDL_HEUR_MIN_COST
      Max_Eqlimit    : constant := 1024;  --  XDL_MAX_EQLIMIT
      Simscan_Window : constant := 100;   --  XDL_SIMSCAN_WINDOW
      Kpdis_Run      : constant := 4;     --  XDL_KPDIS_RUN
      Line_Max : constant Integer := Integer'Last / 4;

      N1 : constant Natural := Natural (Lines1.Length);
      N2 : constant Natural := Natural (Lines2.Length);

      type Index_Array is array (Integer range <>) of Integer;

      --  Equivalence class of each line, and how often each class occurs on
      --  either side (git's minimal_perfect_hash + rcrec->len1/len2).
      Class1 : Index_Array (0 .. N1 - 1) := [others => 0];
      Class2 : Index_Array (0 .. N2 - 1) := [others => 0];
      Count1 : Index_Array (0 .. N1 + N2) := [others => 0];
      Count2 : Index_Array (0 .. N1 + N2) := [others => 0];

      Classes    : Class_Maps.Map;
      Next_Class : Natural := 0;

      procedure Classify
        (Lines : Line_Vectors.Vector;
         Class : in out Index_Array;
         Count : in out Index_Array)
      is
         use Class_Maps;
      begin
         for I in 0 .. Natural (Lines.Length) - 1 loop
            declare
               Line   : constant String := Lines.Element (I);
               Cursor : constant Class_Maps.Cursor := Classes.Find (Line);
               Id     : Natural;
            begin
               if Cursor = No_Element then
                  Id := Next_Class;
                  Classes.Insert (Line, Id);
                  Next_Class := Next_Class + 1;
               else
                  Id := Element (Cursor);
               end if;
               Class (I) := Id;
               Count (Id) := Count (Id) + 1;
            end;
         end loop;
      end Classify;

      --  Records surviving the cleanup, as indices into the original lines
      --  (git's reference_index); the diff proper runs over these only.
      Ref1 : Index_Array (0 .. N1) := [others => 0];
      Ref2 : Index_Array (0 .. N2) := [others => 0];
      NRef1 : Natural := 0;
      NRef2 : Natural := 0;

      function Hash1 (I : Integer) return Integer is (Class1 (Ref1 (I)));
      function Hash2 (I : Integer) return Integer is (Class2 (Ref2 (I)));

      type Action_Kind is (Discard, Keep, Investigate);
      type Action_Array is array (Integer range <>) of Action_Kind;

      --  git's xdl_clean_mmatch: a multi-match line is only discarded when it
      --  sits inside a run of non-matching lines.
      function Clean_Mmatch
        (Action : Action_Array; I : Integer; Len : Integer) return Boolean
      is
         S : Integer := 0;
         E : Integer := Len - 1;
         R : Integer;
         RDis0, RPDis0, RDis1, RPDis1 : Integer;
      begin
         if I - S > Simscan_Window then
            S := I - Simscan_Window;
         end if;
         if E - I > Simscan_Window then
            E := I + Simscan_Window;
         end if;

         R := 1;
         RDis0 := 0;
         RPDis0 := 1;
         while I - R >= S loop
            exit when Action (I - R) = Keep;
            if Action (I - R) = Discard then
               RDis0 := RDis0 + 1;
            else
               RPDis0 := RPDis0 + 1;
            end if;
            R := R + 1;
         end loop;

         if RDis0 = 0 then
            return False;
         end if;

         R := 1;
         RDis1 := 0;
         RPDis1 := 1;
         while I + R <= E loop
            exit when Action (I + R) = Keep;
            if Action (I + R) = Discard then
               RDis1 := RDis1 + 1;
            else
               RPDis1 := RPDis1 + 1;
            end if;
            R := R + 1;
         end loop;

         if RDis1 = 0 then
            return False;
         end if;

         RDis1 := RDis1 + RDis0;
         RPDis1 := RPDis1 + RPDis0;
         return RPDis1 * Kpdis_Run < RPDis1 + RDis1;
      end Clean_Mmatch;
   begin
      if N1 = 0 and then N2 = 0 then
         return;
      end if;

      Classify (Lines1, Class1, Count1);
      Classify (Lines2, Class2, Count2);

      --  xdl_trim_ends: the common head and tail can never change.
      declare
         Limit  : constant Integer := Integer'Min (N1, N2);
         DStart : Integer := 0;
         Suffix : Integer := 0;
         Off, Len1, Len2 : Integer;
      begin
         while DStart < Limit
           and then Class1 (DStart) = Class2 (DStart)
         loop
            DStart := DStart + 1;
         end loop;

         while Suffix < Limit - DStart
           and then Class1 (N1 - Suffix - 1) = Class2 (N2 - Suffix - 1)
         loop
            Suffix := Suffix + 1;
         end loop;

         Off := DStart;
         Len1 := (N1 - Suffix - 1) - Off + 1;
         Len2 := (N2 - Suffix - 1) - Off + 1;
         if Len1 < 0 then
            Len1 := 0;
         end if;
         if Len2 < 0 then
            Len2 := 0;
         end if;

         --  xdl_cleanup_records: lines with no counterpart at all are changed
         --  outright; lines with too many counterparts are only discarded when
         --  they sit in a run of such lines.
         declare
            Action1 : Action_Array (0 .. Integer'Max (Len1 - 1, 0));
            Action2 : Action_Array (0 .. Integer'Max (Len2 - 1, 0));
            MLim1 : constant Integer :=
              (if Need_Min then Integer'Last
               else Integer'Min (Bogosqrt (N1), Max_Eqlimit));
            MLim2 : constant Integer :=
              (if Need_Min then Integer'Last
               else Integer'Min (Bogosqrt (N2), Max_Eqlimit));
            NM : Integer;
            Act : Action_Kind;
         begin
            for I in 0 .. Len1 - 1 loop
               NM := Count2 (Class1 (I + Off));
               Action1 (I) :=
                 (if NM = 0 then Discard
                  elsif NM < MLim1 then Keep
                  else Investigate);
            end loop;
            for I in 0 .. Len2 - 1 loop
               NM := Count1 (Class2 (I + Off));
               Action2 (I) :=
                 (if NM = 0 then Discard
                  elsif NM < MLim2 then Keep
                  else Investigate);
            end loop;

            for I in 0 .. Len1 - 1 loop
               Act := Action1 (I);
               if Act = Investigate then
                  Act := (if Clean_Mmatch (Action1, I, Len1)
                          then Discard else Keep);
               end if;
               if Act = Keep then
                  Ref1 (NRef1) := I + Off;
                  NRef1 := NRef1 + 1;
               else
                  Changed1 (I + Off) := True;
               end if;
            end loop;

            for I in 0 .. Len2 - 1 loop
               Act := Action2 (I);
               if Act = Investigate then
                  Act := (if Clean_Mmatch (Action2, I, Len2)
                          then Discard else Keep);
               end if;
               if Act = Keep then
                  Ref2 (NRef2) := I + Off;
                  NRef2 := NRef2 + 1;
               else
                  Changed2 (I + Off) := True;
               end if;
            end loop;
         end;
      end;

      --  The Myers search itself, over the surviving records.
      declare
         NDiags : constant Integer := NRef1 + NRef2 + 3;
         MxCost : constant Integer :=
           Integer'Max (Bogosqrt (NDiags), 256);   --  XDL_MAX_COST_MIN
         KVDF : Index_Array (-(NRef2 + 1) .. NRef1 + 1) := [others => 0];
         KVDB : Index_Array (-(NRef2 + 1) .. NRef1 + 1) := [others => 0];

         procedure Split
           (Off1, Lim1, Off2, Lim2 : Integer;
            Want_Min               : Boolean;
            Split1, Split2         : out Integer;
            Min_Lo, Min_Hi         : out Boolean)
         is
            DMin : constant Integer := Off1 - Lim2;
            DMax : constant Integer := Lim1 - Off2;
            FMid : constant Integer := Off1 - Off2;
            BMid : constant Integer := Lim1 - Lim2;
            Odd  : constant Boolean := ((FMid - BMid) mod 2) /= 0;
            FMin : Integer := FMid;
            FMax : Integer := FMid;
            BMin : Integer := BMid;
            BMax : Integer := BMid;
            EC   : Integer := 1;
            Got_Snake : Boolean;
            D, I1, I2, Prev1, Best, DD, V, K : Integer;
         begin
            Split1 := 0;
            Split2 := 0;
            Min_Lo := False;
            Min_Hi := False;
            KVDF (FMid) := Off1;
            KVDB (BMid) := Lim1;

            loop
               Got_Snake := False;

               --  Extend the forward diagonal band by one.
               if FMin > DMin then
                  FMin := FMin - 1;
                  KVDF (FMin - 1) := -1;
               else
                  FMin := FMin + 1;
               end if;
               if FMax < DMax then
                  FMax := FMax + 1;
                  KVDF (FMax + 1) := -1;
               else
                  FMax := FMax - 1;
               end if;

               D := FMax;
               while D >= FMin loop
                  if KVDF (D - 1) >= KVDF (D + 1) then
                     I1 := KVDF (D - 1) + 1;
                  else
                     I1 := KVDF (D + 1);
                  end if;
                  Prev1 := I1;
                  I2 := I1 - D;
                  while I1 < Lim1 and then I2 < Lim2
                    and then Hash1 (I1) = Hash2 (I2)
                  loop
                     I1 := I1 + 1;
                     I2 := I2 + 1;
                  end loop;
                  if I1 - Prev1 > Snake_Cnt then
                     Got_Snake := True;
                  end if;
                  KVDF (D) := I1;
                  if Odd and then BMin <= D and then D <= BMax
                    and then KVDB (D) <= I1
                  then
                     Split1 := I1;
                     Split2 := I2;
                     Min_Lo := True;
                     Min_Hi := True;
                     return;
                  end if;
                  D := D - 2;
               end loop;

               --  Extend the backward diagonal band by one.
               if BMin > DMin then
                  BMin := BMin - 1;
                  KVDB (BMin - 1) := Line_Max;
               else
                  BMin := BMin + 1;
               end if;
               if BMax < DMax then
                  BMax := BMax + 1;
                  KVDB (BMax + 1) := Line_Max;
               else
                  BMax := BMax - 1;
               end if;

               D := BMax;
               while D >= BMin loop
                  if KVDB (D - 1) < KVDB (D + 1) then
                     I1 := KVDB (D - 1);
                  else
                     I1 := KVDB (D + 1) - 1;
                  end if;
                  Prev1 := I1;
                  I2 := I1 - D;
                  while I1 > Off1 and then I2 > Off2
                    and then Hash1 (I1 - 1) = Hash2 (I2 - 1)
                  loop
                     I1 := I1 - 1;
                     I2 := I2 - 1;
                  end loop;
                  if Prev1 - I1 > Snake_Cnt then
                     Got_Snake := True;
                  end if;
                  KVDB (D) := I1;
                  if not Odd and then FMin <= D and then D <= FMax
                    and then I1 <= KVDF (D)
                  then
                     Split1 := I1;
                     Split2 := I2;
                     Min_Lo := True;
                     Min_Hi := True;
                     return;
                  end if;
                  D := D - 2;
               end loop;

               if not Want_Min then
                  --  A long snake means we may already be on a good path:
                  --  sample the diagonals for one that has reached far enough
                  --  to be worth cutting the search short (git's XDL_K_HEUR).
                  if Got_Snake and then EC > Heur_Min then
                     Best := 0;
                     D := FMax;
                     while D >= FMin loop
                        DD := (if D > FMid then D - FMid else FMid - D);
                        I1 := KVDF (D);
                        I2 := I1 - D;
                        V := (I1 - Off1) + (I2 - Off2) - DD;
                        if V > 4 * EC and then V > Best
                          and then Off1 + Snake_Cnt <= I1 and then I1 < Lim1
                          and then Off2 + Snake_Cnt <= I2 and then I2 < Lim2
                        then
                           K := 1;
                           while Hash1 (I1 - K) = Hash2 (I2 - K) loop
                              if K = Snake_Cnt then
                                 Best := V;
                                 Split1 := I1;
                                 Split2 := I2;
                                 exit;
                              end if;
                              K := K + 1;
                           end loop;
                        end if;
                        D := D - 2;
                     end loop;
                     if Best > 0 then
                        Min_Lo := True;
                        Min_Hi := False;
                        return;
                     end if;

                     Best := 0;
                     D := BMax;
                     while D >= BMin loop
                        DD := (if D > BMid then D - BMid else BMid - D);
                        I1 := KVDB (D);
                        I2 := I1 - D;
                        V := (Lim1 - I1) + (Lim2 - I2) - DD;
                        if V > 4 * EC and then V > Best
                          and then Off1 < I1 and then I1 <= Lim1 - Snake_Cnt
                          and then Off2 < I2 and then I2 <= Lim2 - Snake_Cnt
                        then
                           K := 0;
                           while Hash1 (I1 + K) = Hash2 (I2 + K) loop
                              if K = Snake_Cnt - 1 then
                                 Best := V;
                                 Split1 := I1;
                                 Split2 := I2;
                                 exit;
                              end if;
                              K := K + 1;
                           end loop;
                        end if;
                        D := D - 2;
                     end loop;
                     if Best > 0 then
                        Min_Lo := False;
                        Min_Hi := True;
                        return;
                     end if;
                  end if;

                  --  Too expensive: settle for the furthest reaching path.
                  if EC >= MxCost then
                     declare
                        FBest, FBest1, BBest, BBest1 : Integer;
                     begin
                        FBest := -1;
                        FBest1 := -1;
                        D := FMax;
                        while D >= FMin loop
                           I1 := Integer'Min (KVDF (D), Lim1);
                           I2 := I1 - D;
                           if Lim2 < I2 then
                              I1 := Lim2 + D;
                              I2 := Lim2;
                           end if;
                           if FBest < I1 + I2 then
                              FBest := I1 + I2;
                              FBest1 := I1;
                           end if;
                           D := D - 2;
                        end loop;

                        BBest := Line_Max;
                        BBest1 := Line_Max;
                        D := BMax;
                        while D >= BMin loop
                           I1 := Integer'Max (Off1, KVDB (D));
                           I2 := I1 - D;
                           if I2 < Off2 then
                              I1 := Off2 + D;
                              I2 := Off2;
                           end if;
                           if I1 + I2 < BBest then
                              BBest := I1 + I2;
                              BBest1 := I1;
                           end if;
                           D := D - 2;
                        end loop;

                        if (Lim1 + Lim2) - BBest < FBest - (Off1 + Off2) then
                           Split1 := FBest1;
                           Split2 := FBest - FBest1;
                           Min_Lo := True;
                           Min_Hi := False;
                        else
                           Split1 := BBest1;
                           Split2 := BBest - BBest1;
                           Min_Lo := False;
                           Min_Hi := True;
                        end if;
                        return;
                     end;
                  end if;
               end if;

               EC := EC + 1;
            end loop;
         end Split;

         procedure Recs_Cmp
           (First1, Last1, First2, Last2 : Integer; Want_Min : Boolean)
         is
            Off1 : Integer := First1;
            Lim1 : Integer := Last1;
            Off2 : Integer := First2;
            Lim2 : Integer := Last2;
            Split1, Split2 : Integer;
            Min_Lo, Min_Hi : Boolean;
         begin
            --  Shrink the box along its leading and trailing snakes.
            while Off1 < Lim1 and then Off2 < Lim2
              and then Hash1 (Off1) = Hash2 (Off2)
            loop
               Off1 := Off1 + 1;
               Off2 := Off2 + 1;
            end loop;
            while Off1 < Lim1 and then Off2 < Lim2
              and then Hash1 (Lim1 - 1) = Hash2 (Lim2 - 1)
            loop
               Lim1 := Lim1 - 1;
               Lim2 := Lim2 - 1;
            end loop;

            if Off1 = Lim1 then
               for I in Off2 .. Lim2 - 1 loop
                  Changed2 (Ref2 (I)) := True;
               end loop;
            elsif Off2 = Lim2 then
               for I in Off1 .. Lim1 - 1 loop
                  Changed1 (Ref1 (I)) := True;
               end loop;
            else
               Split (Off1, Lim1, Off2, Lim2, Want_Min,
                      Split1, Split2, Min_Lo, Min_Hi);
               Recs_Cmp (Off1, Split1, Off2, Split2, Min_Lo);
               Recs_Cmp (Split1, Lim1, Split2, Lim2, Min_Hi);
            end if;
         end Recs_Cmp;
      begin
         Recs_Cmp (0, NRef1, 0, NRef2, Need_Min);
      end;
   end Myers_Changed;

   procedure Myers_Region
     (Lines1, Lines2         : Line_Vectors.Vector;
      First1, Count1         : Integer;
      First2, Count2         : Integer;
      Changed1, Changed2     : in out Changed_Array)
   is
      Sub1, Sub2 : Line_Vectors.Vector;
   begin
      if Count1 <= 0 and then Count2 <= 0 then
         return;
      end if;

      for K in 0 .. Count1 - 1 loop
         Sub1.Append (Lines1.Element (First1 + K));
      end loop;
      for K in 0 .. Count2 - 1 loop
         Sub2.Append (Lines2.Element (First2 + K));
      end loop;

      declare
         Sub_Changed1 : Changed_Array (0 .. Count1 - 1) := [others => False];
         Sub_Changed2 : Changed_Array (0 .. Count2 - 1) := [others => False];
      begin
         Myers_Changed
           (Lines1   => Sub1,
            Lines2   => Sub2,
            Need_Min => False,
            Changed1 => Sub_Changed1,
            Changed2 => Sub_Changed2);

         --  git memcpy's the region's flags back, overwriting them.
         for K in 0 .. Count1 - 1 loop
            Changed1 (First1 + K) := Sub_Changed1 (K);
         end loop;
         for K in 0 .. Count2 - 1 loop
            Changed2 (First2 + K) := Sub_Changed2 (K);
         end loop;
      end;
   end Myers_Region;

   --  git's xdl_do_histogram_diff (xdiff/xhistogram.c) -- the algorithm `git
   --  merge` actually uses (merge-ort sets HISTOGRAM_DIFF; only merge-file
   --  defaults to Myers).  It indexes the occurrences of each line of side 1,
   --  finds the common region built from the *least* repeated line, and
   --  recurses either side of it; if the region is too repetitive (or nothing
   --  common was found) it falls back to Myers.  Lines are numbered from 1
   --  here, as in git, so that 0 can mean "none".
   procedure Histogram_Changed
     (Lines1, Lines2     : Line_Vectors.Vector;
      Changed1, Changed2 : in out Changed_Array)
   is
      Max_Chain_Length : constant := 64;

      type Record_Entry is record
         Ptr : Natural;   --  lowest line (1-based) holding this content
         Cnt : Natural;   --  how many times it occurs in side 1's region
      end record;

      package Record_Vectors is new Ada.Containers.Vectors
        (Index_Type => Positive, Element_Type => Record_Entry);

      function Same_1_2 (A, B : Integer) return Boolean is
        (Lines1.Element (A - 1) = Lines2.Element (B - 1));

      procedure Histogram_Region (First1, Num1, First2, Num2 : Integer);

      procedure Histogram_Region (First1, Num1, First2, Num2 : Integer) is
         Line1  : Integer := First1;
         Count1 : Integer := Num1;
         Line2  : Integer := First2;
         Count2 : Integer := Num2;
      begin
         loop
            if Count1 <= 0 and then Count2 <= 0 then
               return;
            end if;

            if Count1 = 0 then
               for K in 0 .. Count2 - 1 loop
                  Changed2 (Line2 + K - 1) := True;
               end loop;
               return;
            elsif Count2 = 0 then
               for K in 0 .. Count1 - 1 loop
                  Changed1 (Line1 + K - 1) := True;
               end loop;
               return;
            end if;

            declare
               End1 : constant Integer := Line1 + Count1 - 1;
               End2 : constant Integer := Line2 + Count2 - 1;

               Records  : Record_Vectors.Vector;
               By_Line  : Class_Maps.Map;   --  line content -> record index
               Next_Ptr : array (Line1 .. End1) of Natural := [others => 0];
               Line_Map : array (Line1 .. End1) of Natural := [others => 0];

               Best_Begin1, Best_End1 : Natural := 0;
               Best_Begin2, Best_End2 : Natural := 0;
               Best_Cnt   : Natural := Max_Chain_Length + 1;
               Has_Common : Boolean := False;

               function Cnt_At (Ptr : Integer) return Natural is
                 (Records.Element (Line_Map (Ptr)).Cnt);

               procedure Scan_Side1 is
                  use Class_Maps;
               begin
                  --  Walk side 1 backwards so each record's Ptr ends up on its
                  --  first occurrence and Next_Ptr chains forward.
                  for Ptr in reverse Line1 .. End1 loop
                     declare
                        Key : constant String := Lines1.Element (Ptr - 1);
                        Pos : constant Class_Maps.Cursor := By_Line.Find (Key);
                     begin
                        if Pos = No_Element then
                           Records.Append (Record_Entry'(Ptr => Ptr, Cnt => 1));
                           By_Line.Insert (Key, Records.Last_Index);
                           Line_Map (Ptr) := Records.Last_Index;
                        else
                           declare
                              Id  : constant Positive := Element (Pos);
                              Rec : Record_Entry := Records.Element (Id);
                           begin
                              Next_Ptr (Ptr) := Rec.Ptr;
                              Rec.Ptr := Ptr;
                              Rec.Cnt := Rec.Cnt + 1;
                              Records.Replace_Element (Id, Rec);
                              Line_Map (Ptr) := Id;
                           end;
                        end if;
                     end;
                  end loop;
               end Scan_Side1;

               function Try_LCS (B_Ptr : Integer) return Integer is
                  use Class_Maps;
                  B_Next : Integer := B_Ptr + 1;
                  Pos    : constant Class_Maps.Cursor :=
                    By_Line.Find (Lines2.Element (B_Ptr - 1));
                  Id     : Positive;
                  Rec    : Record_Entry;
                  As, Ae, Bs, Be, Np, Rc : Integer;
                  Should_Break : Boolean;
               begin
                  if Pos = No_Element then
                     return B_Next;
                  end if;

                  Id  := Element (Pos);
                  Rec := Records.Element (Id);

                  --  Too repetitive to be a good anchor: note that something
                  --  is common and move on.
                  if Rec.Cnt > Best_Cnt then
                     Has_Common := True;
                     return B_Next;
                  end if;

                  Has_Common := True;
                  As := Rec.Ptr;

                  loop
                     Should_Break := False;
                     Np := Next_Ptr (As);
                     Bs := B_Ptr;
                     Ae := As;
                     Be := Bs;
                     Rc := Rec.Cnt;

                     while Line1 < As and then Line2 < Bs
                       and then Same_1_2 (As - 1, Bs - 1)
                     loop
                        As := As - 1;
                        Bs := Bs - 1;
                        if Rc > 1 then
                           Rc := Integer'Min (Rc, Cnt_At (As));
                        end if;
                     end loop;

                     while Ae < End1 and then Be < End2
                       and then Same_1_2 (Ae + 1, Be + 1)
                     loop
                        Ae := Ae + 1;
                        Be := Be + 1;
                        if Rc > 1 then
                           Rc := Integer'Min (Rc, Cnt_At (Ae));
                        end if;
                     end loop;

                     if B_Next <= Be then
                        B_Next := Be + 1;
                     end if;

                     --  Prefer a longer region, or an equally long one built
                     --  from a rarer line.
                     if Best_End1 - Best_Begin1 < Ae - As
                       or else Rc < Best_Cnt
                     then
                        Best_Begin1 := As;
                        Best_Begin2 := Bs;
                        Best_End1 := Ae;
                        Best_End2 := Be;
                        Best_Cnt := Rc;
                     end if;

                     exit when Np = 0;

                     --  Skip occurrences already covered by this region.
                     while Np <= Ae loop
                        Np := Next_Ptr (Np);
                        if Np = 0 then
                           Should_Break := True;
                           exit;
                        end if;
                     end loop;

                     exit when Should_Break;
                     As := Np;
                  end loop;

                  return B_Next;
               end Try_LCS;

               B_Ptr : Integer;
            begin
               Scan_Side1;

               B_Ptr := Line2;
               while B_Ptr <= End2 loop
                  B_Ptr := Try_LCS (B_Ptr);
               end loop;

               if Has_Common and then Max_Chain_Length < Best_Cnt then
                  --  Everything in common was too repetitive to anchor on.
                  Myers_Region
                    (Lines1   => Lines1,
                     Lines2   => Lines2,
                     First1   => Line1 - 1,
                     Count1   => Count1,
                     First2   => Line2 - 1,
                     Count2   => Count2,
                     Changed1 => Changed1,
                     Changed2 => Changed2);
                  return;

               elsif Best_Begin1 = 0 then
                  --  Nothing in common at all.
                  for K in 0 .. Count1 - 1 loop
                     Changed1 (Line1 + K - 1) := True;
                  end loop;
                  for K in 0 .. Count2 - 1 loop
                     Changed2 (Line2 + K - 1) := True;
                  end loop;
                  return;

               else
                  --  Recurse before the common region, then loop on what
                  --  follows it (git unrolls this tail recursion too).
                  Histogram_Region
                    (Line1, Best_Begin1 - Line1,
                     Line2, Best_Begin2 - Line2);
                  Count1 := End1 - Best_End1;
                  Line1  := Best_End1 + 1;
                  Count2 := End2 - Best_End2;
                  Line2  := Best_End2 + 1;
               end if;
            end;
         end loop;
      end Histogram_Region;
   begin
      Histogram_Region
        (1, Natural (Lines1.Length), 1, Natural (Lines2.Length));
   end Histogram_Changed;

   --  git's xdl_do_patience_diff (xdiff/xpatience.c): anchor on the lines that
   --  occur exactly once on each side, take the longest increasing sequence of
   --  those anchors, grow each anchor into a run of equal lines, and recurse in
   --  between.  A region with no unique common line falls back to Myers.
   --  Lines are numbered from 1, as in git, so 0 can mean "none".
   procedure Patience_Changed
     (Lines1, Lines2     : Line_Vectors.Vector;
      Changed1, Changed2 : in out Changed_Array)
   is
      Non_Unique : constant Natural := Natural'Last;

      type Patience_Entry is record
         Line1 : Natural := 0;
         Line2 : Natural := 0;   --  0 = no match, Non_Unique = ambiguous
         Prev  : Natural := 0;   --  1-based index into Entries, 0 = none
         Next  : Natural := 0;
      end record;

      package Entry_Vectors is new Ada.Containers.Vectors
        (Index_Type => Positive, Element_Type => Patience_Entry);

      function Match (L1, L2 : Integer) return Boolean is
        (Lines1.Element (L1 - 1) = Lines2.Element (L2 - 1));

      procedure Patience_Region (First1, Count1, First2, Count2 : Integer);

      procedure Patience_Region (First1, Count1, First2, Count2 : Integer) is
         Entries     : Entry_Vectors.Vector;
         By_Content  : Class_Maps.Map;
         Has_Matches : Boolean := False;
         Head        : Natural := 0;   --  first entry of the chosen sequence
      begin
         if Count1 = 0 then
            for K in 0 .. Count2 - 1 loop
               Changed2 (First2 + K - 1) := True;
            end loop;
            return;
         elsif Count2 = 0 then
            for K in 0 .. Count1 - 1 loop
               Changed1 (First1 + K - 1) := True;
            end loop;
            return;
         end if;

         --  Index side 1, in line order, then match side 2 against it.  A line
         --  repeated on either side is marked ambiguous and cannot anchor.
         declare
            use Class_Maps;
         begin
            for L in First1 .. First1 + Count1 - 1 loop
               declare
                  Key : constant String := Lines1.Element (L - 1);
                  Pos : constant Class_Maps.Cursor := By_Content.Find (Key);
               begin
                  if Pos = No_Element then
                     Entries.Append (Patience_Entry'(Line1 => L, others => 0));
                     By_Content.Insert (Key, Entries.Last_Index);
                  else
                     declare
                        Id : constant Positive := Element (Pos);
                        E  : Patience_Entry := Entries.Element (Id);
                     begin
                        E.Line2 := Non_Unique;
                        Entries.Replace_Element (Id, E);
                     end;
                  end if;
               end;
            end loop;

            for L in First2 .. First2 + Count2 - 1 loop
               declare
                  Pos : constant Class_Maps.Cursor :=
                    By_Content.Find (Lines2.Element (L - 1));
               begin
                  if Pos /= No_Element then
                     Has_Matches := True;
                     declare
                        Id : constant Positive := Element (Pos);
                        E  : Patience_Entry := Entries.Element (Id);
                     begin
                        if E.Line2 /= 0 then
                           E.Line2 := Non_Unique;
                        else
                           E.Line2 := L;
                        end if;
                        Entries.Replace_Element (Id, E);
                     end;
                  end if;
               end;
            end loop;
         end;

         if not Has_Matches then
            for K in 0 .. Count1 - 1 loop
               Changed1 (First1 + K - 1) := True;
            end loop;
            for K in 0 .. Count2 - 1 loop
               Changed2 (First2 + K - 1) := True;
            end loop;
            return;
         end if;

         --  Longest increasing subsequence over the anchors' side-2 lines.
         declare
            Sequence : array (0 .. Natural (Entries.Length)) of Natural :=
              [others => 0];
            Longest  : Natural := 0;

            function Line2_Of (Id : Natural) return Natural is
              (Entries.Element (Id).Line2);

            --  The longest sequence whose last element is smaller than E.
            function Binary_Search (E : Positive) return Integer is
               Left   : Integer := -1;
               Right  : Integer := Longest;
               Middle : Integer;
            begin
               while Left + 1 < Right loop
                  Middle := Left + (Right - Left) / 2;
                  if Line2_Of (Sequence (Middle)) > Line2_Of (E) then
                     Right := Middle;
                  else
                     Left := Middle;
                  end if;
               end loop;
               return Left;
            end Binary_Search;
         begin
            for Id in Entries.First_Index .. Entries.Last_Index loop
               declare
                  E : Patience_Entry := Entries.Element (Id);
                  I : Integer;
               begin
                  if E.Line2 /= 0 and then E.Line2 /= Non_Unique then
                     if Longest = 0
                       or else E.Line2 > Line2_Of (Sequence (Longest - 1))
                     then
                        I := Longest - 1;
                     else
                        I := Binary_Search (Id);
                     end if;

                     E.Prev := (if I < 0 then 0 else Sequence (I));
                     Entries.Replace_Element (Id, E);

                     I := I + 1;
                     Sequence (I) := Id;
                     if I = Longest then
                        Longest := Longest + 1;
                     end if;
                  end if;
               end;
            end loop;

            if Longest = 0 then
               Head := 0;
            else
               --  Thread the chain forward from the last element back.
               declare
                  Id : Natural := Sequence (Longest - 1);
                  E  : Patience_Entry := Entries.Element (Id);
               begin
                  E.Next := 0;
                  Entries.Replace_Element (Id, E);
                  while Entries.Element (Id).Prev /= 0 loop
                     declare
                        P  : constant Natural := Entries.Element (Id).Prev;
                        PE : Patience_Entry := Entries.Element (P);
                     begin
                        PE.Next := Id;
                        Entries.Replace_Element (P, PE);
                        Id := P;
                     end;
                  end loop;
                  Head := Id;
               end;
            end if;
         end;

         if Head = 0 then
            --  Nothing unique to anchor on: let Myers handle this region.
            Myers_Region
              (Lines1   => Lines1,
               Lines2   => Lines2,
               First1   => First1 - 1,
               Count1   => Count1,
               First2   => First2 - 1,
               Count2   => Count2,
               Changed1 => Changed1,
               Changed2 => Changed2);
            return;
         end if;

         --  Walk the anchors, growing each into a run of equal lines and
         --  recursing on the gaps between them.
         declare
            L1   : Integer := First1;
            L2   : Integer := First2;
            End1 : constant Integer := First1 + Count1;
            End2 : constant Integer := First2 + Count2;
            Cur  : Natural := Head;
            Next1, Next2 : Integer;
         begin
            loop
               if Cur /= 0 then
                  Next1 := Entries.Element (Cur).Line1;
                  Next2 := Entries.Element (Cur).Line2;
                  while Next1 > L1 and then Next2 > L2
                    and then Match (Next1 - 1, Next2 - 1)
                  loop
                     Next1 := Next1 - 1;
                     Next2 := Next2 - 1;
                  end loop;
               else
                  Next1 := End1;
                  Next2 := End2;
               end if;

               while L1 < Next1 and then L2 < Next2
                 and then Match (L1, L2)
               loop
                  L1 := L1 + 1;
                  L2 := L2 + 1;
               end loop;

               if Next1 > L1 or else Next2 > L2 then
                  Patience_Region (L1, Next1 - L1, L2, Next2 - L2);
               end if;

               exit when Cur = 0;

               --  Absorb the anchors that simply continue this run.
               while Entries.Element (Cur).Next /= 0
                 and then Entries.Element (Entries.Element (Cur).Next).Line1
                          = Entries.Element (Cur).Line1 + 1
                 and then Entries.Element (Entries.Element (Cur).Next).Line2
                          = Entries.Element (Cur).Line2 + 1
               loop
                  Cur := Entries.Element (Cur).Next;
               end loop;

               L1 := Entries.Element (Cur).Line1 + 1;
               L2 := Entries.Element (Cur).Line2 + 1;
               Cur := Entries.Element (Cur).Next;
            end loop;
         end;
      end Patience_Region;
   begin
      Patience_Region
        (1, Natural (Lines1.Length), 1, Natural (Lines2.Length));
   end Patience_Changed;

   function Diff_Edits
     (Base_Lines       : Line_Vectors.Vector;
      Variant_Lines    : Line_Vectors.Vector;
      Algorithm        : Diff_Algorithm;
      Indent_Heuristic : Boolean := False;
      Base_Raw         : Line_Vectors.Vector := Line_Vectors.Empty_Vector;
      Variant_Raw      : Line_Vectors.Vector := Line_Vectors.Empty_Vector)
      return Edit_Span_Vectors.Vector
   is
      Base_Length    : constant Natural := Natural (Base_Lines.Length);
      Variant_Length : constant Natural := Natural (Variant_Lines.Length);

      Base_Changed    : Changed_Array (0 .. Base_Length - 1) :=
        [others => False];
      Variant_Changed : Changed_Array (0 .. Variant_Length - 1) :=
        [others => False];

      Result : Edit_Span_Vectors.Vector;
      I : Natural := 0;
      J : Natural := 0;
   begin
      if Base_Length = 0 and then Variant_Length = 0 then
         return Result;
      end if;

      case Algorithm is
         when Diff_Algorithm_Histogram =>
            --  What `git merge` actually uses.
            Histogram_Changed
              (Lines1   => Base_Lines,
               Lines2   => Variant_Lines,
               Changed1 => Base_Changed,
               Changed2 => Variant_Changed);

         when Diff_Algorithm_Patience =>
            Patience_Changed
              (Lines1   => Base_Lines,
               Lines2   => Variant_Lines,
               Changed1 => Base_Changed,
               Changed2 => Variant_Changed);

         when others =>
            --  Default/Myers/Minimal: git's own diff.
            Myers_Changed
              (Lines1   => Base_Lines,
               Lines2   => Variant_Lines,
               Need_Min => Algorithm = Diff_Algorithm_Minimal,
               Changed1 => Base_Changed,
               Changed2 => Variant_Changed);
      end case;

      --  Normalise the script the way git does before anything consumes it.
      Change_Compact
        (Flags            => Base_Changed,
         Lines            => Base_Lines,
         Other_Flags      => Variant_Changed,
         Other_Lines      => Variant_Lines,
         Histogram        => Algorithm = Diff_Algorithm_Histogram,
         Indent_Heuristic => Indent_Heuristic,
         Indent_Lines     => Base_Raw);
      Change_Compact
        (Flags            => Variant_Changed,
         Lines            => Variant_Lines,
         Other_Flags      => Base_Changed,
         Other_Lines      => Base_Lines,
         Histogram        => Algorithm = Diff_Algorithm_Histogram,
         Indent_Heuristic => Indent_Heuristic,
         Indent_Lines     => Variant_Raw);

      --  Build the spans: unchanged lines pair up one-to-one and in order, so
      --  a run of changed lines on either side opens a span.
      while I < Base_Length or else J < Variant_Length loop
         if Is_Changed (Base_Changed, I)
           or else Is_Changed (Variant_Changed, J)
         then
            declare
               Base_Start    : constant Natural := I;
               Variant_Start : constant Natural := J;
            begin
               while Is_Changed (Base_Changed, I) loop
                  I := I + 1;
               end loop;
               while Is_Changed (Variant_Changed, J) loop
                  J := J + 1;
               end loop;
               Result.Append
                 (Edit_Span'
                    (Base_First    => Base_Start,
                     Base_After    => I,
                     Variant_First => Variant_Start,
                     Variant_After => J));
            end;
         else
            I := I + 1;
            J := J + 1;
         end if;
      end loop;

      return Result;
   end Diff_Edits;

   function Text_Changes
     (Old_Text         : String;
      New_Text         : String;
      Algorithm        : Diff_Algorithm := Diff_Algorithm_Myers;
      Indent_Heuristic : Boolean := False;
      Whitespace       : Whitespace_Mode := Whitespace_Strict)
      return Text_Change_Vectors.Vector
   is
      Old_Lines : constant Line_Vectors.Vector := Split_Lines (Old_Text);
      New_Lines : constant Line_Vectors.Vector := Split_Lines (New_Text);
      Edits : constant Edit_Span_Vectors.Vector :=
        (if Whitespace = Whitespace_Strict
         then Diff_Edits (Old_Lines, New_Lines, Algorithm, Indent_Heuristic)
         else Diff_Edits
           (Normalize_Lines (Old_Lines, Whitespace),
            Normalize_Lines (New_Lines, Whitespace),
            Algorithm, Indent_Heuristic,
            Base_Raw => Old_Lines, Variant_Raw => New_Lines));
      Result : Text_Change_Vectors.Vector;
   begin
      for Span of Edits loop
         Result.Append
           (Text_Change'
              (Old_First => Span.Base_First,
               Old_After => Span.Base_After,
               New_First => Span.Variant_First,
               New_After => Span.Variant_After));
      end loop;
      return Result;
   end Text_Changes;

end Difflib;
