## Guard test for runners of tests/tester.nim side by side, run on copies beside throwaway test
## files: two checkouts with one XDG_CACHE_HOME, built and tested at the same time by
## `nim c -r tests/tester.nim`, each run their own tester and their own programs, also when a
## path has a space; two testers in one checkout each keep their programs and logs and give their
## verdict; the logs a report names stay until a later run starts; that run removes what a killed
## tester and testers that have ended left, and nothing of a process that lives or may not be
## asked about; a killed tester's programs and the compiler's build lists for them are removed by
## the next run. On Linux a killed tester's processes that ended and that nobody collects, as in
## a container whose process 1 is no init, count as ended. Run as root (in most containers) this
## does not exercise "may not be asked about": root may ask about any process. What one runner
## does alone is in ttester.nim.
##
## Seen to fail: with the checkout's path taken out of the cache folder's hash; without
## tests/tester.nims; with the process id taken out of the run folder's name; with old run folders
## not removed, or removed before --check-args leaves, or while their tester lives, or when its
## process may not be asked about; with a folder whose name holds no process id not passed over;
## with the folder of an earlier tester of the same process id kept; with the programs not
## removed, or their build lists, at the next start, or those of a living tester removed; with the
## programs that a killed tester leaves not waited for; with the tester that waits not ended after
## a failed check; with the error of the last removal not caught, which hid the check that failed;
## with a process that has ended and that nobody collects taken for a living one (run under a
## parent that adopts orphans and never waits for them).

import std/[algorithm, os, osproc, sequtils, streams, strutils, times]
when defined(windows):
  import std/winlean
else:
  import std/posix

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

proc wholeOutput(p: Process): string =
  ## Everything `p` prints, to the end. Not `readAll`: that stops at a short read, and on
  ## Windows a pipe gives what is there.
  while true:
    let part = p.outputStream.readStr(4096)
    if part.len == 0:
      break
    result.add part

proc finish(p: Process): (string, int) =
  ## Everything `p` printed and its exit code.
  let output = wholeOutput(p)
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

proc buildList(program: string): string =
  ## The file that the compiler keeps in its cache for `program`, `<cache>/run-<id>/<name>`.
  let name = program.extractFilename.changeFileExt("")
  program.parentDir.parentDir / name.rsplit('-', 1)[0] / name & ".json"

proc namedLogs(output: string): seq[string] =
  ## The log files that the report in `output` names.
  for line in output.splitLines:
    if ", log " in line:
      result.add line.split(", log ")[1].strip(leading = false, chars = {')'})

proc letEnd(waiting: Process, state, who: string): (string, int) =
  ## Lets the test that `startWaiting` left in its wait as `who` end, and with it its tester:
  ## everything that one printed and its exit code. It raises nothing, for it runs in a `finally`.
  try:
    writeFile(state / who & ".go", "")
    result = finish(waiting)
  except CatchableError as e:
    echo "LEFT   the tester run as ", who, " (", e.msg.splitLines.join(" "), ")"
    result = (e.msg, -1)

proc isOver(pid: int): bool =
  ## Whether the process `pid` has ended, asked as tests/tester.nim does.
  when defined(windows):
    const errorInvalidParameter = 87'i32 # what OpenProcess says of an id nobody has
    let h = openProcess(SYNCHRONIZE.DWORD, 0, pid.DWORD)
    if h == 0:
      result = getLastError() == errorInvalidParameter
    else: # a process that has ended keeps its id while somebody holds a handle to it
      result = waitForSingleObject(h, 0) == WAIT_OBJECT_0
      discard closeHandle(h)
  else:
    result = posix.kill(pid.Pid, 0) != 0 and errno == ESRCH
    when defined(linux):
      # A process that has ended still answers `kill` until its parent collects it, and the
      # parent that adopts an orphan may never do so.
      if not result:
        try:
          let stat = readFile("/proc/" & $pid & "/stat")
          # The state follows the name in parentheses, which may itself hold parentheses.
          let fields = stat.substr(stat.rfind(')') + 1).splitWhitespace
          result = fields.len > 0 and fields[0] in ["Z", "X"]
        except IOError:
          discard # the answer of `kill` stands

proc waitUntilOver(pids: openArray[int], seconds: int) =
  ## Returns when each of `pids` has ended.
  let started = epochTime()
  for pid in pids:
    while not pid.isOver and epochTime() - started < seconds.float:
      sleep 20
    doAssert pid.isOver, "process " & $pid & " has not ended after " & $seconds & " s"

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
when defined(windows):
  import std/winlean
  proc ntQueryInformationProcess(
    process: Handle, class: cint, info: pointer, size: uint32, written: pointer
  ): int32 {.stdcall, dynlib: "ntdll", importc: "NtQueryInformationProcess".}
  proc getppid(): uint =
    var info: array[6, uint] # PROCESS_BASIC_INFORMATION; the parent's id comes last
    doAssert ntQueryInformationProcess(
      getCurrentProcess(), 0, info.addr, sizeof(info).uint32, nil) == 0
    info[5]
else:
  import std/posix
let mine = getEnv("FX_STATE") / getEnv("FX_WHO")
echo "run by ", getEnv("FX_WHO")
writeFile(mine & ".pids", $getCurrentProcessId() & " " & $getppid())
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
  ## Kills a tester while its test runs, then lets the test end; returns the program that this
  ## leaves. By then the test and the tester's --exec that ran it have ended: Windows removes
  ## neither the file of a program that runs nor a log that one holds open.
  writeFile(state / "killed.ran", "") # so that the first try waits
  let p = startWaiting(checkout, state, "killed", "tkeep --once")
  p.kill
  discard p.waitForExit
  p.close
  writeFile(state / "killed.go", "")
  waitUntilOver(
    readFile(state / "killed.pids").splitWhitespace.mapIt(it.parseInt), seconds = 30
  )
  result = readFile(state / "killed.program")
  doAssert fileExists(result), "a killed tester leaves no program: " & result
  doAssert fileExists(buildList(result)), "the compiler keeps no " & buildList(result)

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
  var outOne, outTwo = ""
  var codeOne, codeTwo = -1
  try:
    doAssert not fileExists(left), "a killed tester's program was kept: " & left
    doAssert not fileExists(buildList(left)), "a killed tester's build list was kept"
    putEnv("FX_WHO", "two")
    (outTwo, codeTwo) = tester(checkout, "tkeep --once")
    let program = readFile(state / "one.program")
    doAssert fileExists(program), "a running tester's program was removed: " & program
    doAssert fileExists(buildList(program)), "a running tester's build list was removed"
  finally: # after a failure too: what still runs keeps its folder from being removed
    (outOne, codeOne) = letEnd(one, state, "one")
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

proc removeAtEnd(dir: string) =
  ## Removes `dir` in the `finally` of a check. What stays is named in one line: an error raised
  ## there would take the place of the one that says what failed.
  try:
    removeDir(dir)
  except OSError as e:
    echo "LEFT   ", dir, " (", e.msg.splitLines.join(" "), ")"

proc main() =
  let fx = getTempDir() / "parseSSDAT-ttesterpairs-" & $getCurrentProcessId()
  let state = fx / "state"
  let other = fx / "other checkout"
  removeDir(fx)
  for d in [fx / "tests", state, other / "tests"]:
    createDir(d)
  let here = currentSourcePath().parentDir
  for checkout in [fx, other]:
    for name in ["tester.nim", "tester.nims"]:
      copyFile(here / name, checkout / "tests" / name)
  putEnv("FX_STATE", state)
  putEnv("XDG_CACHE_HOME", fx / "shared")
  try:
    checkTwoCheckouts(fx, other, state)
    # A cache that no tester has used yet.
    putEnv("XDG_CACHE_HOME", fx / "cache")
    checkSideBySide(other, state)
  finally:
    delEnv("FX_STATE")
    delEnv("XDG_CACHE_HOME")
    removeAtEnd(fx)

main()
