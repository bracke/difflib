# difflib

Line diff of two texts in Ada 2022: a port of git's xdiff engine. Texts in,
changed line ranges out. It reads no file and knows no repository, and links
no C library.

- **Algorithms:** Myers, minimal, patience and histogram, with git's change
  compaction and its indent heuristic, so changes land where `git diff` puts
  them.
- **Whitespace:** lines can be compared ignoring changes in the amount of
  space, all space, space at the end of a line, or a carriage return there.

```ada
Changes : constant Difflib.Text_Change_Vectors.Vector :=
  Difflib.Text_Changes (Old_Text, New_Text, Indent_Heuristic => True);
--  Each change: lines Old_First .. Old_After - 1 of the old text became
--  lines New_First .. New_After - 1 of the new one (0-based, half-open).
```

`Difflib.Diff_Edits` does the same over lines already split (and folded, if
whitespace is ignored); `Difflib.Split_Lines` splits a text keeping each
line's newline.

The code was lifted out of [`versionlib`](../versionlib), which diffs, merges
and blames through it.

## Build and test

Built with Alire, GNAT 15 (`gnat_native = "=15.2.1"`).

```sh
alr build
cd tests && alr build && ./bin/difflib_tests
```

## License

MIT OR Apache-2.0 WITH LLVM-exception.
