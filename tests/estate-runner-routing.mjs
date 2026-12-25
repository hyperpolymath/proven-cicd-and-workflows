// SPDX-License-Identifier: MPL-2.0
// Helper for tests/estate-runner-routing.sh (run with bun: it uses Bun.YAML).
//
// Proves the owned-runner routing of docs/OWNED-RUNNERS.adoc:
//   1. every `runs-on` in .github/workflows/*.yml is the exact routing
//      expression, a reusable-input pass-through, or an allowlisted
//      GitHub-hosted-only job (with a reason);
//   2. every local `uses: ./.github/workflows/X` call of a reusable workflow
//      that takes a `runs-on` input passes the exact expression through it;
//   3. the routing decision, evaluated from the expression TEXT itself (not a
//      hand-written copy of its logic), is right for push, same-repo PR, fork
//      pull_request, fork pull_request_target, deleted-fork PR, schedule and
//      merge_group (a queue run has no pull_request identity, so the fork test
//      cannot see a fork change in it: every queue job goes to ubuntu-24.04),
//      each with ESTATE_RUNNER unset, empty and `estate-owned`;
//   4. negative controls: the expression without its fork guard fails 1-3, and
//      the expression without its merge_group clause fails the queue decision.
import { readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";

// The one routing expression. Workflows must contain this text byte-for-byte.
// The fork guard compares the head repository with this repository rather than
// reading `.fork`: a PR whose fork was deleted has head.repo == null, `.fork`
// is then null (falsy) and would route to the owned runner, whereas
// null != 'owner/repo' is true and keeps it on ubuntu-24.04. A merge_group
// event carries no pull_request payload at all, so that test is false for every
// queued change, fork-originated or not; the `|| github.event_name ==
// 'merge_group'` clause therefore sends every queue job to ubuntu-24.04 (Codex
// security finding on #257: a fork change admitted to the queue must not run on
// owned hardware).
const EXPR =
  "${{ (((github.event_name == 'pull_request' || github.event_name == 'pull_request_target') && github.event.pull_request.head.repo.full_name != github.repository) || github.event_name == 'merge_group') && 'ubuntu-24.04' || (vars.ESTATE_RUNNER != '' && vars.ESTATE_RUNNER || 'ubuntu-24.04') }}";

const ROOT = join(import.meta.dir, "..");
const WF = join(ROOT, ".github/workflows");
const PASSTHROUGH = "${{ inputs.runs-on }}";

// GitHub-hosted-only jobs: `file:job` -> reason. None today (no macos-*,
// windows-* or larger-runner job exists in this repo).
const HOSTED_ONLY = {};
// Jobs that call a PUBLISHED, SHA-pinned reusable workflow. A `with: runs-on`
// there cannot be verified against the pinned revision and would fail the
// call if that revision has no such input, so these wait for a pin bump.
const DEFERRED = {
  "creusot-live-canary.yml:creusot":
    "calls creusot-gate.yml at a pinned published SHA; routing needs a pin bump",
  "secret-scanner.yml:scan":
    "calls secret-scanner-reusable.yml at a pinned published SHA; routing needs a pin bump",
  "proven-lock-gate.yml:proven-lock":
    "stamped copy of templates/proven-lock-gate.yml (proven-stamp.sh refuses hand edits); routing needs a template change and a re-stamp",
};

// Evaluate the routing expression with a small parser (no eval): == != && ||,
// parentheses, single-quoted strings, github.* / vars.* chains. && and || return
// operands, as in GitHub expressions. Missing context values read as ''
// (GitHub reads null, which compares equal to '').
function evaluate(expr, ctx) {
  const body = expr.replace(/^\$\{\{\s*/, "").replace(/\s*\}\}$/, "");
  const tokens = body.match(/'(?:[^']|'')*'|[A-Za-z_][\w.]*|==|!=|&&|\|\||[()]/g) ?? [];
  if (tokens.join("").length + (body.match(/\s/g) ?? []).length !== body.length) {
    throw new Error("routing expression uses syntax the evaluator does not know");
  }
  let i = 0;
  const lookup = (path) => {
    let v = ctx;
    for (const k of path.split(".")) v = v == null ? v : v[k];
    return v == null ? "" : v;
  };
  const primary = () => {
    const t = tokens[i++];
    if (t === "(") { const v = or(); if (tokens[i++] !== ")") throw new Error("missing )"); return v; }
    if (t?.startsWith("'")) return t.slice(1, -1).replaceAll("''", "'");
    if (t && /^[A-Za-z_]/.test(t)) return lookup(t);
    throw new Error(`unexpected token ${t}`);
  };
  const equality = () => {
    const l = primary();
    if (tokens[i] === "==" || tokens[i] === "!=") { const op = tokens[i++]; const r = primary(); return op === "==" ? l === r : l !== r; }
    return l;
  };
  // && and || return an operand (not a boolean), short-circuiting, as in GitHub's language.
  const and = () => { let v = equality(); while (tokens[i] === "&&") { i++; const r = equality(); v = v ? r : v; } return v; };
  const or = () => { let v = and(); while (tokens[i] === "||") { i++; const r = and(); v = v ? v : r; } return v; };
  const result = or();
  if (i !== tokens.length) throw new Error("trailing tokens");
  return result;
}

const ME = "hyperpolymath/proven-cicd-and-workflows";
const pr = (head) => ({ pull_request: { head: { repo: head } } });
const CASES = [
  ["push", "push", {}, false],
  ["same-repo pull_request", "pull_request", pr({ full_name: ME, fork: false }), false],
  ["fork pull_request", "pull_request", pr({ full_name: "someone/fork", fork: true }), true],
  ["fork pull_request_target", "pull_request_target", pr({ full_name: "someone/fork", fork: true }), true],
  ["deleted-fork pull_request (head.repo null)", "pull_request", pr(null), true],
  ["schedule", "schedule", {}, false],
  ["merge_group (queued change; no pull_request payload)", "merge_group", { merge_group: { head_sha: "0".repeat(40), base_sha: "1".repeat(40) } }, true],
  ["merge_group with an empty event", "merge_group", {}, true],
];
const VARS = [["unset", {}], ["empty", { ESTATE_RUNNER: "" }], ["estate-owned", { ESTATE_RUNNER: "estate-owned" }]];

let pass = 0, total = 0;
const failures = [];
function check(ok, what, collect) {
  total++;
  if (ok) pass++;
  else collect.push(what);
}

function load() {
  return readdirSync(WF).filter((f) => f.endsWith(".yml")).sort().map((f) => {
    const text = readFileSync(join(WF, f), "utf8");
    return { f, text, doc: Bun.YAML.parse(text) };
  });
}

function checkAll(expr, collect) {
  // 3. the decision table, from the expression text
  for (const [label, ev, extra, fork] of CASES) {
    for (const [vl, vars] of VARS) {
      const want = fork ? "ubuntu-24.04" : vars.ESTATE_RUNNER ? vars.ESTATE_RUNNER : "ubuntu-24.04";
      const got = evaluate(expr, { github: { event_name: ev, repository: ME, event: extra }, vars });
      check(got === want, `decision ${label} / ESTATE_RUNNER ${vl}: want ${want}, got ${got}`, collect);
    }
  }
  // 1 + 2. every runs-on in the workflow files
  const seen = new Set();
  const files = load();
  const inputRunsOn = new Set(
    files.filter((w) => w.doc?.on?.workflow_call?.inputs?.["runs-on"]).map((w) => w.f),
  );
  for (const { f, text, doc } of files) {
    for (const [job, def] of Object.entries(doc.jobs ?? {})) {
      const key = `${f}:${job}`;
      if (def.uses) {
        const m = /^\.\/\.github\/workflows\/([^@]+)$/.exec(def.uses);
        if (m && inputRunsOn.has(m[1])) {
          check(def.with?.["runs-on"] === expr, `${key}: calls ${m[1]} without routing its runs-on input`, collect);
        } else if (key in DEFERRED) {
          seen.add(key);
          check(true, "", collect);
        }
        continue;
      }
      const ro = def["runs-on"];
      if (key in DEFERRED) {
        seen.add(key);
        check(typeof ro === "string", `${key}: deferred but has no runs-on`, collect);
      } else if (key in HOSTED_ONLY) {
        seen.add(key);
        check(typeof ro === "string" && ro.length > 0, `${key}: allowlisted but has no runs-on`, collect);
      } else if (ro === expr) {
        check(text.includes(expr), `${key}: expression not present byte-for-byte`, collect);
      } else if (ro === PASSTHROUGH && inputRunsOn.has(f)) {
        check(true, "", collect);
      } else {
        check(false, `${key}: runs-on ${JSON.stringify(ro)} is neither the routing expression, an input pass-through nor allowlisted`, collect);
      }
    }
  }
  // allowlists must not rot
  for (const k of [...Object.keys(HOSTED_ONLY), ...Object.keys(DEFERRED)]) {
    check(seen.has(k), `allowlist entry ${k} names no such job`, collect);
  }
  // no owned label may be hard-coded anywhere in the workflows
  for (const { f, text } of files) {
    check(!/estate-owned|self-hosted/.test(text.replaceAll(expr, "")), `${f}: hard-coded owned/self-hosted label`, collect);
  }
}

checkAll(EXPR, failures);
console.log(`routing: ${pass}/${total} checks passed`);
for (const m of failures) console.log(`  FAIL ${m}`);

// 4. negative controls.
// 4a. drop the fork guard; the suite must notice.
const GUARD = "(((github.event_name == 'pull_request' || github.event_name == 'pull_request_target') && github.event.pull_request.head.repo.full_name != github.repository) || github.event_name == 'merge_group') && 'ubuntu-24.04' || ";
const MUTANT = EXPR.replace(GUARD, "");
if (MUTANT === EXPR) { console.log("  FAIL negative control: mutation did not apply"); process.exit(1); }
const mut = [];
const before = { pass, total };
checkAll(MUTANT, mut);
const forkCaught = mut.some((m) => /decision fork pull_request_target \/ ESTATE_RUNNER estate-owned/.test(m));
const driftCaught = mut.some((m) => /not present byte-for-byte|neither the routing expression/.test(m) || /expression/.test(m));
console.log(`negative control (no fork guard): ${mut.length} failures; fork decision caught=${forkCaught}, workflow drift caught=${driftCaught}`);
const controlOk = forkCaught && driftCaught;
console.log(`negative control: ${controlOk ? "PASS" : "FAIL"}`);

// 4b. revert only the merge_group clause (the guard line as it was before the queue fix): a queued change would
// reach the owned runner, so the merge_group decision must fail.
const MUTANT_MG = EXPR.replace(" || github.event_name == 'merge_group'", "");
if (MUTANT_MG === EXPR || /merge_group/.test(MUTANT_MG)) { console.log("  FAIL negative control (merge_group): mutation did not apply"); process.exit(1); }
const mutMg = [];
checkAll(MUTANT_MG, mutMg);
const mgCaught = mutMg.some((m) => /decision merge_group .*ESTATE_RUNNER estate-owned: want ubuntu-24.04, got estate-owned/.test(m));
const mgNoFalsePositive = !mutMg.some((m) => /decision (push|same-repo|schedule)/.test(m));
console.log(`negative control (no merge_group clause): ${mutMg.length} failures; queue decision caught=${mgCaught}, other decisions unaffected=${mgNoFalsePositive}`);
const controlMgOk = mgCaught && mgNoFalsePositive;
console.log(`negative control (merge_group): ${controlMgOk ? "PASS" : "FAIL"}`);

const bad = failures.length > 0 || !controlOk || !controlMgOk;
console.log(`TOTAL: ${bad ? "FAIL" : "PASS"} (${before.pass}/${before.total} routing checks, negative controls ${(controlOk ? 1 : 0) + (controlMgOk ? 1 : 0)}/2)`);
process.exit(bad ? 1 : 0);
