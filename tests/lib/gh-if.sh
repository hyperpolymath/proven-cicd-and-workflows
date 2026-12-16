# shellcheck shell=bash
# gh_if_eval <expression> <github-context-json> -> prints true|false; non-zero when it cannot be evaluated.
# Evaluates a GitHub Actions `if:` expression with jq, for the subset these workflows use: github.<path> (event_name, ref,
# repository, event.*), 'strings', numbers, == != >, && || ( ), format('refs/heads/{0}', x), and an optional ${{ }} wrapper.
# Anything outside the subset fails to compile and returns non-zero, so a caller can fail closed.
gh_if_eval() {
  local e=$1 prog
  e=${e#'${{'}; e=${e%'}}'}
  prog=$(printf '%s' "$e" | sed -E "s/format\('refs\/heads\/\{0\}', ([^)]*)\)/(\"refs\/heads\/\" + \1)/g; s/'/\"/g; s/&&/ and /g; s/\|\|/ or /g; s/github\.event_name/\$g.event_name/g; s/github\.event\./\$g.event./g; s/github\.ref/\$g.ref/g; s/github\.repository/\$g.repository/g")
  jq -n -r --argjson g "$2" "($prog) // false | tostring" 2> /dev/null
}
# a merge-queue event, for gh_if_eval
GH_QUEUE_CTX='{"repository":"o/r","event_name":"merge_group","ref":"refs/heads/gh-readonly-queue/main/pr-19-deadbeef","event":{"action":"checks_requested","repository":{"default_branch":"main"}}}'
