lexer grammar BatchLexer;

@lexer::members {
def _atLineStart(self) -> bool:
    col = self.column
    if col == 0:
        return True
    start = self._input.index - col
    prefix = self._input.getText(start, self._input.index - 1)
    return prefix.strip() == ""

def _keywordTrailerOk(self) -> bool:
    # After matching the keyword text, reject glue to percent/bang/quotes.
    # Live cmd: IF%1, SET%x%, FOR%%i, rem), if), and call) are not keywords.
    # ')' closes a group when one is already open, so (call) and (set) stay
    # keywords while a following ')' is RPAREN. Bare rem( remains REM.
    # Note: rem. / rem/ / rem: and peers often tokenize as WORD via longest
    # match (like echo.) but still invoke the REM builtin at runtime.
    la = self._input.LA(1)
    if la == ord(")"):
        return self._closesOpenGroup()
    return la not in (
        ord('%'),
        ord('!'),
        ord('"'),
        ord("'"),
        ord('`'),
    )

def _compareOpLeftBoundaryOk(self) -> bool:
    # EQU/NEQ/LSS/LEQ/GTR/GEQ are words. A digit glued on the left is not
    # an operator: `if 1equ 1` and `if 1equ1` are syntax errors, while
    # `if 1 equ 1` is a comparison. Letters already form one WORD via
    # longest match (`aequ`), so only a preceding digit needs this guard.
    start = self._tokenStartCharIndex
    if start <= 0:
        return True
    data = getattr(self._input, "strdata", None)
    if isinstance(data, str):
        prev = data[start - 1 : start]
    else:
        prev = self._input.getText(start - 1, start - 1)
    return prev not in "0123456789"

def _closesOpenGroup(self) -> bool:
    # True when a ')' immediately after this keyword closes a '(' that is
    # still open before the keyword. (call) is CALL. call) is not.
    start = self._tokenStartCharIndex
    if start <= 0:
        return False
    data = getattr(self._input, "strdata", None)
    if isinstance(data, str):
        return self._openParenDepth(data[:start]) > 0
    return self._openParenDepth(self._input.getText(0, start - 1)) > 0

def _openParenDepth(self, text: str) -> int:
    depth = 0
    index = 0
    length = len(text)
    while index < length:
        char = text[index]
        if char == '"':
            # Same rule as DQ_STRING: a quote does not pair across LF.
            end = index + 1
            while end < length and text[end] not in '"\n':
                end += 1
            index = end + 1 if end < length and text[end] == '"' else end
            continue
        if char == "^":
            # An odd caret escapes the next parenthesis (^) and ^( are literal).
            # An even run (^^) does not, so the following ) still closes a group.
            end = index
            while end < length and text[end] == "^":
                end += 1
            escaped = (end - index) % 2 == 1 and end < length and text[end] in "()"
            index = end + 1 if escaped else end
            continue
        if char == "(":
            depth += 1
        elif char == ")" and depth > 0:
            depth -= 1
        index += 1
    return depth

def _invalidPercentTildeAccept(self) -> bool:
    # Longest-match may prefer this rule over a shorter valid PERCENT_TILDE
    # (e.g. %~10 should be %~1 plus literal 0; %~2+%~3 must not glue on '+').
    # Reject INVALID when any prefix is a complete valid percent-tilde.
    import re  # isort: skip

    text = self.text
    valid = re.compile(
        r"^%~(?:[nxfpdstazNXFPDSTAZ]*\$[A-Za-z_][A-Za-z0-9_]*:[0-9]"
        r"|[nxfpdstazNXFPDSTAZ]*[0-9])$"
    )
    for end in range(3, len(text) + 1):
        if valid.match(text[:end]):
            return False
    return True

def _wordOk(self) -> bool:
    # Longest-match would otherwise glue goto:eof / call:label / exit/b into
    # one WORD. Reject those so the keyword wins, then COLON or SLASH plus
    # the rest (live cmd).
    import re  # isort: skip

    return re.match(r"(?i)(?:(?:goto|call):|exit/)", self.text) is None

def _remKeyword(self) -> bool:
    # REM is the keyword only when the next character does not continue a WORD
    # (remote, rem., rem/) and is not a rejected trailer (rem), rem%).
    if not self._keywordTrailerOk():
        return False
    la = self._input.LA(1)
    if la < 0 or la in (10, 13):
        return True
    if la > 127:
        return False
    return chr(la) not in (
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
        "0123456789_./\\:+-[]"
    )

def _remIsVerb(self) -> bool:
    # True when this REM is the command, so the rest of the physical line is a
    # remark and a trailing caret must not continue. echo rem stays data.
    # Use the token start so a later tail character does not shift the prefix.
    return self._commandPositionAtEnd(self._prefixBeforeTokenStart())

def _prefixBeforeTokenStart(self) -> str:
    # The current physical line only. Copying the whole file here is quadratic
    # because REM predicates call this at every candidate position.
    start = self._tokenStartCharIndex
    if start <= 0:
        return ""
    cached = getattr(self, "_linePrefixCache", None)
    if isinstance(cached, tuple) and len(cached) == 2 and cached[0] == start:
        return str(cached[1])
    data = getattr(self._input, "strdata", None)
    if isinstance(data, str):
        newline = data.rfind("\n", 0, start)
        begin = 0 if newline < 0 else newline + 1
        text = data[begin:start]
    else:
        text = self._input.getText(0, start - 1).split("\n")[-1]
    self._linePrefixCache = (start, text)
    return text

def _remInlineParen(self) -> bool:
    # A '(' with only whitespace before the line ending starts a group that
    # still runs. Any other '(' stays inside the remark (rem (echo hi)).
    if self._input.LA(1) != ord("("):
        return False
    look = 2
    while True:
        la = self._input.LA(look)
        if la in (ord(" "), ord("\t")):
            look += 1
            continue
        return la not in (ord("\r"), ord("\n"), -1)

def _bareCrAhead(self) -> bool:
    return self._input.LA(1) == 13 and self._input.LA(2) != 10

def _endsWithOddCaret(self) -> bool:
    count = 0
    look = -1
    while self._input.LA(look) == ord("^"):
        count += 1
        look -= 1
    return count % 2 == 1

def _skipSpaces(self, text: str, index: int) -> int:
    while index < len(text) and text[index] in " \t\r":
        index += 1
    return index

def _readWord(self, text: str, index: int) -> tuple[str, int]:
    start = index
    while index < len(text) and text[index] not in " \t\r&|()<>\"":
        index += 1
    return text[start:index], index

def _skipQuote(self, text: str, index: int) -> int:
    index += 1
    while index < len(text) and text[index] != '"':
        index += 1
    if index < len(text):
        index += 1
    return index

def _skipParen(self, text: str, index: int) -> int:
    depth = 0
    while index < len(text):
        char = text[index]
        index += 1
        if char == "(":
            depth += 1
        elif char == ")":
            depth -= 1
            if depth == 0:
                return index
    return index

def _skipRedirect(self, text: str, index: int) -> int:
    # Return index unchanged when text[index] is not a redirect.
    cursor = index
    while cursor < len(text) and text[cursor].isdigit():
        cursor += 1
    if cursor >= len(text):
        return index
    if text.startswith(">>", cursor) or text.startswith(">&", cursor):
        cursor += 2
    elif text.startswith("<&", cursor):
        cursor += 2
    elif text[cursor] in "<>":
        cursor += 1
    else:
        return index
    cursor = self._skipSpaces(text, cursor)
    if cursor < len(text) and text[cursor] == '"':
        return self._skipQuote(text, cursor)
    if cursor < len(text) and text[cursor] not in "&|()<>":
        _word, cursor = self._readWord(text, cursor)
    return cursor

def _skipOperand(self, text: str, index: int) -> int:
    if index >= len(text):
        return index
    if text[index] == '"':
        return self._skipQuote(text, index)
    if text[index] == "(":
        return self._skipParen(text, index)
    _word, index = self._readWord(text, index)
    return index

def _afterForDo(self, text: str, index: int) -> int:
    while index < len(text):
        index = self._skipSpaces(text, index)
        if index >= len(text):
            return index
        if text[index] == "(":
            index = self._skipParen(text, index)
            continue
        word, index = self._readWord(text, index)
        if word.lower() == "do":
            return index
    return index

def _afterIfCondition(self, text: str, index: int) -> tuple[int, bool]:
    # Return where the IF body starts, and whether that position is a command.
    while True:
        index = self._skipSpaces(text, index)
        if index >= len(text):
            return index, True
        if text[index] == "(":
            return self._skipParen(text, index), True
        word, nxt = self._readWord(text, index)
        if word.lower() in ("not", "/i"):
            index = nxt
            continue
        break
    if index >= len(text):
        return index, True
    if text[index] == "(":
        return self._skipParen(text, index), True
    word, nxt = self._readWord(text, index)
    low = word.lower()
    if low in ("exist", "defined", "errorlevel", "cmdextversion"):
        index = self._skipSpaces(text, nxt)
        if index >= len(text):
            return index, False
        return self._skipOperand(text, index), True
    if "==" in word:
        return nxt, True
    index = self._skipSpaces(text, nxt)
    if index >= len(text):
        return index, False
    op, nxt = self._readWord(text, index)
    op_low = op.lower()
    if op == "==" or op_low in ("equ", "neq", "lss", "leq", "gtr", "geq"):
        index = self._skipSpaces(text, nxt)
        if index >= len(text):
            return index, False
        return self._skipOperand(text, index), True
    if op.startswith("=="):
        return nxt, True
    return nxt, True

def _commandPositionAtEnd(self, text: str) -> bool:
    index = 0
    command = True
    while index < len(text):
        index = self._skipSpaces(text, index)
        if index >= len(text):
            break
        redirected = self._skipRedirect(text, index)
        if redirected != index:
            index = redirected
            continue
        char = text[index]
        if char == "@" and command:
            index += 1
            continue
        if char in "&|":
            command = True
            index += 1
            continue
        if char == "(":
            command = True
            index += 1
            continue
        if char == ")":
            command = False
            index += 1
            continue
        if char == '"':
            index = self._skipQuote(text, index)
            command = False
            continue
        word, index = self._readWord(text, index)
        if word == "":
            index += 1
            continue
        if command and word.lower() == "for":
            index = self._afterForDo(text, index)
            command = True
            continue
        if command and word.lower() == "if":
            index, command = self._afterIfCondition(text, index)
            continue
        command = False
    return command
}

fragment DIGIT : [0-9] ;
// Live cmd accepts letters, digits, and many punctuation chars as FOR vars.
// Include ~ so bare %%~ is a FOR metavar (live cmd). %%~fI still prefers
// FOR_VAR_TILDE via longest match when a letter follows. Operators that fail
// live as FOR letters: % | & = ; < >
fragment FOR_VAR_LETTER : [a-zA-Z0-9?#$@_`[\]{}+.\-\\!*():/~] ;

// A bare CR is not a line ending (cmd.exe drops it), so a remark runs to LF.
// An odd trailing caret continues, and the joined physical lines stay inside
// the remark. An even run (^^) does not. LINE_COMMENT is declared before LABEL.
LINE_COMMENT
    : {self._atLineStart()}? '::'
      ( ~[\r\n] | {self._bareCrAhead()}? '\r' )*
      ( {self._endsWithOddCaret()}? '\r'? '\n'
        ( ~[\r\n] | {self._bareCrAhead()}? '\r' )*
      )*
      -> skip
    ;

// Live cmd: a label is a line beginning with ':' and the rest of the physical
// line is the label text (spaces and most punctuation allowed). A bare CR
// does not end the label. An odd trailing caret continues, and those following
// physical lines are part of this label rather than later commands.
LABEL
    : {self._atLineStart()}? ':'
      ( ~[\r\n] | {self._bareCrAhead()}? '\r' )+
      ( {self._endsWithOddCaret()}? '\r'? '\n'
        ( ~[\r\n] | {self._bareCrAhead()}? '\r' )*
      )*
    ;

AT             : '@' ;
// Bare # / $ appear in args and SET names (live cmd). Keep as distinct
// tokens so they are not dropped as recognition errors outside %name%.
HASH           : '#' ;
DOLLAR         : '$' ;
// Bare { } [ ] are ordinary cmd characters (echo payloads, SET names such as
// a{b} / arr[1]). Distinct tokens, same as HASH / DOLLAR. Glued echo[ / echo]
// stay one WORD via longest match because '[' / ']' are WORD continuations.
LBRACE         : '{' ;
RBRACE         : '}' ;
LBRACK         : '[' ;
RBRACK         : ']' ;

// REM as the command verb remarks out the rest of the physical line, so a
// trailing caret does not continue. The '(' of a following parenthesized
// group is left for the parser. echo rem stays a short keyword token.
// REMCASE / rem. stay WORD because _remKeyword rejects a WORD continuation.
// A caret join may sit between the letters of a keyword. The escaped letter
// is still that letter, so d^ / o is DO and r^ / em is REM.
fragment CJ : '^' '\r'? '\n' ;

REM
    : [rR] CJ? [eE] CJ? [mM] {self._remKeyword()}?
      ( {self._remIsVerb()}?
        ( ~[\r\n(] | {self._remInlineParen()}? '(' )
      )*
    ;
FOR            : [fF] CJ? [oO] CJ? [rR] {self._keywordTrailerOk()}? ;
IF             : [iI] CJ? [fF] {self._keywordTrailerOk()}? ;
CALL           : [cC] CJ? [aA] CJ? [lL] CJ? [lL] {self._keywordTrailerOk()}? ;
GOTO           : [gG] CJ? [oO] CJ? [tT] CJ? [oO] {self._keywordTrailerOk()}? ;
SET            : [sS] CJ? [eE] CJ? [tT] {self._keywordTrailerOk()}? ;
SETLOCAL       : [sS] CJ? [eE] CJ? [tT] CJ? [lL] CJ? [oO] CJ? [cC] CJ? [aA] CJ? [lL] {self._keywordTrailerOk()}? ;
ENDLOCAL       : [eE] CJ? [nN] CJ? [dD] CJ? [lL] CJ? [oO] CJ? [cC] CJ? [aA] CJ? [lL] {self._keywordTrailerOk()}? ;
DO             : [dD] CJ? [oO] {self._keywordTrailerOk()}? ;
IN             : [iI] CJ? [nN] {self._keywordTrailerOk()}? ;
EXIST          : [eE] CJ? [xX] CJ? [iI] CJ? [sS] CJ? [tT] {self._keywordTrailerOk()}? ;
DEFINED        : [dD] CJ? [eE] CJ? [fF] CJ? [iI] CJ? [nN] CJ? [eE] CJ? [dD] {self._keywordTrailerOk()}? ;
NOT            : [nN] CJ? [oO] CJ? [tT] {self._keywordTrailerOk()}? ;
ERRORLEVEL     : [eE] CJ? [rR] CJ? [rR] CJ? [oO] CJ? [rR] CJ? [lL] CJ? [eE] CJ? [vV] CJ? [eE] CJ? [lL] {self._keywordTrailerOk()}? ;
CMDEXTVERSION  : [cC] CJ? [mM] CJ? [dD] CJ? [eE] CJ? [xX] CJ? [tT] CJ? [vV] CJ? [eE] CJ? [rR] CJ? [sS] CJ? [iI] CJ? [oO] CJ? [nN] {self._keywordTrailerOk()}? ;
ELSE           : [eE] CJ? [lL] CJ? [sS] CJ? [eE] {self._keywordTrailerOk()}? ;
EXIT           : [eE] CJ? [xX] CJ? [iI] CJ? [tT] {self._keywordTrailerOk()}? ;
SHIFT          : [sS] CJ? [hH] CJ? [iI] CJ? [fF] CJ? [tT] {self._keywordTrailerOk()}? ;
EOF_KW         : [eE] CJ? [oO] CJ? [fF] {self._keywordTrailerOk()}? ;

LPAREN         : '(' ;
RPAREN         : ')' ;
AMP            : '&' ;
PIPE           : '|' ;
AMPAMP         : '&&' ;
PIPEPIPE       : '||' ;
APPEND         : '>>' ;
DUP_OUT        : '>&' ;
DUP_IN         : '<&' ;
GT             : '>' ;
LT             : '<' ;
EQ             : '==' ;
COLON          : ':' ;
SLASH          : '/' ;
EQUALS         : '=' ;
COMMA          : ',' ;
SEMICOLON      : ';' ;
DOT            : '.' ;
BACKSLASH      : '\\' ;
PLUS           : '+' ;
MINUS          : '-' ;

// A preceding digit is part of the operand (`1equ`), not the operator.
EQU            : [eE][qQ][uU] {self._compareOpLeftBoundaryOk()}? ;
NEQ            : [nN][eE][qQ] {self._compareOpLeftBoundaryOk()}? ;
LSS            : [lL][sS][sS] {self._compareOpLeftBoundaryOk()}? ;
LEQ            : [lL][eE][qQ] {self._compareOpLeftBoundaryOk()}? ;
GTR            : [gG][tT][rR] {self._compareOpLeftBoundaryOk()}? ;
GEQ            : [gG][eE][qQ] {self._compareOpLeftBoundaryOk()}? ;
CARET          : '^' ;
ASTERISK       : '*' ;
// Single-character wildcard in file-set masks (FOR /?, DIR, IF EXIST, etc.).
// Distinct from FOR_VAR_LETTER '?' which only applies inside %%? forms.
QUESTION       : '?' ;

// '^' plus CRLF is one escaped ending. The CR is optional so LF-only
// fixtures continue too. A CR that is not followed by LF is BARE_CR, not
// this rule. When the next character is a letter it stays a letter, so this
// skip leaves FOR/DO/IF to match. A space, parenthesis, quote, or separator
// in that position is CONTINUED_WORD instead: it is not a delimiter.
LINE_CONTINUATION
    : '^' '\r'? '\n' -> skip
    ;

// The joining caret escapes the first character of the next physical line.
// That character is not a separator or a quote, so `do^` / ` echo` is one
// word and `& ^` / ` for` is not the FOR keyword.
CONTINUED_WORD
    : '^' '\r'? '\n' [ \t()"'^&|<>!%]
      ( [a-zA-Z0-9_./\\:+\-\u005B\u005D] | ~[\u0000-\u007F] )*
    ;

CARET_ESCAPE
    // Shell metacharacters and whitespace (e.g. FOR /F tokens^=1^ delims^=).
    // Digits/letters after ^ stay as CARET + WORD/NUMBER so SET /A XOR
    // (e.g. "x=5^1") tokenizes correctly; ^^ remains CARET_ESCAPE.
    : '^' ([&|<>()^!"%@,;=] | [ \t])
    ;

// Double quotes do not pair across physical lines, and a caret inside an
// open quote does not continue. A same-line pair is DQ_STRING. An unclosed
// quote is UNMATCHED_DQ through LF (cmd prints the open quote and then runs
// the next physical line as its own command).
DQ_STRING
    : '"' (~[\n"] | '""')* '"'
    ;

// Apostrophes are not cmd string delimiters and do not pair across lines.
// A same-line pair is SQ_STRING; an odd quote is UNMATCHED_SQ through EOL.
// Cross-line pairing would swallow later parentheses inside command groups.
SQ_STRING
    : '\'' (~[\n'] | '\'\'')* '\''
    ;

// A backtick command is one token only while parentheses stay quoted or
// caret-escaped. An unquoted '(' or ')' ends the token so it can close IN (.
fragment BT_QUOTED : '"' (~[\n"] | '""')* '"' ;
fragment BT_ESCAPED_NL : '^' '\r'? '\n' . ;
fragment BT_ESCAPED_PAREN : '^' [()] ;
fragment BT_CHAR : ~[`()"\r\n] ;

BACKTICK_STRING
    : '`' ( '``' | BT_QUOTED | BT_ESCAPED_NL | BT_ESCAPED_PAREN | BT_CHAR )* '`'
    ;

// Valid CALL/? percent-tilde for batch parameters (%~1, %~dp0, %~$PATH:1).
// Letter metavars use FOR_VAR_TILDE (%%~). Modifiers are nxfpdstaz only.
PERCENT_TILDE
    : '%' '~' (
        [nxfpdstazNXFPDSTAZ]* '$' [a-zA-Z_][a-zA-Z0-9_]* ':' [0-9]
      | [nxfpdstazNXFPDSTAZ]* [0-9]
      )
    ;

// Live cmd rejects other %~ forms as invalid path-operator substitution
// (including %~*, bad letters, and %~name% that look like env vars).
// Same-length ties prefer PERCENT_TILDE (declared above).
INVALID_PERCENT_TILDE
    : '%' '~' (
        '*'
      | (~[%\r\n \t&|<>()^,;=+*/])+ '%'?
      )
      {self._invalidPercentTildeAccept()}?
      {
        self.getErrorListenerDispatch().syntaxError(
            self,
            None,
            self._tokenStartLine,
            self._tokenStartColumn,
            'invalid percent-tilde substitution: ' + self.text,
            None,
        )
      }
    ;

// Live cmd accepts a wide env-name charset inside %name% (spaces and most
// punctuation). Exclude '%' (terminator), '=' (SET forbids in names), and
// newlines. Substring/replace forms also exclude ':' in the name portion.
// Names must not start with '~': %~... is percent-tilde (rules above).
fragment ENV_NAME_CHAR : ~[%=\r\n] ;
fragment ENV_NAME_CHAR_NO_COLON : ~[%:=\r\n] ;
// Digits and '*' cannot start %name%: %0-%9 / %* are always PERCENT_ARG
// (longest-match would otherwise treat "%*) do echo %" as one PERCENT_VAR
// when a later %% closes the name). Digit-leading names use !name! instead.
fragment ENV_NAME_START : ~[%=\r\n~0-9*] ;
fragment ENV_NAME_START_NO_COLON : ~[%:=\r\n~0-9*] ;

PERCENT_VAR_SUBSTRING
    : '%' ENV_NAME_START_NO_COLON ENV_NAME_CHAR_NO_COLON* ':' '~' '-'? DIGIT+ (',' '-'? DIGIT*)? '%'
    ;

PERCENT_VAR_REPLACE
    : '%' ENV_NAME_START_NO_COLON ENV_NAME_CHAR_NO_COLON* ':' (~'%' | '%%')+ '=' (~'%' | '%%')* '%'
    ;

PERCENT_VAR
    : '%' ENV_NAME_START ENV_NAME_CHAR* '%'
    ;

PERCENT_ARG
    : '%' [0-9*]
    ;

FOR_VAR_TILDE
    : '%%' '~' ([a-zA-Z]* '$' [a-zA-Z_][a-zA-Z0-9_]* ':' FOR_VAR_LETTER | [a-zA-Z]* FOR_VAR_LETTER)
    ;

FOR_VAR
    : '%%' FOR_VAR_LETTER
    ;

fragment DELAYED_NAME_CHAR : ~[!\r\n] ;
fragment DELAYED_NAME_CHAR_NO_COLON : ~[!:\r\n] ;

BANG_VAR_SUBSTRING
    : '!' DELAYED_NAME_CHAR_NO_COLON+ ':' '~' '-'? DIGIT+ (',' '-'? DIGIT*)? '!'
    ;

BANG_VAR_REPLACE
    : '!' DELAYED_NAME_CHAR_NO_COLON+ ':' (~[!\r\n] | '!!')+ '=' (~[!\r\n] | '!!')* '!'
    ;

BANG_VAR
    : '!' DELAYED_NAME_CHAR+ '!'
    ;

BANG
    : '!'
    ;

TILDE
    : '~'
    ;

PERCENT
    : '%'
    ;

// Include [] (\u005B/\u005D) so blank-line forms like echo[ / echo] stay a
// single WORD token (live cmd accepts those ECHO blank-line spellings).
// Colon stays in WORD for drive paths (C:\...) and /X:value switches. A
// predicate rejects goto:/call:/exit/ glue so those tokenize as the keyword
// plus COLON or SLASH, then the rest of the token.
// Non-ASCII (for example typographic quotes U+201C/U+201D) is ordinary text in
// live cmd and must not raise token recognition errors.
// CARET_JOIN inside a word glues the next letter, or one escaped separator,
// so `d^` / `o` can still be the DO keyword (same length, keyword wins) while
// `do^` / ` echo` is a longer single word and is not DO.
WORD           : (
                   [a-zA-Z_]
                 | ~[\u0000-\u007F]
                 )
                 (
                   [a-zA-Z0-9_./\\:+\-\u005B\u005D]
                 | ~[\u0000-\u007F]
                   | '^' '\r'? '\n' (
                     [ \t()"'^&|<>!%]
                   | [a-zA-Z0-9_./\\:+\-\u005B\u005D]
                   | ~[\u0000-\u007F]
                   )
                 )*
                 {self._wordOk()}?
               ;
HEX_NUMBER     : '0' [xX] [0-9a-fA-F]+ ;
NUMBER         : DIGIT+ ;

WS             : [ \t]+ -> skip ;
// cmd.exe reads a physical line up to LF. The CR of a CRLF pair stays, so
// '^' CRLF is still one escaped ending. One or more LF endings, each with
// an optional CR, are one NEWLINE. A CR with no LF is not a NEWLINE.
NEWLINE        : ('\r'? '\n')+ ;
BARE_CR        : '\r' -> skip ;

UNMATCHED_DQ
    : '"' (~[\n"] | '""')*
    ;

UNMATCHED_SQ
    : '\'' (~[\n'] | '\'\'')*
    ;

UNMATCHED_BACKTICK
    : '`' ( '``' | BT_QUOTED | BT_ESCAPED_NL | BT_ESCAPED_PAREN | BT_CHAR )*
    ;
