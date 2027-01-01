/* Parity corpus (invalid): shorthand default in plain value position —
   `({ a = 1 })` is a SyntaxError per ES (only assignment targets may
   carry defaults). */
({ a = 1 });
