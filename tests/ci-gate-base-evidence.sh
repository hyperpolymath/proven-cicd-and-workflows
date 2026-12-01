#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
# Offline controls for scripts/ci-gate-base-evidence.sh (W49 S6 part 2) and its chain into the differential verdict.
# A fake gh serves canned REST answers from a directory; no network. Example-based regression controls, not
# formally proven tests.
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT
pass=0 bad=0
ok() { pass=$((pass + 1)); echo "ok   $*"; }
no() { bad=$((bad + 1)); echo "FAIL $*"; }
chk() { [[ $2 == "$3" ]] && ok "$1" || no "$1 (got '$2', want '$3')"; }
sha() { local i s=''; for i in $(seq 40); do s+=$1; done; echo "$s"; }
HEAD=$(sha a); T=$(sha b); C1=$(sha c); C2=$(sha d)
NOW=1796000000
mkdir -p "$work/bin" "$work/api"
cat > "$work/bin/gh" <<'GH'
#!/usr/bin/env bash
# fake gh api -i: answers from $FAKE/api by a key derived from the path; missing -> 404
path=''; for x in "$@"; do [[ $x == repos/* ]] && path=$x; done
key=${path%%&page=*}; key=${key//\//_}; key=${key//\?/_}; key=${key//&/_}; key=${key//=/_}
echo "$path" >> "$FAKE/requests.log"
if [[ -f $FAKE/api/unavailable ]]; then printf 'HTTP/2.0 503 Service Unavailable\r\n\r\n{}\n'; exit 1; fi
if [[ -f $FAKE/api/$key ]]; then printf 'HTTP/2.0 200 OK\r\n\r\n'; cat "$FAKE/api/$key"; exit 0; fi
printf 'HTTP/2.0 404 Not Found\r\n\r\n{"message":"Not Found"}\n'; echo 'gh: Not Found (HTTP 404)' >&2; exit 1
GH
chmod +x "$work/bin/gh"
put() { local p=$1 key; key=${p//\//_}; key=${key//\?/_}; key=${key//&/_}; key=${key//=/_}; cat > "$work/api/$key"; }
# a commit's data: <sha> <suite id> <conclusion|none> <completed_at> <title> [annotation message]
commit_data() {
  local s=$1 suite=$2 concl=$3 at=$4 title=$5 msg=${6:-}
  if [[ $concl == none ]]; then
    echo '{"workflow_runs":[]}' | put "repos/o/r/actions/runs?head_sha=$s&per_page=100"
    echo '{"check_runs":[]}' | put "repos/o/r/commits/$s/check-runs?filter=latest&per_page=100"
  else
    jq -n --argjson su "$suite" '{workflow_runs:[{id:($su*10),workflow_id:10,event:"push",name:"T",path:".github/workflows/t.yml",status:"completed",conclusion:"x",check_suite_id:$su,run_attempt:1}]}' \
      | put "repos/o/r/actions/runs?head_sha=$s&per_page=100"
    jq -n --argjson su "$suite" --arg c "$concl" --arg at "$at" --arg t "$title" '{check_runs:[{id:($su*100),name:"test",status:"completed",conclusion:$c,completed_at:$at,check_suite:{id:$su},output:{title:$t,summary:""}}]}' \
      | put "repos/o/r/commits/$s/check-runs?filter=latest&per_page=100"
    if [[ -n $msg ]]; then jq -n --arg m "$msg" '[{annotation_level:"failure",message:$m}]' | put "repos/o/r/check-runs/$((suite * 100))/annotations?per_page=100"
    else echo '[]' | put "repos/o/r/check-runs/$((suite * 100))/annotations?per_page=100"; fi
  fi
}
profile() { printf '{"checks":[{"job":"test","workflow":".github/workflows/t.yml"}],"differential":%s,"repository":"o/r","schema_version":2}\n' "$1" > "$work/profile.json"; }
rules() { # <strict true|false> <context>
  jq -n --argjson s "$1" --arg c "$2" '[{type:"required_status_checks",parameters:{strict_required_status_checks_policy:$s,required_status_checks:[{context:$c}]}}]' | put "repos/o/r/rules/branches/main?per_page=100"
}
setup_base() { # <t concl> <c1 concl> <c2 concl>
  rm -rf "$work/api" "$work/w"; mkdir -p "$work/api" "$work/w"; : > "$work/requests.log"
  echo '{"default_branch":"main"}' | put "repos/o/r"
  jq -n --arg s "$T" '{sha:$s}' | put "repos/o/r/commits/main"
  jq -n --arg a "$T" --arg b "$C1" --arg c "$C2" '[{sha:$a},{sha:$b},{sha:$c}]' | put "repos/o/r/commits?sha=$T&per_page=30"
  rules true CI/gate
  commit_data "$T" 5 "$1" 2026-11-29T12:00:00Z "1 failed" "not ok 1 - test_a"
  commit_data "$C1" 4 "$2" 2026-11-28T12:00:00Z "1 failed" "not ok 1 - test_a"
  commit_data "$C2" 3 "$3" 2026-11-27T12:00:00Z "" ""
  # the head: failing the same way (kept runs, jobs, check runs as the publisher writes them)
  jq -n '[{id:900,workflow_id:10,event:"pull_request",name:"T",path:".github/workflows/t.yml",status:"completed",conclusion:"x",check_suite_id:90,run_attempt:1}]' > "$work/w/kept-runs.json"
  jq -n '[{id:9000,name:"test",status:"completed",conclusion:"failure",completed_at:"2026-11-30T10:00:00Z",check_suite:{id:90},output:{title:"1 failed",summary:""}}]' > "$work/w/check-runs.json"
  jq -n '[{id:900,workflow_id:10,event:"pull_request",name:"T",path:".github/workflows/t.yml",status:"completed",conclusion:"x",created_at:"2026-11-30T09:00:00Z"}]' > "$work/w/wruns.json"
  jq -n -c --slurpfile runs "$work/w/kept-runs.json" --slurpfile checks "$work/w/check-runs.json" -f "$root/profiles/ci-gate/join-checks.jq" > "$work/w/jobs.json"
  echo '[{"annotation_level":"failure","message":"not ok 1 - test_a"}]' | put "repos/o/r/check-runs/9000/annotations?per_page=100"
}
build() { # [head sha]; sets RC, EV
  RC=0; rm -f "$work/w/base-evidence.json"
  env PATH="$work/bin:$PATH" FAKE="$work" REPO=o/r HEAD_SHA="${1:-$HEAD}" CONTEXT=CI/gate GATE_NAME=Gate PROFILE="$work/profile.json" SUITE="$root" WORK="$work/w" \
    CI_GATE_STATUS_LIB="$root/scripts/ci-gate-api.sh" API_CACHE="$work/w/cache" \
    bash "$root/scripts/ci-gate-base-evidence.sh" > "$work/out.txt" 2>&1 || RC=$?
  EV=$(cat "$work/w/base-evidence.json" 2> /dev/null || echo '{}')
}
verdict() { # sets VS (state), VOUT
  VOUT=$(bash "$root/scripts/ci-gate-verdict.sh" --profile "$work/profile.json" --repository o/r --jobs "$work/w/jobs.json" \
    --workflow-runs "$work/w/wruns.json" \
    --gate-name Gate --context CI/gate --now "$NOW" --timeout-minutes 180 --base-evidence "$work/w/base-evidence.json" 2>&1); VS=$(sed -n 's/^state=//p' <<< "$VOUT" | head -1)
}

mkdir -p "$work/w/cache"
# 1 not a differential profile: nothing to do
setup_base failure failure success; profile false; build; chk 'a non-differential profile: exit 3, no file' "$RC:$(test -f "$work/w/base-evidence.json" && echo file || echo none)" '3:none'
# 2 inherited: base red 2 days (since C1), same complete signature
setup_base failure failure success; profile true; build
chk 'a differential profile with a failed identity: exit 0' "$RC" 0
chk 'the base ref and tip are recorded' "$(jq -r '"\(.base_ref) \(.base_sha)"' <<< "$EV")" "main $T"
chk 'strict is read from the ruleset' "$(jq -r .strict <<< "$EV")" true
chk 'head signature is complete (1 test)' "$(jq -c '.entries["t.yml:test"].head' <<< "$EV")" '{"failed_count":1,"tests":["test_a"]}'
chk 'base signature is the same' "$(jq -c '.entries["t.yml:test"].base.sig' <<< "$EV")" '{"failed_count":1,"tests":["test_a"]}'
chk 'red_since is the oldest consecutive failing observation (C1, not T)' "$(jq -r '.entries["t.yml:test"].base.red_since' <<< "$EV")" "$(date -u -d 2026-11-28T12:00:00Z +%s)"
# 3 chained into the verdict: inherited -> not a failure
verdict; chk 'builder -> verdict: an inherited red within the budget is not PR-BROKEN (state success)' "$VS" success
# 4 expired budget: now far later
VOUT=$(bash "$root/scripts/ci-gate-verdict.sh" --profile "$work/profile.json" --repository o/r --jobs "$work/w/jobs.json" \
  --workflow-runs "$work/w/wruns.json" \
  --gate-name Gate --context CI/gate --now "$(( $(date -u -d 2026-11-28T12:00:00Z +%s) + 8 * 86400 ))" --timeout-minutes 180 --base-evidence "$work/w/base-evidence.json" 2>&1)
chk 'builder -> verdict: the same red after 8 days is a failure' "$(sed -n 's/^state=//p' <<< "$VOUT" | head -1)" failure
# 5 the walk never finds a passing commit: red_since null (expired)
setup_base failure failure failure; profile true; build
chk 'all failing to the walk limit: red_since is null' "$(jq -r '.entries["t.yml:test"].base.red_since' <<< "$EV")" null
# 6 the base passes: not inheritable
setup_base success success success; profile true; build
chk 'a passing base tip: state passing, no red_since' "$(jq -r '.entries["t.yml:test"].base.state + " " + (.entries["t.yml:test"].base.red_since|tostring)' <<< "$EV")" 'passing null'
# 7 a cancelled commit in the chain: the onset cannot be shown
setup_base failure cancelled success; profile true; build
chk 'a cancelled commit between tip and passing: red_since null' "$(jq -r '.entries["t.yml:test"].base.red_since' <<< "$EV")" null
# 8 head is the tip: nothing to do
setup_base failure failure success; profile true; build "$T"; chk 'the head is the base tip: exit 3' "$RC" 3
# 9 not strict
setup_base failure failure success; rules false CI/gate; profile true; build; chk 'a ruleset that is not strict: strict false' "$(jq -r .strict <<< "$EV")" false
setup_base failure failure success; rules true Other; profile true; build; chk 'a ruleset that does not require the context: strict false' "$(jq -r .strict <<< "$EV")" false
# 10 unreadable: ruleset missing -> evidence says unreadable, exit 0
setup_base failure failure success; rm -f "$work/api/repos_o_r_rules_branches_main_per_page_100"; profile true; build
chk 'an unreadable ruleset: exit 0 and unreadable true' "$RC:$(jq -r .unreadable <<< "$EV")" '0:true'
# 11 API unavailable: exit 2
setup_base failure failure success; profile true; touch "$work/api/unavailable"; build; chk 'GitHub unavailable: exit 2 (the publisher writes pending)' "$RC" 2
# 12 weak head: no annotation, so a count with no named test
setup_base failure failure success; profile true; echo '[]' | put "repos/o/r/check-runs/9000/annotations?per_page=100"; build
chk 'a head with a count but no named test is incomplete (weak): tests empty' "$(jq -c '.entries["t.yml:test"].head.tests' <<< "$EV")" '[]'
verdict; chk 'builder -> verdict: an incomplete head signature is not inherited (failure)' "$VS" failure
# 13 read-only
chk 'only GET reads: no write method was used' "$(grep -c -- '-X POST\|-X PATCH\|-X PUT\|-X DELETE' "$work/bin/gh" || true)" 0
echo "ci-gate-base-evidence: $pass passed, $bad failed"
((bad == 0))
