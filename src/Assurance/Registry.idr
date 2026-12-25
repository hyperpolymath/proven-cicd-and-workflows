-- SPDX-License-Identifier: MPL-2.0
||| Judge receipts against the checks that were declared, not against the
||| receipts that arrived.
|||
||| `Assurance.Verdict.decide` is sound for the observations it is given, but an
||| observation has no name, so a check that produced nothing leaves no trace.
||| Here every registry entry yields exactly one observation, with or without a
||| receipt, and `decide` is applied to those. The kernel itself is unchanged.
|||
||| Trusted, not proved: that the registry lists every check that matters, and
||| that receipts are honest about what ran.
module Assurance.Registry

import Assurance.Verdict
import Data.List.Elem
import Data.So
import Decidable.Equality

%default total

||| One declared check. Obligation and applicability come from policy; a receipt
||| has no field with which to weaken them.
public export
record Entry name where
  constructor MkEntry
  entryName     : name
  obligation    : Obligation
  applicability : Applicability

||| What happened when a deliberately planted fault was put through the check at
||| the same revision. WentRed means it failed for that fault's own reason.
public export
data Control = WentRed | StayedGreen | NotExercised

||| What one check reported. `items` counts what it examined.
public export
record Receipt name where
  constructor MkReceipt
  receiptName : name
  execution   : Execution
  items       : Nat
  control     : Control
  revision    : Revision
  admission   : Admission

||| The execution a receipt is credited with. Success that examined nothing, or
||| whose check has not been seen to fail, is credited as never having started.
public export
credited : Execution -> Nat -> Control -> Execution
credited CompletedSuccess (S _) WentRed = CompletedSuccess
credited CompletedSuccess _ _ = NeverStarted
credited other _ _ = other

public export
matching : DecEq name => name -> List (Receipt name) -> List (Receipt name)
matching n [] = []
matching n (r :: rs) with (decEq n (receiptName r))
  _ | Yes _ = r :: matching n rs
  _ | No _  = matching n rs

||| What the receipts for one check amount to. None, or more than one, is
||| unresolved: neither silence nor a conflict is a result.
public export
resolved : List (Receipt name) -> (Execution, Revision, Admission)
resolved [r] = (credited (execution r) (items r) (control r), revision r, admission r)
resolved _ = (NeverStarted, RevisionUnknown, AdmissionUnverified)

public export
observe : Entry name -> List (Receipt name) -> Observation
observe e rs = MkObservation (obligation e) (applicability e)
                 (fst (resolved rs)) (fst (snd (resolved rs))) (snd (snd (resolved rs)))

public export
observations : DecEq name => List (Entry name) -> List (Receipt name) -> List Observation
observations [] rs = []
observations (e :: es) rs = observe e (matching (entryName e) rs) :: observations es rs

public export
judge : DecEq name => (registry : List (Entry name)) -> List (Receipt name) -> Verdict
judge registry rs = decide (observations registry rs)

-- What a pass means ----------------------------------------------------------

observedMember : DecEq name => (reg : List (Entry name)) -> (rs : List (Receipt name)) ->
                 Elem e reg -> Elem (observe e (matching (entryName e) rs)) (observations reg rs)
observedMember (e :: es) rs Here = Here
observedMember (d :: es) rs (There later) = There (observedMember es rs later)

||| Every declared check is acceptable to the kernel, whatever the registry size.
export
passedEntryAcceptable : DecEq name => (reg : List (Entry name)) -> (rs : List (Receipt name)) ->
                        judge reg rs = Passed -> Elem e reg ->
                        So (acceptable (observe e (matching (entryName e) rs)))
passedEntryAcceptable reg rs passed member =
  passedMemberAcceptable (observations reg rs) passed (observedMember reg rs member)

unresolvedUnacceptable : (ob : Obligation) ->
  acceptable (MkObservation ob Applies NeverStarted RevisionUnknown AdmissionUnverified) = False
unresolvedUnacceptable Mandatory = Refl
unresolvedUnacceptable Conditional = Refl
unresolvedUnacceptable Advisory = Refl

soFalse : (b : Bool) -> b = False -> So b -> Void
soFalse True prf _ = absurd prf
soFalse False _ yes = absurd yes

||| A declared, applicable check with no receipt blocks, even an advisory one.
export
missingReceiptCannotPass : DecEq name =>
  (reg : List (Entry name)) -> (rs : List (Receipt name)) -> (n : name) -> (ob : Obligation) ->
  Elem (MkEntry n ob Applies) reg -> matching n rs = [] -> Not (judge reg rs = Passed)
missingReceiptCannotPass reg rs n ob member none passed =
  soFalse _ (unresolvedUnacceptable ob)
    (rewrite sym (cong (observe (MkEntry n ob Applies)) none) in
       passedEntryAcceptable reg rs passed member)

||| Two receipts for one check block: neither is chosen over the other.
export
conflictingReceiptsCannotPass : DecEq name => {a, b : Receipt name} -> {more : List (Receipt name)} ->
  (reg : List (Entry name)) -> (rs : List (Receipt name)) -> (n : name) -> (ob : Obligation) ->
  Elem (MkEntry n ob Applies) reg -> matching n rs = (a :: b :: more) ->
  Not (judge reg rs = Passed)
conflictingReceiptsCannotPass reg rs n ob member two passed =
  soFalse _ (unresolvedUnacceptable ob)
    (rewrite sym (cong (observe (MkEntry n ob Applies)) two) in
       passedEntryAcceptable reg rs passed member)

||| Success over zero items is not credited, whatever the control said.
export
zeroItemsNotCredited : (c : Control) -> credited CompletedSuccess 0 c = NeverStarted
zeroItemsNotCredited WentRed = Refl
zeroItemsNotCredited StayedGreen = Refl
zeroItemsNotCredited NotExercised = Refl

||| Success is not credited to a check whose planted fault passed.
export
staleControlNotCredited : (n : Nat) -> credited CompletedSuccess n StayedGreen = NeverStarted
staleControlNotCredited 0 = Refl
staleControlNotCredited (S k) = Refl

||| Success is not credited to a check that was never shown a fault.
export
unexercisedNotCredited : (n : Nat) -> credited CompletedSuccess n NotExercised = NeverStarted
unexercisedNotCredited 0 = Refl
unexercisedNotCredited (S k) = Refl

-- Losing a receipt -----------------------------------------------------------

matchingAppend : DecEq name => (n : name) -> (xs, ys : List (Receipt name)) ->
                 matching n (xs ++ ys) = matching n xs ++ matching n ys
matchingAppend n [] ys = Refl
matchingAppend n (x :: xs) ys with (decEq n (receiptName x))
  _ | Yes _ = cong (x ::) (matchingAppend n xs ys)
  _ | No _  = matchingAppend n xs ys

matchingSkip : DecEq name => (n : name) -> (r : Receipt name) -> (ys : List (Receipt name)) ->
               Not (n = receiptName r) -> matching n (r :: ys) = matching n ys
matchingSkip n r ys no with (decEq n (receiptName r))
  _ | Yes yes = absurd (no yes)
  _ | No _    = Refl

matchingOther : DecEq name => (n : name) -> (xs : List (Receipt name)) -> (r : Receipt name) ->
                (ys : List (Receipt name)) -> Not (n = receiptName r) ->
                matching n (xs ++ r :: ys) = matching n (xs ++ ys)
matchingOther n xs r ys no =
  rewrite matchingAppend n xs (r :: ys) in
  rewrite matchingSkip n r ys no in
  sym (matchingAppend n xs ys)

||| Receipts never change what is required: only the registry does.
requiredByEntry : (e : Entry name) -> (as, bs : List (Receipt name)) ->
                  isRequired (observe e as) = isRequired (observe e bs)
requiredByEntry (MkEntry _ Mandatory Applies) as bs = Refl
requiredByEntry (MkEntry _ Mandatory ExemptValidated) as bs = Refl
requiredByEntry (MkEntry _ Mandatory Undetermined) as bs = Refl
requiredByEntry (MkEntry _ Conditional Applies) as bs = Refl
requiredByEntry (MkEntry _ Conditional ExemptValidated) as bs = Refl
requiredByEntry (MkEntry _ Conditional Undetermined) as bs = Refl
requiredByEntry (MkEntry _ Advisory Applies) as bs = Refl
requiredByEntry (MkEntry _ Advisory ExemptValidated) as bs = Refl
requiredByEntry (MkEntry _ Advisory Undetermined) as bs = Refl

||| An entry that is acceptable with no receipt at all is an exemption, so it is
||| acceptable with any receipts.
silentThenAlways : (e : Entry name) -> (rs : List (Receipt name)) ->
                   acceptable (observe e []) = True -> acceptable (observe e rs) = True
silentThenAlways (MkEntry _ Mandatory ExemptValidated) rs _ = Refl
silentThenAlways (MkEntry _ Conditional ExemptValidated) rs _ = Refl
silentThenAlways (MkEntry _ Advisory ExemptValidated) rs _ = Refl
silentThenAlways (MkEntry _ Mandatory Applies) rs prf = absurd prf
silentThenAlways (MkEntry _ Conditional Applies) rs prf = absurd prf
silentThenAlways (MkEntry _ Advisory Applies) rs prf = absurd prf
silentThenAlways (MkEntry _ Mandatory Undetermined) rs prf = absurd prf
silentThenAlways (MkEntry _ Conditional Undetermined) rs prf = absurd prf
silentThenAlways (MkEntry _ Advisory Undetermined) rs prf = absurd prf

restoreOne : DecEq name => (e : Entry name) ->
             (xs : List (Receipt name)) -> (r : Receipt name) -> (ys : List (Receipt name)) ->
             matching (receiptName r) (xs ++ ys) = [] ->
             acceptable (observe e (matching (entryName e) (xs ++ ys))) = True ->
             acceptable (observe e (matching (entryName e) (xs ++ r :: ys))) = True
restoreOne e xs r ys only prf with (decEq (entryName e) (receiptName r))
  _ | Yes same =
        let none = trans (cong (\n => matching n (xs ++ ys)) same) only
        in silentThenAlways e _ (trans (sym (cong (\m => acceptable (observe e m)) none)) prf)
  _ | No other = rewrite matchingOther (entryName e) xs r ys other in prf

andLeft : (a, b : Bool) -> (a && b) = True -> a = True
andLeft True _ _ = Refl
andLeft False _ prf = absurd prf

andRight : (a, b : Bool) -> (a && b) = True -> b = True
andRight True _ prf = prf
andRight False _ prf = absurd prf

andBoth : {a, b : Bool} -> a = True -> b = True -> (a && b) = True
andBoth Refl Refl = Refl

restoreAll : DecEq name => (es : List (Entry name)) ->
             (xs : List (Receipt name)) -> (r : Receipt name) -> (ys : List (Receipt name)) ->
             matching (receiptName r) (xs ++ ys) = [] ->
             allAcceptable (observations es (xs ++ ys)) = True ->
             allAcceptable (observations es (xs ++ r :: ys)) = True
restoreAll [] xs r ys only prf = Refl
restoreAll (e :: es) xs r ys only prf =
  andBoth (restoreOne e xs r ys only (andLeft _ _ prf))
          (restoreAll es xs r ys only
             (andRight (acceptable (observe e (matching (entryName e) (xs ++ ys)))) _ prf))

requirementsFixed : DecEq name => (es : List (Entry name)) -> (as, bs : List (Receipt name)) ->
                    hasRequired (observations es as) = hasRequired (observations es bs)
requirementsFixed [] as bs = Refl
requirementsFixed (e :: es) as bs =
  rewrite requiredByEntry e (matching (entryName e) as) (matching (entryName e) bs) in
  rewrite requirementsFixed es as bs in Refl

guardTrue : (b : Bool) -> (if b then Passed else Blocked) = Passed -> b = True
guardTrue True _ = Refl
guardTrue False Refl impossible

guardPasses : {b : Bool} -> b = True -> (if b then Passed else Blocked) = Passed
guardPasses Refl = Refl

||| If r is the only receipt for its check, a verdict that passes without r also
||| passes with r. So losing it can never turn Blocked into Passed.
|||
||| "Only" is needed. With a red and a green receipt for one check, losing the
||| red one passes (`retryLoss`), so each attempt needs its own registry entry.
export
losingAReceiptCannotUpgrade : DecEq name => (reg : List (Entry name)) ->
  (xs : List (Receipt name)) -> (r : Receipt name) -> (ys : List (Receipt name)) ->
  matching (receiptName r) (xs ++ ys) = [] ->
  judge reg (xs ++ ys) = Passed -> judge reg (xs ++ r :: ys) = Passed
losingAReceiptCannotUpgrade reg xs r ys only passed =
  let both = guardTrue (hasRequired (observations reg (xs ++ ys)) &&
                        allAcceptable (observations reg (xs ++ ys))) passed
  in guardPasses
       (andBoth
          (trans (requirementsFixed reg (xs ++ r :: ys) (xs ++ ys)) (andLeft _ _ both))
          (restoreAll reg xs r ys only
             (andRight (hasRequired (observations reg (xs ++ ys))) _ both)))

-- Worked cases ---------------------------------------------------------------

green : Nat -> Receipt Nat
green n = MkReceipt n CompletedSuccess 3 WentRed CurrentRevision AdmissionVerified

red : Nat -> Receipt Nat
red n = MkReceipt n CompletedFailure 3 WentRed CurrentRevision AdmissionVerified

two : List (Entry Nat)
two = [MkEntry 0 Mandatory Applies, MkEntry 1 Mandatory Applies]

||| Paired positive: the judge is not simply always Blocked, and order is free.
export
allReportedPasses : judge Registry.two [green 1, green 0] = Passed
allReportedPasses = Refl

export
droppedCheckBlocks : judge Registry.two [green 0] = Blocked
droppedCheckBlocks = Refl

||| The case this module exists for: `decide` alone passes once the failing
||| observation is lost.
export
decideAloneMissesLoss :
  ( decide [ MkObservation Mandatory Applies CompletedSuccess CurrentRevision AdmissionVerified
           , MkObservation Mandatory Applies CompletedFailure CurrentRevision AdmissionVerified ] = Blocked
  , decide [ MkObservation Mandatory Applies CompletedSuccess CurrentRevision AdmissionVerified ] = Passed )
decideAloneMissesLoss = (Refl, Refl)

||| The hole that remains when retries share a name.
export
retryLoss : ( judge [MkEntry 0 Mandatory Applies] [green 0, red 0] = Blocked
            , judge [MkEntry 0 Mandatory Applies] [green 0] = Passed )
retryLoss = (Refl, Refl)
