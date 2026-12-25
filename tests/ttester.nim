## Guard test for tests/tester.nim, run on a copy beside throwaway test files: a quoted
## --flags value with a space stays one compiler argument; a file that fails and then passes
## keeps the failing run's output; every compile and every run gets its own temporary
## directory, between files, retries and testers, and the tester removes them; only a file the
## tester killed is reported as timed out (one that exits 124 itself is not), and it is killed,
## not waited for; bad options and a -r in --flags are argument errors; the line
## "All test files completed." ends a run of every file that passed, and no other; two checkouts
## with one XDG_CACHE_HOME, tested at the same time, each run their own programs; a program is
## named for its tester and removed with it. What the tasks of config.nims add is in ttasks.nim.
##
## Seen to fail: with the last line printed for a named run, or with failures, or by
## --compile-only; with NIM_TEST_FLAGS set to the flags as typed; with --check-args running
## the tests; with the checkout's path taken out of the cache folder's hash; with the process id
## taken out of a program's name; with the programs not removed.

import std/[algorithm, os, osproc, sequtils, streams, strutils]

proc startBuild(checkout: string): Process =
  ## Starts building the tester of `checkout`, with a compiler cache of its own.
  startProcess(
    getCurrentCompilerExe(),
    args = [
      "c",
      "--hints:off",
      "--warnings:off",
      "--nimcache:" & checkout / "nimcache",
      "-o:" & checkout / "tests" / "tester".addFileExt(ExeExt),
      checkout / "tests" / "tester.nim",
    ],
    options = {poStdErrToStdOut},
  )

proc finish(p: Process): (string, int) =
  ## Everything `p` printed and its exit code.
  let output = p.outputStream.readAll
  result = (output, p.waitForExit)
  p.close

proc checkTwoCheckouts(one, two, state: string) =
  ## A file of one name fails in checkout `one` and passes in `two`; both testers run at the same
  ## time and share XDG_CACHE_HOME.
  const recorded = """
import std/os
writeFile(getEnv("FX_STATE") / "same-$1", getAppFilename())
quit $1
"""
  writeFile(one / "tests" / "tsame.nim", recorded % "1")
  writeFile(two / "tests" / "tsame.nim", recorded % "0")
  var running: seq[Process]
  for checkout in [one, two]:
    running.add startProcess(
      checkout / "tests" / "tester".addFileExt(ExeExt),
      args = ["tsame", "--once"],
      options = {poStdErrToStdOut},
    )
  let (failing, failingCode) = finish(running[0])
  let (passing, passingCode) = finish(running[1])
  doAssert failingCode == 1 and "FAIL   tsame (exit 1," in failing,
    "exit " & $failingCode & " in the checkout whose file fails:\n" & failing
  doAssert passingCode == 0 and "PASS   tsame" in passing,
    "exit " & $passingCode & " in the checkout whose file passes:\n" & passing
  let programs = [readFile(state / "same-1"), readFile(state / "same-0")]
  doAssert programs[0].parentDir != programs[1].parentDir,
    "two checkouts share a cache folder: " & $programs
  removeFile(one / "tests" / "tsame.nim") # the runs after this take every file

proc main() =
  let fx = getTempDir() / "parseSSDAT-ttester-" & $getCurrentProcessId()
  let tests = fx / "tests"
  let spaced = fx / "dir with space"
  let state = fx / "state"
  let other = fx / "other" # a second checkout
  removeDir(fx)
  for d in [tests, spaced, state, other / "tests"]:
    createDir(d)
  let here = currentSourcePath().parentDir
  for checkout in [fx, other]:
    copyFile(here / "tester.nim", checkout / "tests" / "tester.nim")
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
  # Each records its program and its temporary directory; that must be empty, and is left with a
  # file in it.
  for n in ["ta", "tb"]:
    writeFile(
      tests / n & ".nim",
      """
import std/[os, sequtils]
""" & compiled & """
let t = getTempDir()
doAssert toSeq(walkDir(t)).len == 0, "temporary directory not empty: " & t
writeFile(t / "probe", "x")
for (name, line) in [("dirs", t), ("programs", getAppFilename())]:
  let f = open(getEnv("FX_STATE") / name, fmAppend)
  f.writeLine line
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
  proc completed(output: string): bool =
    "All test files completed." in output

  try:
    for build in [startBuild(fx), startBuild(other)]:
      let (buildLog, buildCode) = finish(build)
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
    let programs = readFile(state / "programs").strip.splitLines
    doAssert programs.len == 3, $programs # as `dirs`
    doAssert programs.deduplicate.len == 3,
      "two testers gave a program the same name: " & $programs
    for p in programs:
      doAssert not fileExists(p), "program left behind: " & p
    for n in ["ta", "tb", "tflaky"]: # done with; the runs below take every file
      removeFile(tests / n & ".nim")
    checkTwoCheckouts(fx, other, state)
    # Written only now, so the runs above do not pick it up. It fails when it runs, so exit 0
    # shows that it did not.
    writeFile(tests / "t124.nim", "quit 124\n")
    let (built, builtCode) = tester("--compile-only " & pathFlag)
    doAssert builtCode == 0 and "2 of 2 compiled, 0 FAILED" in built, built
    doAssert not completed(built), "--compile-only claims a complete run:\n" & built
    let (checked, checkedCode) = tester("t124 --once --check-args")
    doAssert checkedCode == 0, "exit " & $checkedCode & ":\n" & checked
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
  finally:
    delEnv("FX_STATE")
    delEnv("XDG_CACHE_HOME")
    removeDir(fx)

main()
