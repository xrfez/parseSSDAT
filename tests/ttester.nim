## Guard test for tests/tester.nim, run on a copy beside throwaway test files: a quoted
## --flags value with a space stays one compiler argument; a file that fails and then passes
## keeps the failing run's output; every compile and every run gets its own temporary
## directory, between files, retries and testers, and the tester removes them; only a file the
## tester killed is reported as timed out (one that exits 124 itself is not), and it is killed,
## not waited for; bad options, a -r in --flags and a name that is no test file are argument
## errors; a named file that an option leaves out is printed as SKIP; a temporary directory or
## a program that cannot be removed is named and costs no report; the line "All test files
## completed." ends a run of every file that passed, and no other; two checkouts with one
## XDG_CACHE_HOME, built and tested at the same time by `nim c -r tests/tester.nim`, each run
## their own tester and their own programs, also when a path has a space; two testers in one
## checkout each keep their programs and logs and give their verdict; the logs a report names
## stay until a later run starts; that run removes what a killed tester and testers that have
## ended left, and nothing of a process that lives or may not be asked about; programs are
## removed with their tester. What the tasks of config.nims add is in ttasks.nim.
##
## Seen to fail: with the last line printed for a named run, or with failures, or by
## --compile-only; with NIM_TEST_FLAGS set to the flags as typed; with --check-args running
## the tests; with the checkout's path taken out of the cache folder's hash; without
## tests/tester.nims; with the process id taken out of the run folder's name, or of a
## program's; with old run folders not removed, or removed before --check-args leaves, or while
## their tester lives, or when its process may not be asked about; with a folder whose name
## holds no process id not passed over; with the folder of an earlier tester of the same
## process id kept; with the programs not removed; with the last line printed for a run that an
## option narrowed; with a helper file taken for a test; without the SKIP line; with the error
## of a directory's or a program's removal not caught; with the hung file not killed.

import std/[algorithm, monotimes, os, osproc, sequtils, streams, strutils, times]

proc startByHand(checkout: string, args: openArray[string]): Process =
  ## Starts building and running the tester of `checkout` as one does by hand: nothing says
  ## where its compiler cache goes.
  startProcess(
    getCurrentCompilerExe(),
    args =
      @[
        "c",
        "-r",
        "--skipParentCfg", # wherever the temporary directory lies
        "--hints:off",
        "--warnings:off",
        "-o:" & checkout / "tests" / "tester".addFileExt(ExeExt),
        checkout / "tests" / "tester.nim",
      ] & @args,
    options = {poStdErrToStdOut},
  )

proc tester(checkout, args: string): (string, int) =
  ## The built tester itself, so its own exit code is seen (`nim c -r` turns 2 into 1).
  execCmdEx(quoteShell(checkout / "tests" / "tester".addFileExt(ExeExt)) & " " & args)

proc completed(output: string): bool =
  "All test files completed." in output

proc finish(p: Process): (string, int) =
  ## Everything `p` printed and its exit code.
  let output = p.outputStream.readAll
  result = (output, p.waitForExit)
  p.close

proc checkTwoCheckouts(one, two, state: string) =
  ## A file of one name fails in checkout `one` and passes in `two`; both testers are built and
  ## run at the same time and share XDG_CACHE_HOME. Leaves both built.
  const recorded = """
import std/os
writeFile(getEnv("FX_STATE") / "same-$1", getAppFilename())
quit $1
"""
  writeFile(one / "tests" / "tsame.nim", recorded % "1")
  writeFile(two / "tests" / "tsame.nim", recorded % "0")
  var running: seq[Process]
  for checkout in [one, two]:
    running.add startByHand(checkout, ["tsame", "--once"])
  let (failing, failingCode) = finish(running[0])
  let (passing, passingCode) = finish(running[1])
  doAssert failingCode == 1 and "FAIL   tsame (exit 1," in failing,
    "exit " & $failingCode & " in the checkout whose file fails:\n" & failing
  doAssert passingCode == 0 and "PASS   tsame" in passing,
    "exit " & $passingCode & " in the checkout whose file passes:\n" & passing
  let programs = [readFile(state / "same-1"), readFile(state / "same-0")]
  # The folder around the run's own, whose name differs anyway.
  doAssert programs[0].parentDir.parentDir != programs[1].parentDir.parentDir,
    "two checkouts share a cache folder: " & $programs
  for checkout in [one, two]:
    doAssert dirExists(checkout / "bin" / "tester-cache"),
      "the tester's compiler cache is not in its checkout " & checkout
  removeFile(one / "tests" / "tsame.nim") # the runs after this take every file

proc runFolders(cache: string): seq[string] =
  toSeq(walkDirs(cache / "run-*")).sorted

proc namedLogs(output: string): seq[string] =
  ## The log files that the report in `output` names.
  for line in output.splitLines:
    if ", log " in line:
      result.add line.split(", log ")[1].strip(leading = false, chars = {')'})

proc startWaiting(checkout, state, who, args: string): Process =
  ## Starts a tester on tkeep.nim as `who`; returns when that file has run into its wait.
  putEnv("FX_WHO", who)
  result = startProcess(
    checkout / "tests" / "tester".addFileExt(ExeExt),
    args = args.splitWhitespace,
    options = {poStdErrToStdOut},
  )
  while not fileExists(state / who & ".waits"):
    doAssert result.running, who & " ended early:\n" & result.outputStream.readAll
    sleep 20

proc writeKeep(checkout: string) =
  ## tkeep.nim always fails. When it has run before under the same FX_WHO it first waits for
  ## `<who>.go`, for 100 s at most: nothing may stay behind when this test itself fails.
  writeFile(
    checkout / "tests" / "tkeep.nim",
    """
import std/os
let mine = getEnv("FX_STATE") / getEnv("FX_WHO")
echo "run by ", getEnv("FX_WHO")
writeFile(mine & ".program", getAppFilename())
if fileExists(mine & ".ran"):
  writeFile(mine & ".waits", "")
  for _ in 1 .. 5000:
    if fileExists(mine & ".go"):
      break
    sleep 20
writeFile(mine & ".ran", "")
quit 1
""",
  )

proc killedTester(checkout, state: string): string =
  ## Kills a tester while its test runs; returns the program that this leaves.
  writeFile(state / "killed.ran", "") # so that the first try waits
  let p = startWaiting(checkout, state, "killed", "tkeep --once")
  p.kill
  discard p.waitForExit
  p.close
  result = readFile(state / "killed.program")
  doAssert fileExists(result), "a killed tester leaves no program: " & result
  writeFile(state / "killed.go", "")

proc startOnOldRun(checkout, cache: string): (string, int) =
  ## Runs tsame.nim. On POSIX the tester finds a run folder with its own process id: the shell
  ## makes it and then becomes the tester.
  let run =
    quoteShell(checkout / "tests" / "tester".addFileExt(ExeExt)) & " tsame --once"
  when defined(windows):
    execCmdEx(run)
  else:
    let folder = quoteShell(cache / "run-") & "$$"
    execCmdEx("mkdir " & folder & " && : > " & folder & "/stale && exec " & run)

proc checkSideBySide(checkout, state: string) =
  ## Two testers in one checkout, after a killed one; then what the next run removes.
  # The first is of a process of the system: it lives, and asking about it is refused. The
  # others are no tester's.
  const kept =
    [(when defined(windows): "run-4" else: "run-1"), "run-notes", "run-99999999999"]
  writeKeep(checkout)
  let left = killedTester(checkout, state)
  let cache = left.parentDir.parentDir
  for name in kept:
    createDir(cache / name)
  # `one` has failed once and is in its second try while `two` starts and ends.
  let one = startWaiting(checkout, state, "one", "tkeep")
  doAssert not fileExists(left), "a killed tester's program was kept: " & left
  putEnv("FX_WHO", "two")
  let (outTwo, codeTwo) = tester(checkout, "tkeep --once")
  let program = readFile(state / "one.program")
  doAssert fileExists(program), "a running tester's program was removed: " & program
  writeFile(state / "one.go", "")
  let (outOne, codeOne) = finish(one)
  delEnv("FX_WHO")
  removeFile(checkout / "tests" / "tkeep.nim") # the runs after this take every file

  # Asked for its arguments only, as `nim test` does after a failure, a tester removes nothing.
  let (checked, checkedCode) = tester(checkout, "tsame --check-args")
  doAssert checkedCode == 0, checked
  for (who, o, code, count) in [
    ("one", outOne, codeOne, 2), ("two", outTwo, codeTwo, 1)
  ]:
    doAssert code == 1 and "0 of 1 passed, 1 FAILED" in o,
      who & " gives no verdict (exit " & $code & "):\n" & o
    let logs = namedLogs(o)
    doAssert logs.len == count, o
    for log in logs:
      doAssert fileExists(log), "a log that " & who & " names is gone: " & log
      doAssert readFile(log).strip == "run by " & who, log & ":\n" & readFile(log)

  let (next, nextCode) = startOnOldRun(checkout, cache)
  doAssert nextCode == 0, next
  let folders = runFolders(cache)
  for name in kept:
    doAssert cache / name in folders, name & " was removed: " & $folders
  doAssert folders.len == kept.len + 1, "old run folders were kept: " & $folders
  for folder in folders:
    doAssert not fileExists(folder / "stale"),
      "the folder of an earlier tester with the same process id was kept: " & folder

proc checkLeftOut(checkout: string) =
  ## Files that an option leaves out, in a checkout that holds tsame.nim only.
  let tests = checkout / "tests"
  writeFile(tests / "talone.nim", "## Runs alone: a throwaway file\n")
  for (option, count) in [
    ("--no-display", "2 of 2"), ("--no-timing", "1 of 1"), ("--only-timing", "1 of 1")
  ]:
    let (o, code) = tester(checkout, option)
    doAssert code == 0 and count & " passed" in o,
      option & " (exit " & $code & "):\n" & o
    doAssert not completed(o), option & " claims a complete run:\n" & o
  # Written only now: it is never run, so no window opens.
  writeFile(tests / "tscreen.nim", "## Needs display: a throwaway file\n")
  for (option, skipped) in [
    ("--no-display", "tscreen"), ("--no-timing", "talone"), ("--only-timing", "tsame")
  ]:
    let (o, code) = tester(checkout, "talone tsame tscreen --check-args " & option)
    doAssert code == 0 and "SKIP   " & skipped & " (" & option & ")" in o,
      option & " (exit " & $code & "):\n" & o

proc checkUnremovable(checkout, state: string) =
  ## A test that puts a file in the place of its temporary directory, and a directory in the
  ## place of its program: removing either fails, for any user. Windows does not let a running
  ## program be replaced, so there it is the temporary directory only.
  writeFile(
    checkout / "tests" / "tgone.nim",
    """
import std/os
let t = getTempDir().normalizePathEnd
writeFile(getEnv("FX_STATE") / "gone", t)
removeDir(t)
writeFile(t, "")
when not defined(windows):
  let program = getAppFilename()
  writeFile(getEnv("FX_STATE") / "goneprogram", program)
  removeFile(program)
  createDir(program)
""",
  )
  let (o, code) = tester(checkout, "tgone --once")
  let left = readFile(state / "gone")
  removeFile(left)
  doAssert code == 0 and "PASS   tgone" in o and "1 of 1 passed" in o,
    "exit " & $code & ":\n" & o
  doAssert o.splitLines.countIt(it.startsWith("LEFT   " & left & " (")) == 1, o
  when not defined(windows):
    let program = readFile(state / "goneprogram")
    doAssert o.splitLines.countIt(it.startsWith("LEFT   " & program & " (")) == 1, o

proc writeFirstTests(tests, spaced: string) =
  ## The test files of the first two runs, and the module in `spaced` that tquoted.nim imports.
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

proc checkNothingShared(state: string) =
  ## After the first two runs: what the test files recorded of their directories and programs.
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
  # In the compiler cache that testers share, the compiler keeps a file named for the program.
  doAssert programs.mapIt(it.extractFilename).deduplicate.len == 3,
    "programs of two testers differ in their folder only: " & $programs
  for p in programs:
    doAssert not fileExists(p), "program left behind: " & p

proc checkArguments(checkout: string) =
  ## Argument errors: exit 2 with the option or name in question, nothing compiled or run.
  writeFile(checkout / "tests" / "helper.nim", "")
  for (args, says) in [
    ("t124 --compile-only --flags:-r", "must not contain -r"),
    ("t124 --jobs:many", "--jobs needs a whole number"),
    ("t124 --timeout:", "--timeout needs a whole number"),
    ("t124 helper", "no test named helper"),
    ("t124 tester", "no test named tester"),
  ]:
    let (o, code) = tester(checkout, args)
    doAssert code == 2 and says in o, args & " (exit " & $code & "):\n" & o
    doAssert "tester: " in o and "Traceback" notin o, args & ":\n" & o

proc main() =
  let fx = getTempDir() / "parseSSDAT-ttester-" & $getCurrentProcessId()
  let tests = fx / "tests"
  let spaced = fx / "dir with space"
  let state = fx / "state"
  let other = fx / "other checkout"
  removeDir(fx)
  for d in [tests, spaced, state, other / "tests"]:
    createDir(d)
  let here = currentSourcePath().parentDir
  for checkout in [fx, other]:
    for name in ["tester.nim", "tester.nims"]:
      copyFile(here / name, checkout / "tests" / name)
  writeFirstTests(tests, spaced)
  putEnv("FX_STATE", state)
  putEnv("XDG_CACHE_HOME", fx / "shared")
  let pathFlag = quoteShell("--flags:--path:\"" & spaced & "\"")
  proc tester(args: string): (string, int) =
    tester(fx, args)

  try:
    checkTwoCheckouts(fx, other, state)
    putEnv("XDG_CACHE_HOME", fx / "cache")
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
    let firstRun = runFolders(caches[0])
    doAssert firstRun.len == 1, $firstRun
    doAssert "FIRST-RUN-DIAGNOSTIC" in readFile(firstRun[0] / "tflaky.fail.log")
    doAssert "second run ok" in readFile(firstRun[0] / "tflaky.log")
    let (out2, code2) =
      tester("ta tflaky " & pathFlag) # tflaky passes now: its old failure log goes
    doAssert code2 == 0, "second tester run failed:\n" & out2
    doAssert not completed(out2), "a run of named files claims to be complete:\n" & out2
    let secondRun = runFolders(caches[0])
    doAssert secondRun.len == 1, "an old run's logs were kept: " & $secondRun
    doAssert fileExists(secondRun[0] / "tflaky.log"), $secondRun
    doAssert not fileExists(secondRun[0] / "tflaky.fail.log"),
      "a stale failure log was kept"
    checkNothingShared(state)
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
    let (out3, code3) = tester("--once " & pathFlag)
    doAssert code3 == 1, out3
    doAssert not completed(out3), "a failed run claims to be complete:\n" & out3
    doAssert "FAIL   t124 (exit 124," in out3,
      "an exit 124 reported as a timeout:\n" & out3
    # tslow leaves a marker if it ever wakes: a tester that waits for it instead of killing it
    # (or whose kill fails) is caught, at once or by the last check below. On a busy machine the
    # tester still has 20 s after the time limit to kill it.
    writeFile(
      tests / "tslow.nim",
      "import std/os\nsleep 22_000\n" &
        "writeFile(getEnv(\"FX_STATE\") / \"woke\", \"\")\n",
    )
    let (hung, hungCode) = tester("tslow --once --timeout:2")
    let afterHung = getMonoTime()
    doAssert hungCode == 1, hung
    doAssert "FAIL   tslow (timed out after 2s," in hung, hung
    doAssert not fileExists(state / "woke"), "the hung file ran to its end:\n" & hung
    checkSideBySide(other, state)
    checkLeftOut(other)
    checkUnremovable(other, state)
    checkArguments(fx)
    # tslow slept 22 s, from before its tester ended: had it lived, it would have woken by now.
    while getMonoTime() - afterHung < initDuration(seconds = 25):
      sleep 100
    doAssert not fileExists(state / "woke"), "the hung file was left running"
  finally:
    delEnv("FX_STATE")
    delEnv("XDG_CACHE_HOME")
    removeDir(fx)

main()
