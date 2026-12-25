## Guard test for tests/tester.nim, run on a copy beside throwaway test files: a quoted
## --flags value with a space stays one compiler argument; a file that fails and then passes
## keeps the failing run's output; every compile and every run gets its own temporary
## directory, between files, retries and testers, and the tester removes them; only a file the
## tester killed is reported as timed out (one that exits 124 itself is not), and it is killed,
## not waited for; bad options and a -r in --flags are argument errors; the line
## "All test files completed." ends a run of every file that passed, and no other; runs with
## different --flags do not share programs. A copy of config.nims beside it shows that
## `nim test` and `nim testRelease` pass names and options on, and that `nim test` exits 2
## for an unknown name and does not link an unchanged tester again under a running one.
##
## Seen to fail: with the last line printed for a named run, or with failures, or by
## --compile-only; with one cache folder for all flags; with NIM_TEST_FLAGS set to the flags
## as typed; with --check-args running the tests; with the --check-args question taken out of
## config.nims, or its answer ignored; without -d:nimBetterRun there; with a second --flags
## replacing the first.

import std/[algorithm, os, osproc, sequtils, strutils, times]

proc main() =
  let fx = getTempDir() / "parseSSDAT-ttester-" & $getCurrentProcessId()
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
  # Records the temporary directory its compile saw (TMPDIR, read at compile time).
  const compiled = """
const compileTmp = getEnv("TMPDIR")
block:
  let f = open(getEnv("FX_STATE") / "cdirs", fmAppend)
  f.writeLine compileTmp
  f.close
"""
  # Each records its temporary directory; it must be empty, and is left with a file in it.
  for n in ["ta", "tb"]:
    writeFile(
      tests / n & ".nim",
      """
import std/[os, sequtils]
""" & compiled & """
let t = getTempDir()
doAssert toSeq(walkDir(t)).len == 0, "temporary directory not empty: " & t
writeFile(t / "probe", "x")
let f = open(getEnv("FX_STATE") / "dirs", fmAppend)
f.writeLine t
f.close
""",
    )
  writeFile(
    tests / "tflaky.nim",
    """
import std/os
""" & compiled & """
let mark = getEnv("FX_STATE") / "flaky.mark"
if not fileExists(mark):
  writeFile(mark, "")
  echo "FIRST-RUN-DIAGNOSTIC"
  quit 1
echo "second run ok"
""",
  )
  putEnv("FX_STATE", state)
  putEnv("XDG_CACHE_HOME", fx / "cache")
  let pathFlag = quoteShell("--flags:--path:\"" & spaced & "\"")
  let testerExe = tests / "tester".addFileExt(ExeExt)
  proc tester(args: string): (string, int) =
    # The built tester itself, so its own exit code is seen (`nim c -r` turns 2 into 1).
    execCmdEx(quoteShell(testerExe) & " " & args)
  proc task(args: string): (string, int) =
    # Only the copied config.nims counts, wherever the temporary directory lies.
    execCmdEx(quoteShell(getCurrentCompilerExe()) & " --skipParentCfg " & args,
      workingDir = fx)
  proc completed(output: string): bool =
    "All test files completed." in output

  try:
    let (buildLog, buildCode) = execCmdEx(
      quoteShell(getCurrentCompilerExe()) & " c --hints:off --warnings:off -o:" &
        quoteShell(testerExe) & " " & quoteShell(tests / "tester.nim")
    )
    doAssert buildCode == 0, "the tester does not compile:\n" & buildLog
    let (out1, code1) = tester(pathFlag)
    doAssert code1 == 0, "first tester run failed:\n" & out1
    doAssert "PASS   tquoted" in out1, out1
    doAssert "FLAKY  tflaky" in out1, out1
    doAssert " passed, 0 FAILED, 1 flaky (" in out1.strip.splitLines[^2], out1
    doAssert out1.strip.splitLines[^1] == "All test files completed.", out1
    doAssert "FIRST-RUN-DIAGNOSTIC" in out1,
      "the failing run's output is not shown:\n" & out1
    let caches = toSeq(walkDirs(fx / "cache" / "nim" / "parseSSDAT-tests*"))
    doAssert caches.len == 1, $caches
    let cache = caches[0]
    doAssert "FIRST-RUN-DIAGNOSTIC" in readFile(cache / "tflaky.fail.log")
    doAssert "second run ok" in readFile(cache / "tflaky.log")
    let (out2, code2) =
      tester("ta tflaky " & pathFlag) # tflaky passes now: its old failure log goes
    doAssert code2 == 0, "second tester run failed:\n" & out2
    doAssert not completed(out2), "a run of named files claims to be complete:\n" & out2
    doAssert not fileExists(cache / "tflaky.fail.log"), "a stale failure log was kept"
    let dirs = readFile(state / "dirs").strip.splitLines
    doAssert dirs.len == 3, $dirs # ta and tb, then ta again
    doAssert dirs.deduplicate.len == 3,
      "a temporary directory was shared: " & $dirs.sorted
    # Compiles: ta, tb, tflaky and its retry, then ta and tflaky again.
    let cdirs = readFile(state / "cdirs").strip.splitLines
    doAssert cdirs.len == 6, $cdirs
    doAssert (cdirs & dirs).deduplicate.len == 9,
      "a compile's temporary directory was shared: " & $cdirs.sorted
    for d in cdirs & dirs:
      doAssert d.len > 0 and not dirExists(d), "temporary directory left behind: " & d
    for n in ["ta", "tb", "tflaky"]: # done with; the runs below take every file
      removeFile(tests / n & ".nim")
    # Written only now, so the runs above do not pick it up. It fails when it runs, so exit 0
    # shows that it did not.
    writeFile(tests / "t124.nim", "quit 124\n")
    let (built, builtCode) = tester("--compile-only " & pathFlag)
    doAssert builtCode == 0 and "2 of 2 compiled, 0 FAILED" in built, built
    doAssert not completed(built), "--compile-only claims a complete run:\n" & built
    let (checked, checkedCode) = tester("t124 --once --check-args")
    doAssert checkedCode == 0, "exit " & $checkedCode & ":\n" & checked
    # Through the task: the name, the option and a value with a space reach the tester.
    let (viaTask, viaTaskCode) = task("test tquoted --once " & pathFlag)
    doAssert viaTaskCode == 0 and "1 of 1 passed" in viaTask, viaTask
    let linked = getLastModificationTime(fx / "bin" / "tester".addFileExt(ExeExt))
    # tslow leaves a marker if it ever wakes: a tester that waits for it instead of killing it
    # (or whose kill fails) is caught, at once or a few seconds later.
    writeFile(
      tests / "tslow.nim",
      "import std/os\nsleep 6_000\n" &
        "writeFile(getEnv(\"FX_STATE\") / \"woke\", \"\")\n",
    )
    let (out3, code3) = tester("--once --timeout:2 " & pathFlag)
    doAssert code3 == 1, out3
    doAssert not completed(out3), "a failed run claims to be complete:\n" & out3
    doAssert "FAIL   t124 (exit 124," in out3,
      "an exit 124 reported as a timeout:\n" & out3
    doAssert "FAIL   tslow (timed out after 2s," in out3, out3
    doAssert not fileExists(state / "woke"), "the hung file ran to its end:\n" & out3
    sleep 5_000
    doAssert not fileExists(state / "woke"), "the hung file was left running"
    # Argument errors: exit 2 with the option named, nothing compiled or run.
    for (args, says) in [
      ("t124 --compile-only --flags:-r", "must not contain -r"),
      ("t124 --jobs:many", "--jobs needs a whole number"),
      ("t124 --timeout:", "--timeout needs a whole number"),
    ]:
      let (o, code) = tester(args)
      doAssert code == 2 and says in o, args & " (exit " & $code & "):\n" & o
      doAssert "tester: " in o and "Traceback" notin o, args & ":\n" & o
    let (failing, failingCode) = task("test t124 --once")
    doAssert failingCode == 1 and "FAIL   t124 (exit 124," in failing,
      "exit " & $failingCode & ":\n" & failing
    let (unknown, unknownCode) = task("test nosuchtest")
    doAssert unknownCode == 2 and "tester: no test named nosuchtest" in unknown,
      "exit " & $unknownCode & ":\n" & unknown
    doAssert getLastModificationTime(fx / "bin" / "tester".addFileExt(ExeExt)) == linked,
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
  finally:
    delEnv("FX_STATE")
    delEnv("XDG_CACHE_HOME")
    removeDir(fx)

main()
