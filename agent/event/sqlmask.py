# SPDX-License-Identifier: Apache-2.0
"""Replace the literals and comments of SQL text with `?` (PostgreSQL and Oracle lexing). Standard library only.

A lexer, not a parser. In a statement, an unterminated string, comment, dollar quote or quoted identifier is replaced
to the end, and a character the lexer does not know replaces the whole statement with UNREADABLE. ALTER SYSTEM,
SESSION, DATABASE, ROLE and USER ... SET keep their literals, because the value of a parameter is what a diagnosis
needs, unless a name in the statement says that the value is a secret or the statement has user mappings or OPTIONS.

In a log message (mask_message) the statements are first found, each as a region of its own, by markers and by lines
that begin like SQL. Text outside every region stays. This is pattern matching: agent/README.md says what it misses.
"""

import re

UNREADABLE = "[statement not readable: replaced]"

_WS = re.compile(r"\s+")
_LINE_COMMENT = re.compile(r"--[^\n\r]*")
# an ORA- code and the container prefix of an Oracle alert log line are not literals
_KEEP = re.compile(r"ORA-\d+|(?<![^\n])Completed:(?=[ \t]*ALTER\b)|(?<![^\n])[A-Za-z_][\w$#]*\(\d+\):")
_Q_STRING = re.compile(r"(?i)n?q'(?=\S)")
_STRING = re.compile(r"(?i)(?:u&|[bxn])?'((?:[^']|'')*)'")
_E_STRING = re.compile(r"(?i)e'(?:[^'\\]|''|\\.)*'", re.DOTALL)
_STRING_START = re.compile(r"(?i)(?:u&|[bxne])?'")
_QUOTED = re.compile(r'(?i)(?:u&)?"(?:[^"]|"")*"')
_DOLLAR = re.compile(r"\$(?:[^\W\d]\w*)?\$")
_PARAM = re.compile(r"\$\d+|:(?:\d+|[^\W\d]\w*)")
_WORD = re.compile(r"[^\W\d][\w$]*")
_ORACLE_WORD = re.compile(r"[^\W\d][\w$#]*")
_NUMBER = re.compile(r"(?:0[xXoObB][0-9a-fA-F_]+|(?:\d[\d_]*(?:\.(?!\.)\d*)?|\.\d+)(?:[eE][+-]?\d+)?)\w*")
_PUNCT = frozenset("()[]{},;.:+-*/<>=~!@#%^&|?$")
_CLOSING = {"[": "]", "{": "}", "<": ">", "(": ")"}
# after one of these words a `-` is the sign of the number, not an operator
_BEFORE_SIGN = frozenset(
    "select where and or not values in then else when return limit offset by is between like set".split()
)
_SECRET_NAME = re.compile(r"(?i)password|passwd|pwd|secret|token|passphrase|credential|api_?key")
# words that can stand before `(` after `::` or AS in a cast, with a length or precision inside
_SIZED = frozenset("numeric decimal varchar char character varying number varchar2 timestamp time float bit".split())


def _block_comment(sql, i, oracle):
    """The end of the comment that starts at `i`, or None. PostgreSQL comments nest. Oracle comments are read as not
    nesting: an assumption, the Comments section of the 19c SQL Language Reference does not say (read 2026-12-25)."""
    if oracle:
        end = sql.find("*/", i + 2)
        return None if end < 0 else end + 2
    depth = 0
    for m in re.compile(r"/\*|\*/").finditer(sql, i):
        depth += 1 if m.group() == "/*" else -1
        if not depth:
            return m.end()
    return None


def _tokens(sql, oracle, standard=False):
    """[(kind, text)]; "open" is what starts and never ends, and it is the last token. None: not readable.
    `standard`: a backslash in a plain '...' is an ordinary character (standard_conforming_strings on, the default);
    otherwise a backslash before a quote there leaves the string open, which is what masking needs."""
    out, i, n = [], 0, len(sql)
    word = _ORACLE_WORD if oracle else _WORD
    while i < n:
        c = sql[i]
        if m := _WS.match(sql, i):
            kind, end = "space", m.end()
        elif m := _LINE_COMMENT.match(sql, i):
            kind, end = "comment", m.end()
        elif sql.startswith("/*", i):
            end = _block_comment(sql, i, oracle)
            kind = "comment" if end else "open"
        elif oracle and (m := _KEEP.match(sql, i)):
            kind, end = "keep", m.end()
        elif m := _Q_STRING.match(sql, i):
            close = _CLOSING.get(sql[m.end()], sql[m.end()]) + "'"
            at = sql.find(close, m.end() + 1)
            kind, end = ("string", at + 2) if at >= 0 else ("open", None)
        elif _STRING_START.match(sql, i):
            escaped = c in "eE"
            m = (_E_STRING if escaped else _STRING).match(sql, i)
            kind, end = ("string", m.end()) if m else ("open", None)
            # a backslash before a quote: with standard_conforming_strings off the string goes on
            if m and not escaped and not standard and "\\'" in m.group():
                kind = "open"
        elif m := _QUOTED.match(sql, i):
            kind, end = "quoted", m.end()
        elif c == '"':
            kind, end = "open", None
        elif m := _DOLLAR.match(sql, i):
            at = sql.find(m.group(), m.end())
            kind, end = ("string", at + len(m.group())) if at >= 0 else ("open", None)
        elif sql.startswith("::", i):
            kind, end = "punct", i + 2
        elif (m := _PARAM.match(sql, i)) and (oracle or c == "$"):
            kind, end = "param", m.end()
        elif m := word.match(sql, i):
            kind, end = "word", m.end()
        elif m := _NUMBER.match(sql, i):
            kind, end = "number", m.end()
        elif c in _PUNCT:
            kind, end = "punct", i + 1
        else:
            return None
        if kind == "open":
            out.append((kind, sql[i:]))
            return out
        out.append((kind, sql[i:end]))
        i = end
    return out


def _sets_parameter(statement):
    """Whether the tokens of one statement are ALTER SYSTEM|SESSION|DATABASE|ROLE|USER ... SET whose literals stay."""
    names = [t.strip('"').lower() for k, t in statement if k in ("word", "quoted")]
    if names[:1] != ["alter"]:
        return False
    rest = names[1:]
    if not rest or rest[0] not in ("system", "session", "database", "role", "user"):
        return False
    if "set" not in rest and not (rest[0] == "system" and "reset" in rest):
        return False
    if "mapping" in rest[:3] or "options" in rest:
        return False
    return not any(_SECRET_NAME.search(name) and name != "password_encryption" for name in names)


def _statements(tokens):
    """The tokens split into statements: at `;`, and an ALTER also at a line end, so that only the line of an
    ALTER ... SET can keep its literals: what is on the next line may be another statement."""
    statements, current, first = [], [], None
    for kind, text in tokens:
        if kind in ("space", "comment") and "\n" in text and first == "alter":
            statements.append(current)
            current, first = [], None
        current.append((kind, text))
        if first is None and kind not in ("space", "comment", "keep"):
            first = text.lower()
        if (kind, text) == ("punct", ";"):
            statements.append(current)
            current, first = [], None
    statements.append(current)
    return statements


def _sized(seen):
    """Whether a `(` after these tokens holds the length or precision of a cast."""
    if not seen or seen[-1][0] != "word":
        return False
    i = len(seen) - 2
    while i > 0 and seen[i][1] == ".":
        i -= 2
    before = seen[i][1].lower() if i >= 0 else ""
    return before == "::" or (before == "as" and seen[-1][1].lower() in _SIZED)


def _mask(sql, oracle):
    """(masked, how many were replaced, whether something in it was left open or could not be read)."""
    tokens = _tokens(sql, oracle)
    if tokens is None:
        return UNREADABLE, 1, True
    out, count = [], 0
    for statement in _statements(tokens):
        keep = _sets_parameter(statement)
        seen = []  # (kind, text, index in out) of the tokens that are not space or comment
        modifier = False  # inside the length or precision of a cast: ::numeric(10,2)
        for kind, text in statement:
            new = text
            if kind == "comment":
                new = "-- ?" if text.startswith("--") else "/* ? */"
                count += new != text
            elif kind == "open":
                new = "?"
                count += 1
            elif kind == "string" and not keep:
                new = "?"
                count += 1
            elif kind == "number" and not keep and not modifier:
                new = "?"
                count += 1
                if seen and seen[-1][1] == "-":
                    before = seen[-2] if len(seen) > 1 else None
                    if (
                        before is None
                        or (before[0] == "punct" and before[1] not in (")", "]", "?"))
                        or (before[0] == "word" and before[1].lower() in _BEFORE_SIGN)
                    ):
                        out[seen[-1][2]] = ""
            if text == "(" and _sized(seen):
                modifier = True
            elif text == ")" or (modifier and kind not in ("number", "space", "comment") and text not in (",", "(")):
                modifier = False
            if kind not in ("space", "comment"):
                seen.append((kind, text, len(out)))
            out.append(new)
    return "".join(out), count, bool(tokens) and tokens[-1][0] == "open"


def words(sql):
    """The statements of PostgreSQL text, split at `;`: each a list of its lower-case words (quoted identifiers
    without their quotes) and punctuation, without comments, literals and what parentheses hold (`()` stays).
    Parentheses around a whole statement are dropped and the option list of EXPLAIN stays, with its values. The
    body of a function written as BEGIN ATOMIC ... END belongs to its CREATE statement."""
    tokens = _tokens(sql, False, standard=True)
    if tokens is None:  # a character the lexer does not know: the words are still the words
        tokens = [("word", w) if w != ";" else ("punct", w) for w in re.findall(r"[^\W\d][\w$]*|;", sql)]
    out, current, depth = [], [], 0
    options = False  # inside EXPLAIN (...)
    atomic = 0  # open BEGIN ATOMIC and CASE of a function body
    previous = None  # the token before, in lower case
    for kind, text in tokens:
        if kind in ("space", "comment"):
            continue
        word = text.lower() if kind == "word" else None
        if atomic:
            if previous not in (".", "as"):  # t.end and AS case are names
                atomic += {"case": 1, "end": -1}.get(word, 0)
        elif word == "atomic" and current[-1:] == ["begin"] and current[0] == "create":
            atomic = 1
        previous = text.lower()
        if text == "(" and kind == "punct":
            if not depth and current == ["explain"]:
                options = True
                current.append("(")
            elif not depth and not current:
                continue
            elif not depth:
                current.append("()")
            depth += 1
        elif text == ")" and kind == "punct":
            depth = max(0, depth - 1)
            if options and not depth:
                options = False
                current.append(")")
        elif not depth and not atomic and kind == "punct" and text == ";":
            out.append(current)
            current = []
        elif (not depth and kind in ("word", "quoted", "punct")) or options:
            current.append(text.strip("'\"").lower())
    out.append(current)
    return [s for s in out if s]


def mask(sql, oracle=False):
    """(`sql` with every string literal, number and comment replaced by `?`, how many were replaced)."""
    return _mask(sql, oracle)[:2]


# ---- statements inside a message --------------------------------------------------------------------------------

# after one of these, statement text follows
_MARKERS = r"""\bSQL[ ]statement[ ]below\b[^\n]*:\s*
    |\bstatement:\s*
    |\bquery(?:[ ]text)?:\s*
    |\bSQL[ ](?:statement|expression)[ ]"
    |\bsignalled[ ]during:\s*
    |\bprocess[ ]\d+:[ ]
    |\bduration:[ ][0-9.]+[ ]ms[ ]+(?:parse|bind|execute)\b[^\n]{0,200}?:[ \t]+
    |\bexecute[ ](?:<unnamed>|[\w$#/]+):[ ]
    |\bparameters:\s*(?=\$)"""
_HINT = r"(?:/\*(?:(?!\*/).){0,300}\*/[ \t]*)?"
_NAME = r'(?:[\w$#]+|"[^"\n]*")(?:\.(?:[\w$#]+|"[^"\n]*"))*'
_IF_EXISTS = r"(?:IF\s+(?:NOT\s+)?EXISTS\s+)?"
_MODIFIERS = (
    r"(?:OR\s+REPLACE\s+)?(?:(?:GLOBAL|TEMPORARY|TEMP|UNLOGGED|BIGFILE|SMALLFILE|UNIQUE|PUBLIC|PLUGGABLE|MATERIALIZED|"
    r"FOREIGN)\s+)*"
)
_OBJECTS = (
    r"(?:SYSTEM|SESSION|DATABASE|TABLESPACE|TABLE|INDEX|VIEW|USER|ROLE|SEQUENCE|FUNCTION|PROCEDURE|TRIGGER|SCHEMA|TYPE|"
    r"EXTENSION|SERVER|SUBSCRIPTION|PUBLICATION|PROFILE|SYNONYM|PACKAGE|DIRECTORY|DISKGROUP|PFILE|SPFILE|CONTROLFILE|"
    r"RESTORE|LINK)\b"
)
_WITH = rf"WITH\s+(?:RECURSIVE\b|{_NAME}\s*(?:\([^()]{{0,300}}\)\s*)?AS\s*(?:(?:NOT\s+)?MATERIALIZED\s*)?\()"
_UPDATE = rf"UPDATE\s+{_HINT}(?:ONLY\s+)?{_NAME}(?:\s+(?:AS\s+)?(?!SET\b)[\w$#]+)?\s+SET\b"
# what begins a line of a log that is a statement: the first word, with a second one where the first is also prose
_IN_LOG = rf"""(?:ALTER|CREATE|DROP)\s+{_MODIFIERS}{_OBJECTS}
    |(?:INSERT|MERGE)\s+{_HINT}INTO\b|DELETE\s+{_HINT}FROM\b|TRUNCATE\s+TABLE\b
    |(?:FLASHBACK\s+DATABASE|ADMINISTER\s+KEY|SELECT|GRANT|REVOKE|DECLARE)\b
    |{_WITH}|{_UPDATE}
    |(?:BEGIN|CALL)\s+[\w$#.]+\s*[.(]|COPY\s+{_NAME}[^\n]{{0,300}}?\b(?:FROM|TO)\b|DO\s+\$
    |EXPLAIN\s+(?:\(|ANALY[SZ]E\b|VERBOSE\b|SELECT\b|INSERT\b|UPDATE\b|DELETE\b|MERGE\b|WITH\b)|VALUES\s*\(
    |PREPARE\s+[\w$#]+\s*(?:\([^()\n]{{0,300}}\)\s*)?AS\b"""
# the same for the prose of a change record: only a whole SQL shape
_IN_PROSE = rf"""SELECT\b[^;]{{0,500}}?\bFROM\s+[\w"($]
    |{_UPDATE}\s*[\w"(]+[^;=\n]{{0,100}}=
    |INSERT\s+{_HINT}INTO\s+{_NAME}\s*(?:\([^()]{{0,300}}\)\s*)?(?:VALUES|SELECT|WITH)\b
    |DELETE\s+{_HINT}FROM\s+(?:ONLY\s+)?{_NAME}(?:\s+(?:AS\s+)?(?!WHERE\b|USING\b)[\w$#]+)?\s*(?:WHERE\b|USING\b|;|$)
    |{_WITH}
    |ALTER\s+USER\s+MAPPING\b
    |ALTER\s+(?:SYSTEM|SESSION)\s+(?:SET|RESET)\b
    |ALTER\s+(?:ROLE|USER|DATABASE)\s+{_NAME}[^;\n]{{0,100}}?\b(?:SET|RESET|PASSWORD|IDENTIFIED|OPTIONS|LINK)\b
    |ALTER\s+TABLE\s+{_IF_EXISTS}(?:ONLY\s+)?{_NAME}\s+(?:ADD|ALTER|DROP|RENAME|SET|MODIFY|OWNER|ENABLE|DISABLE)\b
    |CREATE\s+{_MODIFIERS}(?:TABLE|VIEW)\s+{_IF_EXISTS}{_NAME}\s*(?:\(|AS\b)
    |CREATE\s+(?:OR\s+REPLACE\s+)?(?:FUNCTION|PROCEDURE)\s+{_NAME}\s*\(
    |CREATE\s+(?:UNIQUE\s+)?INDEX\s+(?:CONCURRENTLY\s+)?{_IF_EXISTS}(?!ON\b){_NAME}\s+ON\s+{_NAME}\s*(?:USING\s+\w+\s*)?\(
    |CREATE\s+(?:ROLE|USER|SUBSCRIPTION|SERVER)\s+{_NAME}\s+(?:WITH|PASSWORD|CONNECTION|IDENTIFIED|FOREIGN|OPTIONS)\b"""
# before the command on its line
_LINE_HEAD = r"(?:[ \t(]|/\*(?:(?!\*/).){0,2000}\*/|[\w$#]+\(\d+\):|Completed:)*+"


def _starts(commands):
    return re.compile(rf"(?imx){_MARKERS}|^(?P<line>){_LINE_HEAD}(?=(?:{commands}))")


_LOG_STARTS, _PROSE_STARTS = _starts(_IN_LOG), _starts(_IN_PROSE)
_COMMAND = re.compile(rf"(?ix)\s*{_LINE_HEAD}(?:{_IN_LOG})")
_INNER_COMMAND = re.compile(rf"(?ix)\n{_LINE_HEAD}(?:{_IN_LOG})")
# a line that ends the region before it
_FIELD = (
    r"(?:(?:LOG|ERROR|WARNING|FATAL|PANIC):[ \t]+)?(?:(?:DETAIL|HINT|CONTEXT|STATEMENT|QUERY|LOCATION|parameters|duration):"
    r"|PL/pgSQL[ ]function|SQL[ ](?:statement|expression)[ ]\"|process[ ]\d+:)"
)
_END = re.compile(rf"(?i)\n(?=[ \t]*{_FIELD})")
_ORACLE_END = re.compile(rf"(?i)\n(?=[ \t]*(?:{_FIELD}|ORA-\d+))")
_ORACLE_CODE = re.compile(r"\n(?=[ \t]*ORA-\d+)")
# the closing quote of SQL statement "...". A quote before any other line may be part of the statement
_LAST_QUOTE = re.compile(r'"(?=[ \t]*\Z)')
# the values of a row in a DETAIL line: Key (a)=(value) already exists, Failing row contains (values).
_ROW = re.compile(r"\)=\(|\bFailing row contains \(")
_ROW_END = re.compile(r"(?s)(.*)(\)(?: already | is | conflicts |\.?[ \t]*(?=\n|\Z)).*)")
_NEXT_ROW = re.compile(rf"\n(?=[ \t]*{_FIELD})|(?=\)=\(|\bFailing row contains \()")


def _rows(text):
    """(`text` with what stands between the parentheses of a row replaced, how many)."""
    out, count, done = [], 0, 0
    for m in _ROW.finditer(text):
        if m.start() < done:
            continue
        stop = _NEXT_ROW.search(text, m.end())
        part = text[m.end() : stop.start() if stop else len(text)]
        ending = _ROW_END.fullmatch(part)
        value, rest = ending.groups() if ending else (part, "")
        done = m.end() + len(part)
        if value not in ("***", "?"):
            value, count = "?", count + 1
        out.append((m.end(), done, value + rest))
    for start, end, new in reversed(out):
        text = text[:start] + new + text[end:]
    return text, count


def _region_end(text, start, marker, oracle):
    """Where the statement that begins at `start` ends."""
    if "below" in marker.lower():  # Oracle's "SQL statement below (...):" everything up to the next code
        m = _ORACLE_CODE.search(text, start)
    else:
        m = (_ORACLE_END if oracle else _END).search(text, start)
    end = m.start() if m else len(text)
    if marker.endswith(
        '"'
    ):  # SQL statement "...": a quote with the statement complete, and nothing but a field after it
        for q in _LAST_QUOTE.finditer(text, start, end):
            if not _mask(text[start : q.start()], oracle)[2]:
                return q.start()
    return end


def mask_message(text, oracle=False, prose=False):
    """(`text` with the statement text in it masked, how many spans were replaced). Each statement region is masked
    on its own. `prose`: the text is a change record's sentence, where a line needs a whole SQL shape.

    A region that is left open may be cut, or the line that ended it may be inside its literal. So after one, the text
    between regions is replaced, and so is a following region unless it begins with a SQL command and is complete."""
    starts = _PROSE_STARTS if prose else _LOG_STARTS
    out, count, pos, left_open = [], 0, 0, False

    def outside(part):
        nonlocal count
        if left_open and part.strip():
            count += 1
            return "\n?"
        part, n = _rows(part)
        count += n
        return part

    while m := starts.search(text, pos):
        is_line = m.group("line") is not None
        start = m.start() if is_line else m.end()
        end = _region_end(text, m.end(), "" if is_line else m.group().rstrip(), oracle)
        masked, n, is_open = _mask(text[start:end], oracle)
        # open (or cut by the keyword rule, which leaves `***` to the end), with a line that begins like another
        # statement: the quotes of the two can have paired up, so nothing after the first replaced span is kept
        if (is_open or masked.endswith("***")) and "?" in masked and _INNER_COMMAND.search(text, start, end):
            masked = masked[: masked.index("?") + 1]
        if left_open:
            # the line end and the marker stay
            gap = text[pos:start]
            last = gap.rfind("\n") + 1
            if gap[:last].strip():
                out.append("\n?\n")
                count += 1
            else:
                out.append(gap[:last])
            out.append(gap[last:])
            if is_open or not _COMMAND.match(text, start, end):
                masked, n, is_open = "?", 1, True
        else:
            out.append(outside(text[pos:start]))
        out.append(masked)
        count += n
        left_open = is_open
        pos = end
        if end >= len(text):
            break
    out.append(outside(text[pos:]))
    return "".join(out), count
