# Proven granular rollout census — 15/12/2026

Jonathan approved: CI gate standard across all estates + highly granular
proven-tests-and-benches + proven-cicd-and-workflows on everything,
phased active repos first, per-repo profiles, `CI / gate` required only
after reliable reporting. No bypass, no test weakening.

## Denominators (verified 15/12/2026, sequential connector reads, no 429)
- CI-gate profiles in hyperpolymath/proven-cicd-and-workflows: **31**
  (hyperpolymath 26, stuff-of-awe 3, catachresis-colloquium 1 [enaction-engine],
  metadatastician 1 [mpsci]).
- Active estate repos audited for caller `.github/workflows/ci-gate.yml`: **22**.
  Caller present **5/22**: catachresis-colloquium/Enaction-Engine,
  hyperpolymath/mathesis, hyperpolymath/proven-cicd-and-workflows,
  hyperpolymath/prover-images, stuff-of-awe/awesome-idris2.
  Caller absent **17/22**: IDApTIK, Game-Server-Admin, evil-weevil,
  Universal-Modding-Studio, reflexive-ai-studio,
  Standard-Operating-Psychopathy, burble, standards, gossamer,
  journalism-commons, zigzag-testing, proven-tests-and-benches,
  valence-shell, echidna, hypatia, awesome-dafny, awesome-cvc5.
- Profile present but caller unverified/absent is not coverage; caller
  present without matching profile jobs reporting is false-fail risk
  (awesome-idris2 PR #49: gate on main, old head jobs never reported).

## Per-repo PR-shaped sequence (each PR Closes its sub-issue only when done)
1. Census: workflows/jobs inventory, test/bench categories present/absent.
2. Manifest: `.proven.toml` (proven/manifest/v1), 18 categories x aspects,
   every N/A justified in writing, no silent omission.
3. Granular lanes: proven-tests-and-benches lanes (unit/property/fuzz/
   mutation/chaos/contract/bench/coverage as applicable) + proven-cicd
   caller lanes, each lane named, timed out, pinned by full SHA.
4. CI-gate profile: exact job names that actually report on main/PRs;
   caller staged as maintainer patch where connector workflow 403.
5. Receipts: machine receipt per lane run; grade derived, never assigned.
6. Enforcement: make `CI / gate` required only after >=1 week / several PRs
   of reliable reporting incl. negative control (deliberate fail seen red).

## N/A rule
N/A requires: category, reason tied to repo nature, compensating lane,
review date. Docs-only/awesome-list repos: code lanes N/A, link/governance/
secret lanes still apply. Private repos: same lanes, receipts stay private.

## Blockers
- Connector cannot write `.github/workflows/*` (403 verified repeatedly):
  caller/profile-enforcement steps are maintainer patches, staged in
  `caller-ci-gate.yml.patch` template (pin ee4a554d... from awesome-idris2).
- Joshua away until 08/01/2027: reviews batched, no bypass.

## CI/CD squabbler (added 15/12/2026)
Identified: hyperpolymath/cicd-squabbler — standalone per-repo CI/CD fighter,
drives stuck pipeline to legitimate green (squabble != bypass, SPARK-proved
invariant), v0.1 active development, chains/zero-job/fight modes.
Attach form: `.github/workflows/cicd-squabbler.yml` caller (standards +
hypatia exemplars; standards uses local cicd-squabbler-reusable.yml).
Census 22 active repos: present **2/22** (metadatastician/standards,
hyperpolymath/hypatia), absent **20/22**.
Verify perfectly per repo = caller reports on PR+main+schedule, chains
no dead upstream/cycle, fight report propose-only, negative control red
seen, no paths-filter deadlock, secrets never inherit.
Blocker: workflow-file connector 403 -> maintainer patch per repo;
cross-repo reusable pin must be confirmed from cicd-squabbler releases.
