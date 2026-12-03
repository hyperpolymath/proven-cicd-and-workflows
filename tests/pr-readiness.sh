#!/usr/bin/env bash
# SPDX-License-Identifier: MPL-2.0
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cli=$root/scripts/pr-readiness.sh
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT; cd "$tmp"
jq '.evidence as $e |
  {schema:"proven/pr-readiness-policy/v1",repo:$e.repo,pr:$e.pr,head_sha:$e.head.sha,
   require_signature:true,required_reports:[],checks:[$e.required[].context|
    {context:.,workflow:".github/workflows/ci.yml",event:"pull_request",workflow_blob_sha:$e.head.tree,steps:["Validate"]}]}' \
  "$root/docs/design/pr-verdict/fixtures/ready-clean.json" > policy
jq '.evidence as $e | $e.evidence_at as $t | $e.head.sha as $sha |
  {id:41,name:"CI",path:".github/workflows/ci.yml",event:"pull_request",status:"completed",conclusion:"success",
   run_attempt:1,created_at:$t,startup_failure:false} as $run |
  {schema:"proven/pr-readiness-snapshot/v1",checked_at:$t,reports:{},evidence:($e|.workflow_runs.head=[$run]),error:null,
   commit:{sha:$sha,verification:{verified:true,reason:"valid"}},
   runs:{"41":{run:($run+{head_sha:$sha,head_branch:"feature",repository:{full_name:$e.repo}}),workflow_blob_sha:$e.head.tree,
    jobs:{total_count:2,jobs:[$e.required|to_entries[]|
      {id:(.key+1),name:.value.context,run_id:41,run_attempt:1,head_sha:$sha,head_branch:"feature",
       run_url:"https://api.github.com/repos/o/r/actions/runs/41",status:"completed",conclusion:"success",
       created_at:$t,started_at:$t,completed_at:$t,
       steps:[{number:1,name:"Validate",status:"completed",conclusion:"success",started_at:$t,completed_at:$t}]}]}}}}' \
  "$root/docs/design/pr-verdict/fixtures/ready-clean.json" > snapshot
bash "$cli" policy snapshot > receipt
jq -e '.overall=="READY_FOR_APPROVAL" and (.requirements|length)==4 and all(.requirements[];.status=="PASS")' receipt >/dev/null
bash "$cli" policy snapshot --markdown | grep READY_FOR_APPROVAL
control() {
  local file=$1 mutant=$2 reason=$3 rc=0
  jq "$mutant" "$file" > changed
  if [[ $file == policy ]]; then bash "$cli" changed snapshot >receipt || rc=$?
  else bash "$cli" policy changed >receipt || rc=$?; fi
  [[ $rc == 1 ]]
  jq -e --arg r "$reason" '.overall=="IN_PROGRESS" and any(.requirements[];.applicability_reason|contains($r))' receipt >/dev/null
}
control snapshot '.runs["41"].jobs.jobs[0].steps[0].conclusion="skipped"' 'skipped'
control snapshot 'del(.evidence.obs.head.build)' 'Absent'
control snapshot '.runs["41"].run.head_sha=.evidence.base.tip' 'revision'
control snapshot '.runs["41"].jobs.jobs[0].steps[0].conclusion="failure"' 'validator step failed'
control snapshot '.evidence.workflow_runs.head[0].startup_failure=true' 'could not start'
control snapshot '.runs["41"].jobs={total_count:0,jobs:[]}' 'did not execute'
control snapshot '.error="API 403"' 'incomplete'
control policy '.required_reports=[{name:"Hypatia",url:"https://example.org/report",sha256:("a"*64),subject_path:["sha"],result_path:["accepted"],expected:true}]' 'no independently admitted report' 
control snapshot '.commit.verification.verified=false' 'verified signature required'
control snapshot '.evidence.pull.review_threads={total:1,unresolved:1,truncated:false}' 'unresolved'
raw=$(jq -cn --arg sha "$(jq -r .head_sha policy)" '{sha:$sha,accepted:true}')
digest=$(printf %s "$raw" | sha256sum | cut -d' ' -f1)
jq --arg digest "$digest" '.required_reports=[{name:"fleet",url:"https://example.org/fleet",sha256:$digest,
  subject_path:["sha"],result_path:["accepted"],expected:true}]' policy > with-report
jq --arg raw "$raw" '.reports.fleet={url:"https://example.org/fleet",raw:$raw}' snapshot > reported
bash "$cli" with-report reported > receipt
jq -e 'any(.requirements[];.requirement=="fleet" and .status=="PASS")' receipt >/dev/null
jq '.reports.fleet.raw += " "' reported > tampered
if bash "$cli" with-report tampered > receipt; then exit 1; fi
jq -e 'any(.requirements[];.applicability_reason=="report provenance mismatch")' receipt >/dev/null
echo 'ok - healthy receipt and ten fail-closed controls'
