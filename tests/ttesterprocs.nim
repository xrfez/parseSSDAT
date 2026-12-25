## Not on Windows: it stops testers with SIGINT and SIGTERM
## Guard test for how tests/tester.nim starts and ends processes, run on a copy beside throwaway
## test files. A file's standard input is empty; the code of a file that a signal ended is passed
## on and reported as that signal; a file without an outcome has failed; no more files run at
## once than the memory above the reserve holds, one always; NIM_DEV_MIN_GB that is no whole
## number is an argument error. Told to stop by SIGTERM, SIGINT or SIGHUP, alone or with its group
## as Ctrl-C in a terminal does it, while a file runs or compiles or after the last one, the
## tester kills the file with what this started, at once, removes its temporary directories and
## programs and exits 143, 130 or 129; a file that passes its time limit is killed the same way,
## and so is a running file when the tester ends by an error of its own. The testers are started
## directly, by `nim c -r`, by `nim test` and by `nim testRelease`, which starts no danger run
## after a stopped release run. SIGTERM to `nim` alone ends `nim`, and the tester goes on to its
## report. A tester started with SIGHUP ignored, as `nohup` does, gets SIGHUP while its file runs
## and goes on to the end. Stopped while it compiles, which has no time limit, the tester removes
## the compiler cache of the compile it killed; stopped while a file runs, it keeps that file's. A
## file whose objects were left in part fails at the link, passes at its second try, which builds
## it in full, and is whole for the next run. Nothing else is built in full: neither beside a file
## that does not compile nor when a file failed as it ran.
##
## On Linux this file adopts what its testers leave and never asks for it (prctl 36), as process
## 1 of a container that is no init does: every killed test stays a zombie. No stop may wait for
## those or name them as left.
##
## A signal to this file ends what it started: its testers are in its own group, but those that
## lead one, which the handler `endGroups` ends. A throwaway file that waits ends when this file
## is gone.
##
## Seen to fail: with the signals not caught, all three or one of them; with the tester's
## handler put over an ignored SIGHUP; with the flag not looked at in runAll, or after it;
## without the SIGKILL to the group (a file and its child stay); with killTree asking the group,
## not its own child ("could not be stopped"); without the `finally` in runAll; with the exit by
## `quit`; without the cleaning up after a stop; without the removal of the killed compile's
## cache, and with it for a file that ran; with the time limit for compiles too; with no compile
## built in full after a failed one; with every compile built in full, and with that of a file
## whose run failed. With a file's input left open;
## with the wrapper's exit by `quit`; without "signal" in the report; with an outcome that starts
## as 0; with the running files not counted; with no file run at all while memory is short; with
## a wrong NIM_DEV_MIN_GB passed over.

import std/[algorithm, os, osproc, posix, sequtils, streams, strtabs, strutils, times]

type
  Started = object
    ## A tester at work in a folder of its own, which holds its cache, state and temporary files.
    p: Process
    home: string

  Finish = proc()
    ## What a check does when all checks have started: its signal and its assertions.

when defined(linux):
  proc prctl(
    option: cint, arg2: culong
  ): cint {.importc, header: "<sys/prctl.h>", varargs.}

let
  here = currentSourcePath().parentDir
  fx = getTempDir() / "parseSSDAT-ttesterprocs-" & $getCurrentProcessId()
  tests = fx / "tests"
  testerExe = tests / "tester"

var
  started: seq[Process]
  leaders: array[4, cint] ## the ids of the started processes that lead groups, 0: none

proc endGroups(sig: cint) {.noconv, stackTrace: off.} =
  ## The signal handler. A signal ends this file without its `finally`, and reaches only its own
  ## group.
  for pid in leaders:
    if pid > 0:
      discard posix.kill(Pid(-pid), SIGTERM)
  exitnow(128 + sig)

proc start(
    home, command: string,
    args: openArray[string],
    extra: openArray[(string, string)] = [],
    leads = false,
): Started =
  ## Starts `command` with `home` for everything it writes and the variables `extra` (for those
  ## named FX_ see writeTester). It stays in this file's group, which a signal reaches as a
  ## whole; with `leads` it gets a group of its own, as a terminal gives one.
  let env = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    if k != "NIM_DEV_MIN_GB":
      env[k] = v
  for (name, value) in extra:
    env[name] = value
  env["FX_TESTER"] = testerExe
  env["FX_FILE"] = $getCurrentProcessId()
  for (name, folder) in [
    ("FX_STATE", "state"), ("XDG_CACHE_HOME", "cache"), ("TMPDIR", "tmp")
  ]:
    createDir(home / folder)
    env[name] = home / folder
  var options = {poStdErrToStdOut}
  if leads:
    options.incl poDaemon
  # Held back until `endGroups` knows the new group.
  var stops, before: Sigset
  discard sigemptyset(stops)
  for sig in [SIGHUP, SIGINT, SIGTERM]:
    discard sigaddset(stops, sig)
  discard sigprocmask(SIG_BLOCK, stops, before)
  result = Started(
    p: startProcess(command, workingDir = fx, args = args, env = env, options = options),
    home: home,
  )
  started.add result.p
  if leads:
    leaders[leaders.find(0)] = result.p.processID.cint
  discard sigprocmask(SIG_SETMASK, before, stops)

proc output(s: Started): string =
  s.p.outputStream.readAll

proc pidIn(s: Started, name: string): int =
  ## The process id that a throwaway file writes to state/`name`, as soon as it is there.
  let file = s.home / "state" / name
  let started = epochTime()
  while not fileExists(file) or not readFile(file).endsWith("\n"):
    doAssert s.p.running, "ended before " & name & " was there:\n" & s.output
    doAssert epochTime() - started < 200, "no " & name & " in 200 s"
    sleep 20
  result = parseInt(readFile(file).strip)

proc isZombie(pid: int): bool =
  ## Whether the process `pid` has ended and its parent has not asked for it. False without /proc.
  try:
    # The state follows the program's name, which stands in parentheses.
    result = readFile("/proc" / $pid / "stat").rsplit(')', 1)[^1].startsWith(" Z")
  except IOError:
    result = false

proc isOver(pid: int): bool =
  pid.isZombie or (posix.kill(pid.Pid, 0) != 0 and errno == ESRCH)

proc endsSoon(pid: int): bool =
  ## Whether `pid` is over within 10 s: a killed process is not gone at once.
  let asked = epochTime()
  while not pid.isOver and epochTime() - asked < 10:
    sleep 20
  result = pid.isOver

proc cacheOf(home: string): string =
  let caches = toSeq(walkDirs(home / "cache" / "nim" / "parseSSDAT-tests-*"))
  doAssert caches.len == 1, $caches
  result = caches[0]

proc unlead(s: Started) =
  ## `s` and its group are over: its id may be another's from now on.
  let led = leaders.find(s.p.processID.cint)
  if led >= 0:
    leaders[led] = 0

proc finish(s: Started, pids: openArray[int] = []): (string, int) =
  ## What `s` printed (a pipe holds that much) and its exit code, 137 when it hangs. The
  ## processes `pids` are over by then.
  let code = s.p.waitForExit(150_000)
  # Before the output is read: that ends only when nobody holds it any more.
  for pid in pids:
    doAssert pid.endsSoon, "process " & $pid & " was left running in " & s.home
  result = (s.output, code)
  s.unlead
  s.p.close

proc checkStopped(s: Started, sig, code: int, pids: openArray[int]) =
  ## `s` has been sent `sig`: it exits with `code` and nothing is left of it but logs and caches.
  let (o, got) = finish(s, pids)
  doAssert got == code, "exit " & $got & " instead of " & $code & ":\n" & o
  doAssert o.count("tester: stopped by signal " & $sig) == 1 and "LEFT " notin o, o
  let temporary = toSeq(walkDir(s.home / "tmp")).mapIt(it.path)
  doAssert temporary.len == 0, "left behind: " & $temporary
  for run in walkDirs(cacheOf(s.home) / "run-*"):
    for _, file in walkDir(run):
      doAssert file.endsWith(".log"), "left behind: " & file

proc writeTester() =
  ## The tester with some lines more, for what a test from outside cannot be sure to bring about:
  ## "forgets", no file is run after it compiled; "late", the tester sends itself SIGTERM when
  ## all files have ended; "breaks", it fails with an OSError while tcalm.nim runs. FX_MEMINFO
  ## names the file to read for /proc/meminfo. Every line is put before a line of code.
  var text = readFile(here / "tester.nim")
  for (line, added) in {
    "  cleanUp(tmpDirs, made())\n  if": """
  if getEnv("FX_MOMENT") == "late":
    discard posix.raise(SIGTERM)
""",
    "      while queue.len > 0 or running.len > 0:\n": """
      if getEnv("FX_MOMENT") == "forgets" and limit > 0:
        queue.setLen(0)
""",
    "        sleep(50)\n": """
        if getEnv("FX_MOMENT") == "breaks" and fileExists(getEnv("FX_STATE") / "calm"):
          raise newException(OSError, "broken on purpose")
""",
  }:
    doAssert text.count(line) == 1, line
    text = text.replace(line, added & line)
  const meminfo = "lines(\"/proc/meminfo\")"
  doAssert text.count(meminfo) == 1
  text = text.replace(meminfo, "lines(getEnv(\"FX_MEMINFO\", \"/proc/meminfo\"))")
  writeFile(tests / "tester.nim", text)
  copyFile(here / "tester.nims", tests / "tester.nims")
  copyFile(here.parentDir / "config.nims", fx / "config.nims")

const waits = """
import std/[os, osproc, posix, strutils]

proc note(name: string, pid = getCurrentProcessId()) =
  writeFile(getEnv("FX_STATE") / name, $pid & "\n")

proc wait(until = "") =
  ## Until the file `until` is there or the guard test is gone or a zombie, 200 s at most.
  let guard = getEnv("FX_FILE")
  for _ in 1 .. 2000:
    if until.len > 0 and fileExists(until):
      break
    try:
      if readFile("/proc" / guard / "stat").rsplit(')', 1)[^1].startsWith(" Z"):
        break
    except IOError:
      if posix.kill(parseInt(guard).Pid, 0) != 0:
        break
    sleep 100

"""
  ## What a throwaway file that waits starts with.

proc writeTests() =
  ## None of them stays when this file is gone, or longer than 200 s.
  for (name, text) in {
    # With a child of its own. The tester's process id ends the name of its program.
    "thang":
      waits & """
if paramCount() > 0:
  note "child"
else:
  discard startProcess(getAppFilename(), args = ["child"], options = {poParentStreams})
  wait(getEnv("FX_STATE") / "child")
  note "tester", parseInt(getAppFilename().rsplit('-', 1)[1])
  note "hang"
wait()
""",
    "tcalm": waits & "note \"calm\"\nwait()\n",
    "twaits": waits & "note \"waits\"\nwait(getEnv(\"FX_STATE\") / \"go\")\n",
    "tcompile": """
const waited = staticExec("echo $$ > \"$FX_STATE/compiler\"; i=0; " &
  "while [ $i -lt 200 ] && kill -0 $FX_FILE 2>/dev/null && " &
  "! grep -qs '^State:.Z' /proc/$FX_FILE/status; do sleep 1; i=$((i+1)); done")
echo waited
""",
    "tquick": "echo 1\n",
    "treads": "doAssert stdin.readAll == \"\"\n",
    "tbroken": "echo undeclared\n",
    "tcrash": "import std/posix\ndiscard posix.raise(SIGSEGV)\n",
  }:
    writeFile(tests / name & ".nim", text)
  # Each says how many of them it has seen at once. It waits 8 s for a second one, then 2 s for
  # a third.
  for i in 1 .. 4:
    writeFile(
      tests / "tmem" & $i & ".nim",
      """
import std/[os, sequtils]
let state = getEnv("FX_STATE")
createDir(state / "on")
let mine = state / "on" / getAppFilename().extractFilename
writeFile(mine, "")
var most = 0
proc look(times: int, enough: int) =
  for _ in 1 .. times:
    most = max(most, toSeq(walkDir(state / "on")).len)
    if most >= enough: break
    sleep 20
look(400, 2)
look(100, 3)
writeFile(state / getAppFilename().extractFilename, $most)
removeFile(mine)
""",
    )

proc checkEnds(): Finish =
  ## treads.nim and tcrash.nim, with more GB to leave alone than there are.
  let s = start(
    fx / "ends",
    testerExe,
    ["treads", "tcrash", "--once", "--timeout:60"],
    extra = {"NIM_DEV_MIN_GB": $int.high},
  )
  result = proc() =
    let (o, code) = finish(s)
    doAssert "PASS   treads" in o, "a file that reads its input:\n" & o
    doAssert code == 1 and "FAIL   tcrash (signal 11, log " in o,
      "exit " & $code & ":\n" & o

proc checkMemory(): Finish =
  ## The four tmem files with memory for two and a half.
  writeFile(
    fx / "meminfo", "MemAvailable: " & $(6 * 1024 * 1024 + 1250 * 1024) & " kB\n"
  )
  let s = start(
    fx / "memory",
    testerExe,
    ["tmem1", "tmem2", "tmem3", "tmem4", "--once", "--jobs:4"],
    extra = {"FX_MEMINFO": fx / "meminfo"},
  )
  result = proc() =
    let (o, code) = finish(s)
    doAssert code == 0, o
    let most =
      toSeq(walkFiles(s.home / "state" / "tmem*")).mapIt(parseInt(readFile(it)))
    doAssert most.len == 4 and most.max == 2, "files at once, as each saw it: " & $most

proc checkForgets(): Finish =
  ## A file that compiled and that nobody ran has failed.
  let s = start(
    fx / "forgets", testerExe, ["tquick", "--once"], extra = {"FX_MOMENT": "forgets"}
  )
  result = proc() =
    let (o, code) = finish(s)
    doAssert code == 1 and "FAIL   tquick" in o,
      "a file that was not run (exit " & $code & "):\n" & o

proc checkNohup(): Finish =
  ## SIGHUP to a tester that was started with it ignored, while twaits.nim runs.
  let s = start(
    fx / "nohup",
    "/bin/sh",
    ["-c", "trap '' HUP; exec \"$@\"", "sh", testerExe, "twaits", "--once"],
  )
  result = proc() =
    discard s.pidIn("waits")
    discard posix.kill(s.p.processID.Pid, SIGHUP)
    writeFile(s.home / "state" / "go", "")
    let (o, code) = finish(s)
    doAssert code == 0 and "PASS   twaits" in o,
      "a hangup stopped a run under nohup (exit " & $code & "):\n" & o

proc checkWrapper() =
  ## The exit code of --exec is the program's own.
  for (script, code) in {"exit 7": 7, "exit 255": 255, "kill -SEGV $$": 139}:
    let s = start(
      fx / "exec", testerExe, ["--exec", fx / "exec" / "log", "/bin/sh", "-c", script]
    )
    let (o, got) = finish(s)
    doAssert got == code, script & " gave " & $got & ": " & o

proc checkReserve() =
  for value in ["many", "2.5", "", "-1"]:
    let s = start(
      fx / "reserve",
      testerExe,
      ["tquick", "--check-args"],
      extra = {"NIM_DEV_MIN_GB": value},
    )
    let (o, code) = finish(s)
    doAssert code == 2 and "tester: NIM_DEV_MIN_GB needs " in o,
      "'" & value & "' (exit " & $code & "):\n" & o

proc checkTerm(): Finish =
  ## SIGTERM while two files run, one with a child: all three are killed, and at once, though
  ## nobody asks for them when they have ended.
  let s = start(
    fx / "term",
    testerExe,
    ["thang", "tcalm", "--once", "--jobs:2"],
    extra = {"NIM_DEV_MIN_GB": "0"},
  )
  result = proc() =
    let pids = [s.pidIn("hang"), s.pidIn("child"), s.pidIn("calm")]
    let sent = epochTime()
    discard posix.kill(s.p.processID.Pid, SIGTERM)
    discard s.p.waitForExit(60_000)
    let took = epochTime() - sent
    checkStopped(s, 15, 143, pids)
    doAssert took < 2, "the stop took " & formatFloat(took, ffDecimal, 1) & " s"
    when defined(linux):
      doAssert pids.allIt(it.isZombie), "this file has not adopted the killed files"

proc checkTimeout(): Finish =
  ## A file with a child that passes its time limit: both are killed, and the report says so.
  let s = start(fx / "timeout", testerExe, ["thang", "--once", "--timeout:5"])
  result = proc() =
    let pids = [s.pidIn("hang"), s.pidIn("child")]
    let (o, code) = finish(s, pids)
    doAssert code == 1 and "FAIL   thang (timed out after 5s, log " in o,
      "exit " & $code & ":\n" & o
    doAssert "could not be stopped" notin o, o

proc checkHangup(): Finish =
  ## SIGHUP while a file runs.
  let s = start(fx / "hangup", testerExe, ["tcalm", "--once"])
  result = proc() =
    let calm = s.pidIn("calm")
    discard posix.kill(s.p.processID.Pid, SIGHUP)
    checkStopped(s, 1, 129, [calm])
    doAssert dirExists(cacheOf(s.home) / "tcalm"),
      "the cache of a file that only ran was removed"

proc checkLate(): Finish =
  ## SIGTERM when the last file has ended.
  let s =
    start(fx / "late", testerExe, ["tquick", "--once"], extra = {"FX_MOMENT": "late"})
  result = proc() =
    checkStopped(s, 15, 143, [])

proc checkBreaks(): Finish =
  ## An error of the tester's own while a file runs: the file is killed.
  let s = start(
    fx / "breaks", testerExe, ["tcalm", "--once"], extra = {"FX_MOMENT": "breaks"}
  )
  result = proc() =
    let calm = s.pidIn("calm")
    let (o, code) = finish(s, [calm])
    doAssert code == 1 and "broken on purpose" in o, "exit " & $code & ":\n" & o

proc checkCompiling(): Finish =
  ## SIGINT while a file compiles, longer than the time limit for a run: the compiler is killed
  ## and its cache, where objects can be written in part, is gone.
  let s = start(fx / "compiling", testerExe, ["tcompile", "--once", "--timeout:1"])
  result = proc() =
    let compiler = s.pidIn("compiler")
    # The compiler makes the folder only after what tcompile.nim waits in.
    let folder = cacheOf(s.home) / "tcompile"
    createDir(folder)
    writeFile(folder / "part.o", "")
    discard posix.kill(s.p.processID.Pid, SIGINT)
    checkStopped(s, 2, 130, [compiler])
    doAssert not dirExists(folder), "the cache of a killed compile was kept"

proc objectTimes(home: string, names: openArray[string]): seq[(string, times.Time)] =
  ## The object files of the throwaway files `names` and when each was written.
  for name in names:
    let objects =
      toSeq(walkDirRec(cacheOf(home) / name)).filterIt(it.endsWith(".o")).sorted
    doAssert objects.len > 0, "no objects of " & name
    for file in objects:
      result.add (file, getLastModificationTime(file))

proc checkMended(): Finish =
  ## A file that passed, then with its main object emptied, as a compile killed together with its
  ## tester leaves one: the next run mends it, and the one after that needs no second try.
  let first = start(fx / "mended", testerExe, ["tquick", "--once"])
  result = proc() =
    let (o, code) = finish(first)
    doAssert code == 0, o
    let objects = objectTimes(first.home, ["tquick"]).mapIt(it[0])
    let main = objects.filterIt(it.endsWith("tquick.nim.c.o"))
    doAssert main.len == 1, $objects
    writeFile(main[0], "")
    let (mended, mendedCode) = finish(start(first.home, testerExe, ["tquick"]))
    doAssert mendedCode == 0 and "FLAKY  tquick" in mended,
      "an object written in part (exit " & $mendedCode & "):\n" & mended
    let (whole, wholeCode) = finish(start(first.home, testerExe, ["tquick", "--once"]))
    doAssert wholeCode == 0 and "PASS   tquick" in whole,
      "after the run that mended it (exit " & $wholeCode & "):\n" & whole

proc checkBroken(): Finish =
  ## A file that does not compile, beside one that passes and one that fails as it runs: each
  ## failed one gets its second try, and the objects of the other two are not written again.
  const others = ["tquick", "tcrash"]
  let first = start(fx / "broken", testerExe, @others & "--once")
  result = proc() =
    let (o, firstCode) = finish(first)
    doAssert firstCode == 1 and "PASS   tquick" in o, o
    let before = objectTimes(first.home, others)
    let (again, code) = finish(start(first.home, testerExe, @others & "tbroken"))
    doAssert code == 1 and "FAIL   tbroken (exit 1, log " in again and
      again.count("first run: ") == 2, "exit " & $code & ":\n" & again
    doAssert objectTimes(first.home, others) == before,
      "objects of a file that had compiled were written again"

proc byHand(home: string, names: openArray[string]): Started =
  ## Builds and runs the tester as one does by hand, in a group of its own as a terminal gives
  ## one, and with a compiler cache of its own: two builds at once must not share one.
  start(
    home,
    getCurrentCompilerExe(),
    @[
      "c",
      "-r",
      "--skipParentCfg",
      "--hints:off",
      "--warnings:off",
      "--nimcache:" & home / "nimcache",
      "-o:" & home / "tester",
      tests / "tester.nim",
    ] & @names,
    leads = true,
  )

proc checkByHand(): Finish =
  ## Ctrl-C on `nim c -r tests/tester.nim`: SIGINT to the whole group.
  let s = byHand(fx / "byhand", ["thang", "--once"])
  result = proc() =
    let pids = [s.pidIn("hang"), s.pidIn("child")]
    discard posix.kill(-s.p.processID.Pid, SIGINT)
    checkStopped(s, 2, 1, pids)

proc checkNimAlone(): Finish =
  ## SIGTERM to `nim` alone, as a script ends a job by its number: `nim` ends and the tester
  ## goes on to its report.
  let s = byHand(fx / "nimalone", ["twaits", "--once"])
  result = proc() =
    discard s.pidIn("waits")
    discard posix.kill(s.p.processID.Pid, SIGTERM)
    discard s.p.waitForExit(60_000)
    writeFile(s.home / "state" / "go", "")
    let o = s.output # ends when the tester has
    s.unlead
    doAssert "PASS   twaits" in o and "1 of 1 passed" in o, o

proc checkTasks(): Finish =
  ## Ctrl-C on `nim test`; then SIGTERM to the tester of `nim testRelease`, which starts no
  ## danger run after it.
  let task = start(
    fx / "task",
    getCurrentCompilerExe(),
    ["--skipParentCfg", "test", "thang"],
    leads = true,
  )
  result = proc() =
    let taskPids = [task.pidIn("hang"), task.pidIn("child")]
    # Only now: the task before it has built the tester that both use.
    let release = start(
      fx / "release",
      getCurrentCompilerExe(),
      ["--skipParentCfg", "testRelease", "thang"],
      leads = true,
    )
    discard posix.kill(-task.p.processID.Pid, SIGINT)
    checkStopped(task, 2, 1, taskPids)
    let releasePids = [release.pidIn("hang"), release.pidIn("child")]
    discard posix.kill(release.pidIn("tester").Pid, SIGTERM)
    checkStopped(release, 15, 1, releasePids)

proc checkAll() =
  ## The testers work side by side: most of their time they wait for the compiler. Each check
  ## starts its own, and they finish in turn.
  checkWrapper()
  checkReserve()
  let checks = [
    checkMended(),
    checkBroken(),
    checkTasks(),
    checkEnds(),
    checkMemory(),
    checkForgets(),
    checkNohup(),
    checkTerm(),
    checkTimeout(),
    checkHangup(),
    checkLate(),
    checkBreaks(),
    checkCompiling(),
    checkByHand(),
    checkNimAlone(),
  ]
  for finish in checks:
    finish()

proc main() =
  for sig in [SIGHUP, SIGINT, SIGTERM]:
    discard posix.signal(sig, endGroups)
  when defined(linux):
    doAssert prctl(36, 1) == 0 # PR_SET_CHILD_SUBREAPER: see the head
  createDir(tests)
  writeTester()
  writeTests()
  try:
    let (built, code) = execCmdEx(
      quoteShellCommand(
        [
          getCurrentCompilerExe(),
          "c",
          "--skipParentCfg",
          "--hints:off",
          "--warnings:off",
          "-o:" & testerExe,
          tests / "tester.nim",
        ]
      )
    )
    doAssert code == 0, built
    checkAll()
  finally:
    # After a failure some are still at work.
    for p in started:
      if p.running:
        let pid = p.processID.cint
        discard posix.kill(
          Pid(
            if pid in leaders:
              -pid
            else:
              pid
          ),
          SIGTERM,
        )
        discard p.waitForExit(20_000)
    try:
      removeDir(fx)
    except OSError as e:
      # must not hide the failure: a broken tester's files still write there
      echo "left ", fx, " (", e.msg.splitLines[0], ")"

main()
