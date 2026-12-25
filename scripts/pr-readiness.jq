# SPDX-License-Identifier: MPL-2.0
include "assurance-github";

# Evaluate saved evidence as of its capture time. The policy and snapshot
# are inputs from the reviewer, never read from the PR's checkout by default.
def row($name;$state;$reason;$sha;$url;$run):
  {requirement:$name,status:$state,applicability_reason:$reason,observed_sha:$sha,evidence_url:$url,run_id:$run};

def job_row($p;$e;$b;$context):
  ($p.checks | map(select(.context==$context)) | first) as $contract |
  ($e.obs.head[$context] // {state:"Absent"}) as $observation |
  ($e.workflow_runs.head | map(select(.path==$contract.workflow and .event==$contract.event)) | max_by(.id)) as $run |
  ($b.runs[($run.id|tostring)] // null) as $detail |
  (if $run then "https://github.com/\($p.repo)/actions/runs/\($run.id)" else null end) as $url |
  (if $observation.state=="Fail" then ["FAIL","current check failed"]
   elif $observation.state=="Pending" then ["PENDING","check is pending"]
   elif $observation.state!="Pass" then ["BLOCKED","current check: "+$observation.state]
   elif any($e.required[]; .context==$context and .integration_id!=null and .integration_id!=15368)
     then ["UNKNOWN","required context belongs to a different GitHub App"]
   elif $contract==null then ["UNKNOWN","required context has no reviewed execution contract"]
   elif $observation.source!="check_run" or $observation.conclusions!=["success"] then ["BLOCKED","missing unambiguous successful check run"]
   elif $run==null or $run.startup_failure or $run.status!="completed" or $run.conclusion!="success"
     then ["BLOCKED","no completed successful workflow"]
   elif $detail.run.id!=$run.id or $detail.run.run_attempt!=$run.run_attempt or $detail.run.head_sha!=$p.head_sha
     or $detail.run.repository.full_name!=$p.repo or $detail.run.path!=$contract.workflow
     or $detail.run.event!=$contract.event or $detail.run.conclusion!=$run.conclusion or $detail.run.status!="completed"
     or $detail.workflow_blob_sha!=$contract.workflow_blob_sha
     then ["BLOCKED","workflow identity, revision, source or attempt did not match"]
   elif ($detail.jobs | jobs_page({subject_sha:$p.head_sha,repository:{full_name:$p.repo}};
          {id:$run.id,attempt:$run.run_attempt,head_branch:$detail.run.head_branch}) | not)
     then ["UNKNOWN","incomplete or invalid jobs page"]
   else ($detail.jobs.jobs | map(select(.name==$context))) as $jobs |
     if ($jobs|length)!=1 then ["BLOCKED","required job did not execute"]
     elif ($jobs[0].steps|map(.name)) != $contract.steps then ["BLOCKED","required steps do not match reviewed workflow"]
     elif classify_job($run;$jobs[0])=="FAILED" then ["FAIL","job or validator step failed"]
     elif classify_job($run;$jobs[0])!="PASSED" then ["BLOCKED","job or validator skipped or unverified"]
     else ["PASS","reviewed job and all its steps completed successfully"] end
   end) as $v |
   row($context;$v[0];$v[1];(if $run then $detail.run.head_sha else null end);$url;$run.id);

# Each report contract pins bytes admitted by an independent reviewer or
# verifier and names the subject and result fields in that producer's format.
def report_row($contract;$reports;$p):
  ($reports[$contract.name] // null) as $r |
  (try ($r.raw | fromjson) catch null) as $data |
  (if $r == null then ["BLOCKED","no independently admitted report"]
   elif $r.digest != $contract.sha256 or $r.url != $contract.url then ["BLOCKED","report provenance mismatch"]
   elif ($data|getpath($contract.subject_path)) != $p.head_sha then ["BLOCKED","report is for another subject"]
   elif ($data|getpath($contract.result_path)) != $contract.expected then ["FAIL","reported result does not satisfy policy"]
   else ["PASS","admitted report satisfies reviewed result predicate"] end) as $v |
  row($contract.name;$v[0];$v[1];(try ($data|getpath($contract.subject_path)) catch null);$contract.url;null);

def readiness($p;$b;$reports):
  require(($p|keys_are(["schema","repo","pr","head_sha","checks","require_signature","required_reports"])) and
    $p.schema=="proven/pr-readiness-policy/v1" and ($p.repo|test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")) and
    ($p.pr|positive) and ($p.head_sha|sha) and ($p.require_signature|type=="boolean") and
    ($p.required_reports|type=="array" and all(.[];
       keys_are(["name","url","sha256","subject_path","result_path","expected"]) and (.name|text_value) and
       (.url|type=="string" and test("^https://[A-Za-z0-9_./?%&=:#~-]+$")) and (.sha256|test("^[0-9a-f]{64}$")) and
       (.expected != null) and (.subject_path|type=="array" and length>0 and all(.[];type=="string" or natural)) and
       (.result_path|type=="array" and length>0 and all(.[];type=="string" or natural)))) and
    ([$p.required_reports[].name]|unique_values) and
    ($p.checks|type=="array" and all(.[];
      keys_are(["context","workflow","event","workflow_blob_sha","steps"]) and (.context|text_value) and
      (.workflow|test("^\\.github/workflows/[A-Za-z0-9_.-]+\\.ya?ml$")) and
      (.event|text_value) and (.workflow_blob_sha|sha) and
      (.steps|type=="array" and length>0 and all(.[];text_value) and unique_values))) and
    ([$p.checks[].context]|unique_values); "invalid_readiness_policy") |
  require(($b|keys_are(["schema","checked_at","evidence","error","runs","commit","reports"])) and
    $b.schema=="proven/pr-readiness-snapshot/v1" and ($b.reports|type=="object") and ($b.runs|type=="object") and ($b.checked_at|time_value); "invalid_snapshot") |
  $b.evidence as $e | "https://github.com/\($p.repo)/pull/\($p.pr)" as $pr |
  (if $b.error!=null or $e==null or $e.head.sha!=$p.head_sha or $e.repo!=$p.repo or $e.pr!=$p.pr
      or $e.evidence_at!=$b.checked_at then
    [row("capture";"BLOCKED";"incomplete, stale or mismatched PR evidence";$e.head.sha;$pr;null)]
   else
    ([($e.required[].context), ($p.checks[].context)]|unique) as $contexts |
    [if ($contexts|length)==0 then row("required checks";"BLOCKED";"no applicable execution requirement";$e.head.sha;$pr;null)
     else $contexts[] | job_row($p;$e;$b;.) end,
     ($e.workflow_runs.head|group_by([.path,.event])[]|max_by(.id)|select(.startup_failure)) as $r |
       row($r.path;"BLOCKED";"latest workflow could not start";$e.head.sha;"https://github.com/\($p.repo)/actions/runs/\($r.id)";$r.id)] +
    [(if $e.pull.review_threads_error!=null or $e.pull.review_threads==null or $e.pull.review_threads.truncated
        or ($e.pull.review_threads.total|natural|not) or ($e.pull.review_threads.unresolved|natural|not)
        or $e.pull.review_threads.unresolved>$e.pull.review_threads.total
        or ($e.pull.approvals|natural|not) or ($e.pull.required_approvals|natural|not) then ["UNKNOWN","incomplete review-thread read"]
      elif $e.pull.review_threads.unresolved!=0 or $e.pull.changes_requested then ["BLOCKED","reviews remain unresolved"]
      elif $e.pull.approvals < $e.pull.required_approvals then ["PENDING","required reviewer approval outstanding"]
      else ["PASS","review threads and required approvals checked"] end) as $v |
      row("review";$v[0];$v[1];$e.head.sha;$pr;null)] +
    [if $e.pull.draft or $e.pull.mergeable!=true or $e.pull.mergeable_state!="clean" or ($e.pull.owner_acts|length)>0 then
      row("PR state";"BLOCKED";"draft, unverified mergeability or outstanding owner action";$e.head.sha;$pr;null) else empty end] +
    [if $p.require_signature then
       (if $b.commit.sha==$p.head_sha and $b.commit.verification.verified==true and $b.commit.verification.reason=="valid"
        then "PASS" else "BLOCKED" end) as $s |
       row("head signature";$s;"verified signature required by this repository";$b.commit.sha;"https://github.com/\($p.repo)/commit/\($p.head_sha)";null)
     else row("head signature";"NOT_APPLICABLE";"signature not required by reviewed policy";null;null;null) end] +
    [$p.required_reports[] | report_row(.;$reports;$p)]
   end) as $rows |
  {schema:"proven/pr-readiness/v1",repo:$p.repo,pr:$p.pr,head_sha:$p.head_sha,checked_at:$b.checked_at,
   overall:(if ($rows|any(.status=="PASS")) and ($rows|all(.status=="PASS" or .status=="NOT_APPLICABLE"))
     then "READY_FOR_APPROVAL" else "IN_PROGRESS" end),requirements:($rows|map(. + {checked_at:$b.checked_at}))};
