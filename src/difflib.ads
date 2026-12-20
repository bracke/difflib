with Ada.Containers.Indefinite_Vectors;
with Ada.Containers.Vectors;

--  Line diff of two texts: a port of git's xdiff engine (Myers, minimal,
--  patience and histogram diff, change compaction and the indent
--  heuristic), so the changes land exactly where `git diff` puts them. It
--  reads no file and knows no repository: texts in, changed line ranges out.
--  `versionlib` diffs, merges and blames through it; a file manager or an
--  editor shows two files side by side with it.
package Difflib is

   --  How lines are compared: as they are, or with the whitespace git's
   --  -b, -w, --ignore-space-at-eol and --ignore-cr-at-eol flags ignore
   --  folded away.
   type Whitespace_Mode is
     (Whitespace_Strict,
      Whitespace_Ignore_Space_Change,
      Whitespace_Ignore_All_Space,
      Whitespace_Ignore_Space_At_EOL,
      Whitespace_Ignore_CR_At_EOL);

   --  Which of git's diff algorithms finds the changes. Default is Myers.
   type Diff_Algorithm is
     (Diff_Algorithm_Default,
      Diff_Algorithm_Myers,
      Diff_Algorithm_Minimal,
      Diff_Algorithm_Patience,
      Diff_Algorithm_Histogram);

   --  Lines of a text, each with its newline kept (an incomplete last line
   --  without one), numbered from 0.
   package Line_Vectors is new Ada.Containers.Indefinite_Vectors
     (Index_Type => Natural, Element_Type => String);

   --  @param Text A text.
   --  @return Its lines, each with its newline kept.
   function Split_Lines (Text : String) return Line_Vectors.Vector;

   --  A line folded for comparison under a whitespace mode (git's
   --  xdl_recmatch as a normalisation): two lines are equal under Mode
   --  exactly when their folded forms are equal.
   --
   --  @param Line A line, with or without its newline.
   --  @param Mode The whitespace to ignore.
   --  @return The folded line.
   function Normalize_Line
     (Line : String; Mode : Whitespace_Mode) return String;

   --  @param Lines Lines of a text.
   --  @param Mode The whitespace to ignore.
   --  @return Every line folded (Lines itself under Whitespace_Strict).
   function Normalize_Lines
     (Lines : Line_Vectors.Vector; Mode : Whitespace_Mode)
      return Line_Vectors.Vector;

   --  A run of changed lines between a base and a variant: 0-based
   --  half-open line ranges. An empty base range is an insertion, an empty
   --  variant range a deletion.
   type Edit_Span is record
      Base_First    : Natural;
      Base_After    : Natural;
      Variant_First : Natural;
      Variant_After : Natural;
   end record;

   package Edit_Span_Vectors is new Ada.Containers.Vectors
     (Index_Type   => Natural,
      Element_Type => Edit_Span);

   --  The changes that turn Base_Lines into Variant_Lines, in order.
   --
   --  @param Base_Lines The old text's lines, as compared (folded or not).
   --  @param Variant_Lines The new text's lines, as compared.
   --  @param Algorithm Which diff algorithm to run.
   --  @param Indent_Heuristic git's diff.indentHeuristic: slide a change to
   --    where it reads best. `git diff` has it on, its merge off.
   --  @param Base_Raw The unfolded base lines, when Base_Lines is folded:
   --    the indent heuristic measures these.
   --  @param Variant_Raw The unfolded variant lines, likewise.
   --  @return The changed line ranges.
   function Diff_Edits
     (Base_Lines       : Line_Vectors.Vector;
      Variant_Lines    : Line_Vectors.Vector;
      Algorithm        : Diff_Algorithm;
      Indent_Heuristic : Boolean := False;
      Base_Raw         : Line_Vectors.Vector := Line_Vectors.Empty_Vector;
      Variant_Raw      : Line_Vectors.Vector := Line_Vectors.Empty_Vector)
      return Edit_Span_Vectors.Vector;

   --  A run of changed lines between two texts: Old_First/Old_After and
   --  New_First/New_After are 0-based half-open line ranges.
   type Text_Change is record
      Old_First : Natural;
      Old_After : Natural;
      New_First : Natural;
      New_After : Natural;
   end record;

   package Text_Change_Vectors is new Ada.Containers.Vectors
     (Index_Type => Natural, Element_Type => Text_Change);

   --  The changes that turn Old_Text into New_Text, in order.
   --
   --  @param Old_Text The old text.
   --  @param New_Text The new text.
   --  @param Algorithm Which diff algorithm to run.
   --  @param Indent_Heuristic git's diff.indentHeuristic.
   --  @param Whitespace The whitespace to ignore when comparing lines.
   --  @return The changed line ranges.
   function Text_Changes
     (Old_Text         : String;
      New_Text         : String;
      Algorithm        : Diff_Algorithm := Diff_Algorithm_Myers;
      Indent_Heuristic : Boolean := False;
      Whitespace       : Whitespace_Mode := Whitespace_Strict)
      return Text_Change_Vectors.Vector;

end Difflib;
