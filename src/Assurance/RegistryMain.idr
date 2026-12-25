-- SPDX-License-Identifier: MPL-2.0
||| registry-judge REGISTRY NEEDS_JSON SUBJECT_SHA
|||
||| Exit 0 PASSED: every declared check counts. 1 BLOCKED: at least one does not,
||| or a job reported that is not declared. 2 UNKNOWN: unreadable or malformed
||| input, which is never read as an empty and so passing set.
module Assurance.RegistryMain

import Assurance.GitHub
import Assurance.Needs
import Assurance.Registry
import Assurance.Verdict
import Data.List
import Decidable.Equality
import Language.JSON
import System
import System.File

%default total

covering
unknown : String -> IO ()
unknown why = do
  putStrLn ("UNKNOWN: " ++ why)
  exitWith (ExitFailure 2)

line : List (Receipt String) -> Entry String -> String
line rs e =
  let mine = matching (entryName e) rs
      mark = if acceptable (observe e mine) then "ok    " else "BLOCK "
   in mark ++ entryName e ++ ": " ++ explain mine

covering
run : String -> String -> String -> IO ()
run registryPath needsPath subject = do
  Right rawRegistry <- readFile registryPath | Left _ => unknown "registry unreadable"
  Right rawNeeds <- readFile needsPath | Left _ => unknown "needs unreadable"
  let True = plainSubject subject | False => unknown "subject is not a full commit id"
  let Just es = registry rawRegistry | Nothing => unknown "registry is empty, malformed or repeats a name"
  let Just value = strictJSON rawNeeds | Nothing => unknown "needs is not strict JSON"
  let Just rs = receipts subject value | Nothing => unknown "needs is not a needs context"
  traverse_ (putStrLn . line rs) es
  let extra = undeclared es rs
  traverse_ (\n => putStrLn ("BLOCK " ++ n ++ ": reported but not declared in the registry")) extra
  case (judge es rs, extra) of
    (Passed, []) => putStrLn ("PASSED: " ++ show (length es) ++ " of " ++ show (length es) ++ " declared checks count")
    _ => do
      let good = length (filter (\e => acceptable (observe e (matching (entryName e) rs))) es)
      putStrLn ("BLOCKED: " ++ show good ++ " of " ++ show (length es) ++ " declared checks count")
      exitWith (ExitFailure 1)

covering
main : IO ()
main = do
  args <- getArgs
  case args of
    [_, r, n, s] => run r n s
    _ => unknown "usage: registry-judge REGISTRY NEEDS_JSON SUBJECT_SHA"
