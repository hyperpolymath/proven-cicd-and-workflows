-- SPDX-License-Identifier: MPL-2.0
||| What a verdict means, for every list of observations.
|||
||| Assurance.Verdict proves that particular bad observations block when they
||| come first. These theorems cover any observation, in any position, and say
||| exactly when the answer is Passed.
module Assurance.VerdictLaws

import Assurance.Verdict
import Data.List
import Data.List.Elem
import Data.So

%default total

------------------------------------------------------------------------
-- Booleans

andBoth : (a, b : Bool) -> So a -> So b -> (a && Delay b) = True
andBoth True True Oh Oh = Refl

orCommutes : (a, b : Bool) -> (a || Delay b) = (b || Delay a)
orCommutes True True = Refl
orCommutes True False = Refl
orCommutes False True = Refl
orCommutes False False = Refl

andCommutes : (a, b : Bool) -> (a && Delay b) = (b && Delay a)
andCommutes True True = Refl
andCommutes True False = Refl
andCommutes False True = Refl
andCommutes False False = Refl

orAssociates : (a, b, c : Bool) -> (a || Delay (b || Delay c)) = ((a || Delay b) || Delay c)
orAssociates True b c = Refl
orAssociates False b c = Refl

andAssociates : (a, b, c : Bool) -> (a && Delay (b && Delay c)) = ((a && Delay b) && Delay c)
andAssociates True b c = Refl
andAssociates False b c = Refl

------------------------------------------------------------------------
-- A pass always rests on a genuine success

||| An applicable mandatory or conditional check that ran, succeeded, on this
||| revision, with verified admission.
public export
data GenuineSuccess : Observation -> Type where
  MandatorySuccess :
    GenuineSuccess (MkObservation Mandatory Applies CompletedSuccess CurrentRevision AdmissionVerified)
  ConditionalSuccess :
    GenuineSuccess (MkObservation Conditional Applies CompletedSuccess CurrentRevision AdmissionVerified)

||| There is no other way for a required observation to be acceptable.
export
requiredAndAcceptable : (x : Observation) -> So (isRequired x) -> So (acceptable x) -> GenuineSuccess x
requiredAndAcceptable (MkObservation Mandatory Applies CompletedSuccess CurrentRevision AdmissionVerified) _ _ = MandatorySuccess
requiredAndAcceptable (MkObservation Conditional Applies CompletedSuccess CurrentRevision AdmissionVerified) _ _ = ConditionalSuccess

findRequired : (xs : List Observation) -> So (hasRequired xs) -> So (allAcceptable xs) ->
               (x : Observation ** (Elem x xs, GenuineSuccess x))
findRequired (x :: xs) required accepted with (isRequired x) proof isIt
  _ | True = (x ** (Here, requiredAndAcceptable x (rewrite isIt in Oh) (fst (soAnd accepted))))
  _ | False =
        let (y ** (later, genuine)) = findRequired xs required (snd (soAnd {a = acceptable x} accepted))
         in (y ** (There later, genuine))

||| Whatever the list, a pass contains a required check that really succeeded.
||| Advisory results, exemptions and an empty list can never pass on their own.
export
passedHasGenuineSuccess : (xs : List Observation) -> decide xs = Passed ->
                          (x : Observation ** (Elem x xs, GenuineSuccess x))
passedHasGenuineSuccess xs passed =
  let (required, accepted) = passedPremises xs passed in findRequired xs required accepted

||| Every required check in a passing list really succeeded.
export
passedRequiredSucceeded : (x : Observation) -> (xs : List Observation) -> decide xs = Passed ->
                          Elem x xs -> So (isRequired x) -> GenuineSuccess x
passedRequiredSucceeded x xs passed member required =
  requiredAndAcceptable x required (passedMemberAcceptable xs passed member)

------------------------------------------------------------------------
-- One bad observation blocks, wherever it is

notBoth : (b : Bool) -> b = False -> So b -> Void
notBoth False Refl Oh impossible

||| An unacceptable observation anywhere in the list blocks the whole verdict.
export
unacceptableAnywhereBlocks : {x : Observation} -> (xs : List Observation) -> Elem x xs -> acceptable x = False ->
                             decide xs = Blocked
unacceptableAnywhereBlocks xs member bad with (decide xs) proof verdict
  _ | Blocked = Refl
  _ | Passed = void (notBoth (acceptable x) bad (passedMemberAcceptable xs verdict member))

------------------------------------------------------------------------
-- Exactly when it passes

||| The converse of passedPremises: the two premises are also enough.
export
premisesPass : (xs : List Observation) -> So (hasRequired xs) -> So (allAcceptable xs) ->
               decide xs = Passed
premisesPass xs required accepted =
  rewrite andBoth (hasRequired xs) (allAcceptable xs) required accepted in Refl

||| Adding an acceptable observation to a passing list keeps it passing.
export
acceptableKeepsPass : (x : Observation) -> (xs : List Observation) -> So (acceptable x) ->
                      decide xs = Passed -> decide (x :: xs) = Passed
acceptableKeepsPass x xs ok passed =
  let (required, accepted) = passedPremises xs passed in
  premisesPass (x :: xs) (eitherWay (isRequired x) (hasRequired xs) required)
               (eqToSo (andBoth (acceptable x) (allAcceptable xs) ok accepted))
  where
    eitherWay : (a, b : Bool) -> So b -> So (a || Delay b)
    eitherWay True _ _ = Oh
    eitherWay False _ yes = yes

------------------------------------------------------------------------
-- Order does not matter

hasRequiredAppend : (xs, ys : List Observation) ->
                    hasRequired (xs ++ ys) = (hasRequired xs || Delay (hasRequired ys))
hasRequiredAppend [] ys = Refl
hasRequiredAppend (x :: xs) ys =
  rewrite hasRequiredAppend xs ys in orAssociates (isRequired x) (hasRequired xs) (hasRequired ys)

allAcceptableAppend : (xs, ys : List Observation) ->
                      allAcceptable (xs ++ ys) = (allAcceptable xs && Delay (allAcceptable ys))
allAcceptableAppend [] ys = Refl
allAcceptableAppend (x :: xs) ys =
  rewrite allAcceptableAppend xs ys in andAssociates (acceptable x) (allAcceptable xs) (allAcceptable ys)

||| Swapping two parts of the list does not change the verdict, so the order in
||| which checks report cannot matter.
export
orderDoesNotMatter : (xs, ys : List Observation) -> decide (xs ++ ys) = decide (ys ++ xs)
orderDoesNotMatter xs ys = cong2 answer required accepted
  where
    answer : Bool -> Bool -> Verdict
    answer r a = if r && a then Passed else Blocked

    required : hasRequired (xs ++ ys) = hasRequired (ys ++ xs)
    required = trans (hasRequiredAppend xs ys)
                 (trans (orCommutes (hasRequired xs) (hasRequired ys)) (sym (hasRequiredAppend ys xs)))

    accepted : allAcceptable (xs ++ ys) = allAcceptable (ys ++ xs)
    accepted = trans (allAcceptableAppend xs ys)
                 (trans (andCommutes (allAcceptable xs) (allAcceptable ys)) (sym (allAcceptableAppend ys xs)))
