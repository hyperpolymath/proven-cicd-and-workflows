# SPDX-License-Identifier: MPL-2.0
# Structural validation of a CI/gate profile (schema_version 2). Slurped input: exactly one
# document. Args: $repository (the repository the gate runs for; the profile must name it),
#       $forbidden (array of status-context names a job may never be called: the gate's own
#       context and the A3 estate-gate name).
# A required check is an identity, not a bare name: the job display name AND the workflow
# file that produces it. Two producers of one display name are two entries.
def clean_string: type == "string" and (explode | all(. >= 32 and . != 127));
def exact($fields): type == "object" and (keys == ($fields | sort));
def repository: clean_string and test("^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$") and (split("/")[1] | . != "." and . != "..");
def job_name($forbidden):
  clean_string and length > 0 and
  (. == (sub("^\\s+"; "") | sub("\\s+$"; ""))) and
  (. as $c | all($forbidden[]; . != $c));
def workflow_path: clean_string and test("^\\.github/workflows/[A-Za-z0-9_.-]+\\.ya?ml$");
# Canary evidence (design 4.3, S5): OPTIONAL until wave 2. A check may become required only with a run that
# passed on the default-branch head AND a recorded run in which it failed on a planted defect; the two
# runs must differ. `at` is when the evidence was recorded (UTC, whole seconds).
def canary: exact(["at", "negative_run_id", "run_id", "sha"]) and
  (.sha | type == "string" and test("^[0-9a-f]{40}$")) and
  (.run_id | type == "number" and . == floor and . > 0 and . < 1e15) and
  (.negative_run_id | type == "number" and . == floor and . > 0 and . < 1e15) and
  (.run_id != .negative_run_id) and
  (.at | type == "string" and test("^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]Z$"));
def entry($forbidden):
  (type == "object") and (.job | job_name($forbidden)) and (.workflow | workflow_path) and
  ((exact(["job", "workflow"])) or (exact(["canary", "job", "workflow"]) and (.canary | canary)));
(length == 1) and
(.[0] |
  ((keys - ["differential"] | sort) == ["checks", "repository", "schema_version"]) and
  ((has("differential") | not) or (.differential | type == "boolean")) and
  .schema_version == 2 and
  (.repository | repository) and (.repository | ascii_downcase) == ($repository | ascii_downcase) and  # GitHub owner/repo names are case-insensitive; every other rule stays exact
  (.checks | type == "array" and length > 0 and
    all(.[]; entry($forbidden)) and
    length == (map([.workflow, .job]) | unique | length) and
    . == sort_by([.workflow, .job])))
