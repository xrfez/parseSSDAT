## Guard test for the test tasks of config.nims, run on a copy beside a copy of
## tests/tester.nim and throwaway test files: `nim test` passes names and options on, a value
## with a space too, exits 1 when a file fails and 2 for an unknown name, and does not link an
## unchanged tester again; the tester and its compiler cache lie in the checkout's bin/, under
## names no other build uses; `nim testRelease` runs the named file as release and as danger,
## each from a program and a cache folder of its own, with the caller's --flags added to the
## task's. The tester itself is guarded by ttester.nim.
##
## Seen to fail: with one cache folder for all flags; with the --check-args question taken out
## of config.nims, or its answer ignored; without -d:nimBetterRun there; with a second --flags
## replacing the first; with the tester built as bin/tester; without --nimcache there.

import std/[os, osproc, strutils, times]

proc main() =
  let fx = getTempDir() / "parseSSDAT-ttasks-" & $getCurrentProcessId()
  let tests = fx / "tests"
  let spaced = fx / "dir with space"
  let state = fx / "state"
  removeDir(fx)
  for d in [tests, spaced, state]:
    createDir(d)
  let here = currentSourcePath().parentDir
  copyFile(here / "tester.nim", tests / "tester.nim")
  copyFile(here.parentDir / "config.nims", fx / "config.nims")
  writeFile(spaced / "spacemod.nim", "proc spaced*(): int = 7\n")
  writeFile(
    tests / "tquoted.nim",
    """
import std/[os, strutils]
import spacemod
doAssert spaced() == 7
let flags = parseCmdLine(getEnv("NIM_TEST_FLAGS"))
doAssert flags.len == 1 and flags[0].endsWith("dir with space"), $flags
""",
  )
  # It fails when it runs.
  writeFile(tests / "t124.nim", "quit 124\n")
  putEnv("FX_STATE", state)
  putEnv("XDG_CACHE_HOME", fx / "cache")
  let pathFlag = quoteShell("--flags:--path:\"" & spaced & "\"")
  proc task(args: string): (string, int) =
    # Only the copied config.nims counts, wherever the temporary directory lies.
    execCmdEx(quoteShell(getCurrentCompilerExe()) & " --skipParentCfg " & args,
      workingDir = fx)

  try:
    # Through the task: the name, the option and a value with a space reach the tester.
    let (viaTask, viaTaskCode) = task("test tquoted --once " & pathFlag)
    doAssert viaTaskCode == 0 and "1 of 1 passed" in viaTask, viaTask
    let linked = getLastModificationTime(fx / "bin" / "tester-task".addFileExt(ExeExt))
    doAssert dirExists(fx / "bin" / "tester-task-cache"),
      "the tester's compiler cache is not in the checkout"
    let (failing, failingCode) = task("test t124 --once")
    doAssert failingCode == 1 and "FAIL   t124 (exit 124," in failing,
      "exit " & $failingCode & ":\n" & failing
    let (unknown, unknownCode) = task("test nosuchtest")
    doAssert unknownCode == 2 and "tester: no test named nosuchtest" in unknown,
      "exit " & $unknownCode & ":\n" & unknown
    doAssert getLastModificationTime(fx / "bin" / "tester-task".addFileExt(ExeExt)) == linked,
      "`nim test` linked an unchanged tester again: another run may be using it"
    # Release and danger: the named file only, each time from a program of its own, and with
    # the caller's --flags beside the task's.
    writeFile(
      tests / "tmode.nim",
      """
import std/os
let f = open(getEnv("FX_STATE") / "modes", fmAppend)
f.writeLine (if defined(danger): "danger " else: "release "), getAppFilename()
f.close
doAssert defined(release) or defined(danger)
doAssert defined(extra)
""",
    )
    let (both, bothCode) = task("testRelease tmode --flags:-d:extra")
    doAssert bothCode == 0 and both.count("1 of 1 passed") == 2, both
    let modes = readFile(state / "modes").strip.splitLines
    doAssert modes.len == 2, $modes
    doAssert modes[0].startsWith("release ") and modes[1].startsWith("danger "), $modes
    doAssert modes[0].split(' ', 1)[1] != modes[1].split(' ', 1)[1],
      "release and danger share a program: " & $modes
    # The names differ anyway, by the tester's process id: the folders must too.
    doAssert modes[0].split(' ', 1)[1].parentDir != modes[1].split(' ', 1)[1].parentDir,
      "release and danger share a cache folder: " & $modes
  finally:
    delEnv("FX_STATE")
    delEnv("XDG_CACHE_HOME")
    removeDir(fx)

main()
