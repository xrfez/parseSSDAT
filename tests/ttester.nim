## Guard test for tests/tester.nim, one runner at a time, run on a copy beside throwaway test
## files: a quoted --flags value with a space stays one compiler argument; a file that fails and
## then passes keeps the failing run's output; every compile and every run gets its own temporary
## directory, between files, retries and testers that follow each other, and the tester removes
## them; only a file the tester killed is reported as timed out (one that exits 124 itself is
## not), and it is killed, not waited for; bad options, a -r in --flags and a name that is no
## test file are argument errors; a named file that an option leaves out is printed as SKIP; a
## temporary directory or a program that cannot be removed is named and costs no report; the line
## "All test files completed." ends a run of every file that passed, and no other; a later run
## removes the logs of the one before; programs are removed with their tester, and so are the
## compiler's build lists for them; without XDG_CACHE_HOME the cache lies in the user's own cache
## folder; the tests are told how many files run at once. What runners do to each other is in ttesterpairs.nim, what the tasks of config.nims
## add is in ttasks.nim.
##
## Seen to fail: with the last line printed for a named run, or with failures, or by
## --compile-only; with NIM_TEST_FLAGS set to the flags as typed; with --check-args running the
## tests; with the process id taken out of a program's name; with the programs not removed, or
## their build lists, at the end; with the temporary folder in place of the user's cache folder;
## with the last line printed for a run that an option narrowed; with a helper file taken for a
## test; without the SKIP line; with the error of a directory's or a program's removal not
## caught; with the hung file not killed; with one tester's failed build reported while the other
## still compiled; without NIM_TEST_JOBS; with the error of the last removal not caught, which hid the check that failed.

import std/[algorithm, monotimes, os, osproc, sequtils, streams, strutils, times]

proc tester(checkout, args: string): (string, int) =
  ## The built tester itself, so its own exit code is seen (`nim c -r` turns 2 into 1).
  execCmdEx(quoteShell(checkout / "tests" / "tester".addFileExt(ExeExt)) & " " & args)

proc completed(output: string): bool =
  "All test files completed." in output

proc wholeOutput(p: Process): string =
  ## Everything `p` prints, to the end. Not `readAll`: that stops at a short read, and on
  ## Windows a pipe gives what is there.
  while true:
    let part = p.outputStream.readStr(4096)
    if part.len == 0:
      break
    result.add part

proc buildTesters(checkouts: openArray[string]) =
  ## Builds the tester of each of `checkouts` as one does by hand, all at the same time.
  var running: seq[Process]
  for checkout in checkouts:
    running.add startProcess(
      getCurrentCompilerExe(),
      args = [
        "c",
        "--skipParentCfg", # wherever the temporary directory lies
        "--hints:off",
        "--warnings:off",
        "-o:" & checkout / "tests" / "tester".addFileExt(ExeExt),
        checkout / "tests" / "tester.nim",
      ],
      options = {poStdErrToStdOut},
    )
  var failed: seq[string]
  for p in running:
    let output = wholeOutput(p)
    if p.waitForExit != 0:
      failed.add output
    p.close
  # Only now: a compiler that still ran would write in the folder that a failure removes.
  doAssert failed.len == 0, failed.join("\n")

proc runFolders(cache: string): seq[string] =
  toSeq(walkDirs(cache / "run-*")).sorted

proc buildList(program: string): string =
  ## The file that the compiler keeps in its cache for `program`, `<cache>/run-<id>/<name>`.
  let name = program.extractFilename.changeFileExt("")
  program.parentDir.parentDir / name.rsplit('-', 1)[0] / name & ".json"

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
doAssert getEnv("NIM_TEST_JOBS") == "3", getEnv("NIM_TEST_JOBS")
""",
  )
  # Records the temporary directory its compile saw (TMPDIR, read at compile time). Each test
  # file writes to a file of its own name: on Windows two programs that append to one file at the
  # same time can lose a line.
  const compiled = """
const compileTmp = getEnv("TMPDIR")
block:
  let own = currentSourcePath().extractFilename
  let f = open(getEnv("FX_STATE") / "cdirs" / own, fmAppend)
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
  let f = open(getEnv("FX_STATE") / name / currentSourcePath().extractFilename, fmAppend)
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

proc recorded(folder: string): seq[string] =
  ## The lines of every file in `folder`.
  for file in walkFiles(folder / "*"):
    result.add readFile(file).strip.splitLines

proc checkNothingShared(state: string) =
  ## After the first two runs: what the test files recorded of their directories and programs.
  let dirs = recorded(state / "dirs")
  doAssert dirs.len == 3, $dirs # ta and tb, then ta again
  doAssert dirs.deduplicate.len == 3,
    "a temporary directory was shared: " & $dirs.sorted
  # Compiles: ta, tb, tflaky and its retry, then ta and tflaky again.
  let cdirs = recorded(state / "cdirs")
  doAssert cdirs.len == 6, $cdirs
  doAssert (cdirs & dirs).deduplicate.len == 9,
    "a compile's temporary directory was shared: " & $cdirs.sorted
  for d in cdirs & dirs:
    doAssert d.len > 0 and not dirExists(d), "temporary directory left behind: " & d
  let programs = recorded(state / "programs")
  doAssert programs.len == 3, $programs # as `dirs`
  doAssert programs.deduplicate.len == 3,
    "two testers gave a program the same name: " & $programs
  # In the compiler cache that testers share, the compiler keeps a file named for the program.
  doAssert programs.mapIt(it.extractFilename).deduplicate.len == 3,
    "programs of two testers differ in their folder only: " & $programs
  for p in programs:
    doAssert not fileExists(p), "program left behind: " & p
    doAssert not fileExists(buildList(p)), "build list left behind: " & buildList(p)

proc checkUsersCache(checkout, home: string) =
  ## Without XDG_CACHE_HOME, for a user whose folder is `home`.
  let kept = ["XDG_CACHE_HOME", "HOME", "LOCALAPPDATA", "TMPDIR", "TEMP", "TMP"].mapIt(
    (it, getEnv(it), existsEnv(it))
  )
  createDir(home / "tmp")
  delEnv("XDG_CACHE_HOME")
  for name in ["HOME", "LOCALAPPDATA"]:
    putEnv(name, home)
  for name in ["TMPDIR", "TEMP", "TMP"]:
    putEnv(name, home / "tmp")
  let caches = getCacheDir() / "nim" / "parseSSDAT-tests-*"
  let (o, code) = tester(checkout, "tsame --once")
  for (name, value, there) in kept:
    if there:
      putEnv(name, value)
    else:
      delEnv(name)
  doAssert code == 0, o
  doAssert toSeq(walkDirs(caches)).len == 1, "no cache " & caches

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

proc removeAtEnd(dir: string) =
  ## Removes `dir` in the `finally` of a check. What stays is named in one line: an error raised
  ## there would take the place of the one that says what failed.
  try:
    removeDir(dir)
  except OSError as e:
    echo "LEFT   ", dir, " (", e.msg.splitLines.join(" "), ")"

proc main() =
  let fx = getTempDir() / "parseSSDAT-ttester-" & $getCurrentProcessId()
  let tests = fx / "tests"
  let spaced = fx / "dir with space"
  let state = fx / "state"
  let other = fx / "other checkout"
  removeDir(fx)
  for d in [tests, spaced, state, other / "tests"]:
    createDir(d)
  for name in ["cdirs", "dirs", "programs"]:
    createDir(state / name)
  let here = currentSourcePath().parentDir
  for checkout in [fx, other]:
    for name in ["tester.nim", "tester.nims"]:
      copyFile(here / name, checkout / "tests" / name)
  writeFirstTests(tests, spaced)
  putEnv("FX_STATE", state)
  putEnv("XDG_CACHE_HOME", fx / "cache")
  let pathFlag = quoteShell("--flags:--path:\"" & spaced & "\"")
  proc tester(args: string): (string, int) =
    tester(fx, args)

  try:
    buildTesters([fx, other])
    # The one test file of the second checkout, for the checks further down.
    writeFile(other / "tests" / "tsame.nim", "quit 0\n")
    let (out1, code1) = tester("--jobs:3 " & pathFlag)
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
    checkLeftOut(other)
    checkUnremovable(other, state)
    checkUsersCache(other, fx / "home")
    checkArguments(fx)
    # tslow slept 22 s, from before its tester ended: had it lived, it would have woken by now.
    while getMonoTime() - afterHung < initDuration(seconds = 25):
      sleep 100
    doAssert not fileExists(state / "woke"), "the hung file was left running"
  finally:
    delEnv("FX_STATE")
    delEnv("XDG_CACHE_HOME")
    removeAtEnd(fx)

main()
