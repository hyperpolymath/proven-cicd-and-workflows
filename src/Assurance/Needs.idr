-- SPDX-License-Identifier: MPL-2.0
||| Read a registry of declared checks and the `needs` context of a GitHub
||| Actions verdict job, and build the input for `Assurance.Registry.judge`.
|||
||| How a job ended comes from `needs.<job>.result`, which GitHub writes. What it
||| examined, and whether its planted fault was caught, come from its outputs,
||| which the job writes: `items`, `control` (`red` or `green`) and `revision`.
||| A missing or malformed output earns no credit; it is never read as a pass.
|||
||| These functions are total but no theorem covers them. The fixture corpus in
||| tests/registry-judge.sh exercises them.
module Assurance.Needs

import Assurance.GitHub
import Assurance.Registry
import Assurance.Verdict
import Data.List
import Data.String
import Language.JSON

%default total

plainName : String -> Bool
plainName s = s /= "" && length s <= 100 &&
              all (\c => isAlphaNum c && ord c < 128 || c == '-' || c == '_') (unpack s)

unique : List String -> Bool
unique [] = True
unique (x :: xs) = not (elem x xs) && unique xs

||| One job id a line; `#` starts a comment line. Every listed check is
||| mandatory: an exemption must not come from a file an ordinary change can edit.
export
registry : String -> Maybe (List (Entry String))
registry raw =
  let names = filter keep (map trim (lines raw))
   in if not (null names) && all plainName names && unique names
         then Just (map (\n => MkEntry n Mandatory Applies) names)
         else Nothing
  where
    keep : String -> Bool
    keep s = s /= "" && not (isPrefixOf "#" s)

ended : String -> Maybe Execution
ended "success" = Just CompletedSuccess
ended "failure" = Just CompletedFailure
ended "cancelled" = Just Cancelled
ended "skipped" = Just Skipped
ended _ = Nothing

||| Plain decimal digits only; anything else counts as nothing examined.
count : Maybe JSON -> Nat
count (Just (JString s)) =
  if s /= "" && length s <= 9 && all isDigit (unpack s) then integerToNat (cast s) else 0
count _ = 0

control : Maybe JSON -> Control
control (Just (JString "red")) = WentRed
control (Just (JString "green")) = StayedGreen
control _ = NotExercised

revision : (subject : String) -> Maybe JSON -> Revision
revision subject (Just (JString s)) = if s == subject then CurrentRevision else PreviousRevision
revision _ _ = RevisionUnknown

||| Admission is verified because the caller passes this run's own `needs`
||| context, which no job can write to except through its own outputs.
receipt : (subject : String) -> (String, JSON) -> Maybe (Receipt String)
receipt subject (name, JObject fields) =
  case (lookup "result" fields, lookup "outputs" fields) of
    (Just (JString result), Just (JObject outs)) => do
      execution <- ended result
      Just (MkReceipt name execution (count (lookup "items" outs)) (control (lookup "control" outs))
                      (revision subject (lookup "revision" outs)) AdmissionVerified)
    _ => Nothing
receipt _ _ = Nothing

export
receipts : (subject : String) -> JSON -> Maybe (List (Receipt String))
receipts subject (JObject jobs) = traverse (receipt subject) jobs
receipts _ _ = Nothing

||| A full lower-case commit id.
export
plainSubject : String -> Bool
plainSubject s = length s == 40 && all (\c => isDigit c || (c >= 'a' && c <= 'f')) (unpack s)

||| Jobs that reported but are not declared. A registry that lost a line shows
||| up here, so the caller blocks on it.
export
undeclared : List (Entry String) -> List (Receipt String) -> List String
undeclared es rs = filter (\n => not (elem n (map entryName es))) (map receiptName rs)

||| Why one check does or does not count, in words. Printing only: the verdict
||| is `judge`'s.
export
explain : List (Receipt String) -> String
explain [] = "no result: the job did not report to this verdict"
explain (_ :: _ :: _) = "more than one result"
explain [r] = case execution r of
  CompletedFailure => "the job failed"
  Skipped => "the job was skipped"
  Cancelled => "the job was cancelled"
  NeverStarted => "the job never started"
  StillRunning => "the job did not finish"
  CompletedSuccess =>
    if items r == 0 then "the job succeeded but reported no items examined"
    else case control r of
      StayedGreen => "its planted fault passed, so it cannot go red"
      NotExercised => "no planted fault was put through it"
      WentRed => case revision r of
        PreviousRevision => "its result is for another commit"
        RevisionUnknown => "it did not say which commit it checked"
        CurrentRevision => show (items r) ++ " items examined, planted fault caught"
