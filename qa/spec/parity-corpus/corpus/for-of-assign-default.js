/* Parity corpus: a bare destructuring-assignment head WITH defaults is a
   legal for-of/for-in target (ES 14.7.5) — both runtimes must accept it. */
for ({a = 1} of xs) ;
