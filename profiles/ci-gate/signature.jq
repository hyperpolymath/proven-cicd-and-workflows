# SPDX-License-Identifier: MPL-2.0
# The ONE failure-signature rule of the W49 verdict (design 3.2 as revised in 7208a2e), shared by
# scripts/pr-evidence.sh and scripts/ci-gate-base-evidence.sh so the evidence record and the gate can never
# disagree about what a signature is. Run with:
#   jq -n --argjson ann <annotations array> --argjson steps <failing step names> --argjson zero <true|false|null>
#         --arg out "<check-run title and summary>" -f profiles/ci-gate/signature.jq
# Output {failed_count, strength, steps, messages, tests, zero_steps, infra}: strong only when COMPLETE (a reported
# failing-test count n > 0 and exactly n distinct named tests); annotations alone, and boilerplate such as
# "Process completed with exit code N.", are never an identity.
def mask: gsub("[0-9a-fA-F]{40}"; "<sha>") | gsub("/home/runner[^ \"]*"; "<path>")
          | gsub("[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z?"; "<ts>") | gsub("[0-9]+"; "<n>") | gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "");
# Boilerplate every failed step emits says nothing about WHICH failure it is: never an identity.
def generic: test("^process completed with exit code <n>\\.?$"; "i") or test("^the operation was canceled\\.?$"; "i");
def infra_msg: test("payments? .*(failed|spending limit)|spending limit|billing"; "i");
def runner_msg: test("the job was not started|runner.*(lost communication|unavailable|offline)|self-hosted runner.*lost"; "i");
([ $ann[] | select(.annotation_level == "failure") | (.message // "") ]) as $raw
| ([ $raw[] | select(test("^\\s*(not ok|FAIL(ED)?:?|--- FAIL:|✗|failures?:)\\s*"; "i")) | sub("^\\s*(not ok|FAIL(ED)?:?|--- FAIL:|✗|failures?:)\\s*[0-9]*\\s*-?\\s*"; ""; "i") | mask | select(length > 0) ] | unique) as $tests
| ([ $raw[] | mask | select(length > 0 and (generic | not)) ] | unique) as $msgs
# The failing-test COUNT the run itself reports (check-run title or summary, or an annotation), read before masking.
| (($out + " " + ($raw | join(" "))) | [ scan("(?i)([0-9]+)\\s+(?:tests?\\s+)?(?:failed|failures?)"), scan("(?i)(?:failed|failures?):\\s*([0-9]+)") ] | map(.[0] | tonumber) | first) as $count
# design 3.2 (7208a2e): strong only when COMPLETE: a count n > 0 and exactly n distinct identities.
| { failed_count: $count, strength: (if $count != null and $count > 0 and ($tests | length) == $count then "strong" else "weak" end),
    steps: ($steps | map(mask) | unique), messages: $msgs, tests: $tests,
    zero_steps: $zero,
    infra: (if any($raw[]; infra_msg) and $zero == true then "Billing"
            elif any($raw[]; runner_msg) then "RunnerUnavailable" else null end) }
