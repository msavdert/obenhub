# Filter of lab/adb: replaces every needle by <redacted> as a fixed string (index/substr, no regex)
# and drops lines of SQLcl's JAVA_TOOL_OPTIONS notice. The needles are the environment variables
# N1..N8 of this one awk process (set as `N1=... awk -f redact.awk`), never argv: a command line is
# readable by every process of the machine in /proc/<pid>/cmdline.
{
  if (index($0, "JAVA_TOOL_OPTIONS")) next
  line = $0
  for (i = 1; i <= 8; i++) {
    n = ENVIRON["N" i]
    if (length(n) == 0) continue
    out = ""
    while ((p = index(line, n)) > 0) {
      out = out substr(line, 1, p - 1) "<redacted>"
      line = substr(line, p + length(n))
    }
    line = out line
  }
  print line
}
