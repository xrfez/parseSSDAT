## Guard test for the test tasks of config.nims, run on a copy beside a copy of
## tests/tester.nim and throwaway test files: `nim test` passes names and options on, a value
## with a space too, exits 1 when a file fails and 2 for an unknown name or a wrong
## NIM_DEV_MIN_GB, and does not link an
## unchanged tester again; the tester and its compiler cache lie in the checkout's bin/, under
## names no other build uses; `nim testRelease` runs the named file as release and as danger,
## each from a program and a cache folder of its own, with the caller's --flags before the
## task's; so does `nim asan`; the log that a failed `nim test` names is there afterwards. The
## tester itself is guarded by ttester.nim.
##
## Seen to fail: with one cache folder for all flags; with the --check-args question taken out
## of config.nims, or its answer ignored; without -d:nimBetterRun there; with a second --flags
## replacing the first; with the tester built as bin/tester; without --nimcache there; with the
## task's --flags before the caller's, in `testRelease` and in `asan`; with old logs removed
## before --check-args leaves; with NIM_DEV_MIN_GB read when the first file starts;
## with the error of the last removal not caught, which hid the check that failed.

import std/[os, osproc, sequtils, strutils, times]

proc checkAsanFlags(checkout: string, task: proc(args, dir: string): (string, int)) =
  ## `nim asan` in a checkout whose tester only prints its arguments, so that no clang is needed.
  createDir(checkout / "tests")
  copyFile(
    currentSourcePath().parentDir.parentDir / "config.nims", checkout / "config.nims"
  )
  writeFile(
    checkout / "tests" / "tester.nim",
    "import std/os\nfor arg in commandLineParams(): echo \"argument \", arg\n",
  )
  let (o, code) = task("asan tquoted --flags:-d:extra", checkout)
  doAssert code == 0, o
  let given = o.splitLines.filterIt(it.startsWith("argument "))
  doAssert given.len == 3 and given[0] == "argument tquoted" and
    given[1] == "argument --flags:-d:extra" and
    given[2].startsWith("argument --flags:--cc:clang "),
    "the task's flags do not come last: " & $given
  doAssert given[2].endsWith("--passL:-fsanitize=address"), $given

proc removeAtEnd(dir: string) =
  ## Removes `dir` in the `finally` of a check. What stays is named in one line: an error raised
  ## there would take the place of the one that says what failed.
  try:
    removeDir(dir)
  except OSError as e:
    echo "LEFT   ", dir, " (", e.msg.splitLines.join(" "), ")"

proc main() =
  let fx = getTempDir() / "parseSSDAT-ttasks-" & $getCurrentProcessId()
  let tests = fx / "tests"
  let spaced = fx / "dir with space"
  let state = fx / "state"
  removeDir(fx)
  for d in [tests, spaced, state]:
    createDir(d)
  let here = currentSourcePath().parentDir
  for name in ["tester.nim", "tester.nims"]:
    copyFile(here / name, tests / name)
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
  proc task(args: string, dir = fx): (string, int) =
    # Only the copied config.nims counts, wherever the temporary directory lies.
    execCmdEx(
      quoteShell(getCurrentCompilerExe()) & " --skipParentCfg " & args, workingDir = dir
    )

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
    let log = failing.split("(exit 124, log ")[1].split(')')[0]
    doAssert fileExists(log), "the log of a failed run is gone: " & log
    let (unknown, unknownCode) = task("test nosuchtest")
    doAssert unknownCode == 2 and "tester: no test named nosuchtest" in unknown,
      "exit " & $unknownCode & ":\n" & unknown
    doAssert getLastModificationTime(fx / "bin" / "tester-task".addFileExt(ExeExt)) ==
      linked, "`nim test` linked an unchanged tester again: another run may be using it"
    # Release and danger: the named file only, each time from a program of its own, and with
    # the caller's --flags beside the task's.
    writeFile(
      tests / "tmode.nim",
      """
import std/os
let f = open(getEnv("FX_STATE") / "modes", fmAppend)
f.writeLine (if defined(danger): "danger " else: "release "), getAppFilename()
f.close
let g = open(getEnv("FX_STATE") / "flags", fmAppend)
g.writeLine getEnv("NIM_TEST_FLAGS")
g.close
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
    # The run folders differ anyway, by the tester's process id: the folders around them must too.
    let caches = modes.mapIt(it.split(' ', 1)[1].parentDir.parentDir)
    doAssert caches[0] != caches[1],
      "release and danger share a cache folder: " & $modes
    let flags = readFile(state / "flags").strip.splitLines
    doAssert flags == ["-d:extra -d:release", "-d:extra -d:danger"],
      "the task's flags do not come last: " & $flags
    checkAsanFlags(fx / "asan", task)
    putEnv("NIM_DEV_MIN_GB", "many")
    let (wrong, wrongCode) = task("test tquoted")
    doAssert wrongCode == 2 and "NIM_DEV_MIN_GB needs a whole number" in wrong,
      "exit " & $wrongCode & ":\n" & wrong
  finally:
    delEnv("NIM_DEV_MIN_GB")
    delEnv("FX_STATE")
    delEnv("XDG_CACHE_HOME")
    removeAtEnd(fx)

main()
