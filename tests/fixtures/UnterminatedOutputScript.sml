Theory UnterminatedOutput
Ancestors bool

val _ = (print "unterminated output"; raise Fail "terminal exception");
