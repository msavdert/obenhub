# shellcheck shell=bash
# The parts of run.sh that need no lab, as functions; agent/eval/test_eval.py calls them. Source it, do not run it.

# scenario_script CHECKOUT NAME -> the slice1 script of a scenario, in scenarios/ or scenarios/hard/
scenario_script() {
  local dir=$1/lab/slice1/scenarios f
  for f in "$dir/$2.sh" "$dir/hard/$2.sh"; do
    [ ! -f "$f" ] || { printf '%s\n' "$f"; return 0; }
  done
  return 1
}

# key_scalar KEY NAME -> a top-level scalar of an answer key without its quotes (as judge.py reads it); empty when absent
key_scalar() {
  sed -n "s/^$2:[[:space:]]*//p" "$1" | head -n1 | sed -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'\$/\1/"
}

# shown_entries PAGE [ENTRY...] -> the "Alert:instance" entries shown to the agent: all of them, or those whose alert
# name is in PAGE (comma separated). Fails on a name in PAGE that no entry has.
shown_entries() {
  local page=$1 name e found any=0
  local -a names
  shift
  if [ -z "$page" ]; then
    [ $# -eq 0 ] || printf '%s\n' "$@"
    return 0
  fi
  IFS=', ' read -r -a names <<<"$page"
  for name in "${names[@]}"; do
    [ -n "$name" ] || continue
    found=0
    for e in "$@"; do
      [ "${e%%:*}" != "$name" ] || { printf '%s\n' "$e"; found=1; }
    done
    [ "$found" = 1 ] || { echo "page: $name is not an expected alert" >&2; return 1; }
    any=1
  done
  [ "$any" = 1 ] || { echo "page: no alert name in it" >&2; return 1; }
}

# symptom_since LOG -> HH:MM of the first "symptom since HH:MM" line of a scenario log
symptom_since() {
  grep -m1 -o 'symptom since [0-9][0-9]:[0-9][0-9]' "$1" | awk '{print $3}'
}

# fill_question QUESTION SINCE -> QUESTION with {since} replaced; fails when it has {since} and SINCE is empty
fill_question() {
  local q=$1
  case $q in
    *'{since}'*) [ -n "$2" ] || return 1; q=${q//'{since}'/$2} ;;
  esac
  printf '%s\n' "$q"
}

# write_prompts DIR QUESTION -> DIR/prompt-tools.txt and, when DIR/alerts.json exists, DIR/prompt-event.txt (the
# alerts and the events of DIR/events.json). Without alerts the prompt is the question alone.
write_prompts() {
  local rd=$1 q=$2
  if [ -f "$rd/alerts.json" ]; then
    { echo "$q"; cat "$rd/alerts.json"; } >"$rd/prompt-tools.txt"
    { echo "$q"; cat "$rd/alerts.json"; echo "A diagnosis event collected for these alerts follows."; cat "$rd/events.json"; } >"$rd/prompt-event.txt"
  else
    echo "$q" >"$rd/prompt-tools.txt"
  fi
}

# strip_event FILE -> the diagnosis event as sent to the agent: without the runbook's "Seen in the lab:" block and
# with every lab/<lab>/scenarios/<file> and lab/scenarios/<file> path (subdirectories included) replaced
strip_event() {
  jq '.runbook.section |= (if type == "string" then sub("\n*Seen in the lab:\n(\n|- [^\n]*\n?)*"; "\n") else . end)
      | walk(if type == "string" then gsub("lab/([A-Za-z0-9_./-]*/)?scenarios/[A-Za-z0-9_./-]+"; "[lab script]") else . end)' "$1"
}
