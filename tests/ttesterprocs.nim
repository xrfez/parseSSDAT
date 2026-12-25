## Not on Windows: it stops testers with SIGINT and SIGTERM
## Guard test for how tests/tester.nim starts and ends processes, run on a copy beside throwaway
## test files. A file's standard input is empty; the code of a file that a signal ended is passed
## on and reported as that signal; a file without an outcome has failed; no more files run at
## once than the memory above the reserve holds, one always; NIM_DEV_MIN_GB that is no whole
## number is an argument error. Told to stop by SIGTERM, SIGINT or SIGHUP, alone or with its group
## as Ctrl-C in a terminal does it, while a file runs or compiles, the tester ends the file with
## everything that this started, also what ignores SIGTERM and what a tester started by the file
## has started, removes its temporary directories and programs and exits 143, 130 or 129; so it does
## when the signal comes before a file leads its group, or after the last file; the empty object
## files that an ended compile leaves are removed when the tester is stopped and when the next
## one starts, others never, and none while another tester lives. The testers are started
## directly, by `nim c -r`, by `nim test` and by `nim testRelease`, which starts no danger run
## after a stopped release run. A tester started with SIGHUP ignored, as `nohup` does, gets SIGHUP
## while its file runs and goes on to the end. SIGKILL is not sent to a group that was seen to be
## over, and the empty object files go before the temporary directories.
##
## A signal to this file ends what it started: its testers are in its own group, but the two that
## a check signals as a group, which the handler `endGroups` ends; what a check makes deaf to
## SIGTERM ends by itself when this file is gone.
##
## Seen to fail: with SIGTERM or SIGINT not caught; with the flag not looked at in runAll, or
## after it; without the SIGTERM to the groups, or without the wait after it (the inner tester's
## test stays); without the SIGKILL (the process that ignores SIGTERM stays); without the signal
## to a process that leads no group yet; with the exit by `quit`; without the cleaning up after a
## stop; without the removal of empty object files, at the stop and at the start; with full ones
## removed too; without the question whether another tester lives. With a file's input left open;
## with the wrapper's exit by `quit`; without "signal" in the report; with an outcome that starts
## as 0; with the running files not counted; with no file run at all while memory is short; with
## a wrong NIM_DEV_MIN_GB passed over; with SIGHUP not caught; with SIGKILL sent to every group;
## with the empty object files removed after the temporary directories; with the tester's handler put
## over an ignored SIGHUP. By hand, stopping this
## file: with testers in groups of their own, without `endGroups`, and with a deaf process that
## does not look for this file, processes stay.

import std/[os, osproc, posix, sequtils, streams, strtabs, strutils, times]

type Started = object
  ## A tester at work in a folder of its own, which holds its cache, state and temporary files.
  p: Process
  home: string

let
  here = currentSourcePath().parentDir
  fx = getTempDir() / "parseSSDAT-ttesterprocs-" & $getCurrentProcessId()
  tests = fx / "tests"
  testerExe = tests / "tester"

var
  started: seq[Process]
  leaders: array[2, cint] ## the ids of the started testers that lead groups, 0: none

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

proc isOver(pid: int): bool =
  posix.kill(pid.Pid, 0) != 0 and errno == ESRCH

proc cacheOf(home: string): string =
  let caches = toSeq(walkDirs(home / "cache" / "nim" / "parseSSDAT-tests-*"))
  doAssert caches.len == 1, $caches
  result = caches[0]

proc checkStopped(s: Started, sig, code: int, pids: openArray[int]) =
  ## `s` has been sent `sig`: it exits with `code` and nothing is left of it but logs and caches.
  let got = s.p.waitForExit(60_000)
  let led = leaders.find(s.p.processID.cint)
  if led >= 0:
    leaders[led] = 0 # its id may be another's from now on
  # Before the output is read: that ends only when nobody holds it any more.
  for pid in pids:
    doAssert pid.isOver, "process " & $pid & " was left running in " & s.home
  let o = s.output
  doAssert got == code, "exit " & $got & " instead of " & $code & ":\n" & o
  doAssert o.count("tester: stopped by signal " & $sig) == 1 and "LEFT " notin o, o
  let temporary = toSeq(walkDir(s.home / "tmp")).mapIt(it.path)
  doAssert temporary.len == 0, "left behind: " & $temporary
  for run in walkDirs(cacheOf(s.home) / "run-*"):
    for _, file in walkDir(run):
      doAssert file.endsWith(".log"), "left behind: " & file
  s.p.close

proc writeTester() =
  ## The tester with some lines more, for what a test from outside cannot be sure to bring about:
  ## "forgets", no file is run after it compiled; "early", a file's process waits before it leads
  ## its group; "late", the tester sends itself SIGTERM when all files have ended. FX_MEMINFO
  ## names the file to read for /proc/meminfo.
  var text = readFile(here / "tester.nim")
  for (line, added) in {
    "    ## Sends `sig` to the group that p leads.\n": """
    if sig == SIGKILL and not p.lives:
      writeFile(getEnv("FX_STATE") / "killed-over", "")
""",
    "  ## process still holds open) is named and left behind: it must not cost the report.\n":
      """
  let planted = getEnv("FX_STATE") / "planted"
  if dirs.len > 0 and fileExists(planted) and fileExists(readFile(planted)):
    writeFile(getEnv("FX_STATE") / "removed-first", "")
""",
    "    discard setsid()\n": """
    if getEnv("FX_MOMENT") == "early":
      writeFile(getEnv("FX_STATE") / "early", $getCurrentProcessId() & "\n")
      sleep 60_000
""",
    "  cleanUp(tmpDirs, made())\n  if": """
  if getEnv("FX_MOMENT") == "late":
    discard posix.raise(SIGTERM)
""",
    "    while queue.len > 0 or running.len > 0:\n": """
    if getEnv("FX_MOMENT") == "forgets" and limit > 0:
      queue.setLen(0)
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

proc writeTests() =
  ## None of them stays longer than 200 s, if this test itself fails.
  for (name, text) in {
    # The tester's process id ends the name of its program.
    "thang": """
import std/[os, strutils]
discard execShellCmd("sh -c 'trap \"\" TERM; echo $$ > \"$FX_STATE/deaf\"; " &
  "for i in $(seq 200); do kill -0 $FX_FILE || break; sleep 1; done' &")
writeFile(getEnv("FX_STATE") / "tester", getAppFilename().rsplit('-', 1)[1] & "\n")
writeFile(getEnv("FX_STATE") / "hang", $getCurrentProcessId() & "\n")
sleep 200_000
""",
    "tcalm": """
import std/os
writeFile(getEnv("FX_STATE") / "calm", $getCurrentProcessId() & "\n")
sleep 200_000
""",
    "tcompile": """
const waited = staticExec("echo $$ > \"$FX_STATE/compiler\"; exec sleep 200")
echo waited
""",
    "tnested": """
import std/[os, osproc]
echo execCmdEx(quoteShell(getEnv("FX_TESTER")) & " tcalm --once")
""",
    "tquick": "echo 1\n",
    "twaits": """
import std/os
writeFile(getEnv("FX_STATE") / "waits", $getCurrentProcessId() & "\n")
for _ in 1 .. 10_000:
  if fileExists(getEnv("FX_STATE") / "go"): break
  sleep 20
""",
    "treads": "doAssert stdin.readAll == \"\"\n",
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

proc plant(s: Started, folder: string): tuple[half, whole: string] =
  ## An empty and a full object file in a compiler cache of `s`.
  let cache = cacheOf(s.home) / folder
  createDir(cache)
  result = (cache / "half.nim.c.o", cache / "whole.nim.c.o")
  writeFile(result.half, "")
  writeFile(result.whole, "x")

proc finish(s: Started): (string, int) =
  ## What `s` printed (a pipe holds that much) and its exit code; 137 when it hangs.
  let code = s.p.waitForExit(150_000)
  result = (s.output, code)
  s.p.close

proc startOnHalfObjects(home: string, shared: bool): Started =
  ## Empties every object file in `home`, as a compile killed together with its tester leaves
  ## some, and starts the next tester there; with `shared` another one seems to live.
  let cache = cacheOf(home)
  let objects = toSeq(walkDirRec(cache / "tquick")).filterIt(it.endsWith(".o"))
  doAssert objects.len > 0
  for file in objects:
    writeFile(file, "")
  if shared:
    createDir(cache / "run-" & $getCurrentProcessId())
  result = start(home, testerExe, ["tquick", "--once"])

proc checkNextStart(shared, alone: Started) =
  ## Both were started on empty object files.
  let (o, code) = finish(shared)
  doAssert code == 1 and "FAIL   tquick" in o,
    "object files were removed while another tester lives:\n" & o
  let (mended, mendedCode) = finish(alone)
  doAssert mendedCode == 0, "empty object files were kept:\n" & mended

proc checkEnds(s: Started) =
  ## `s` ran treads.nim and tcrash.nim, with more GB to leave alone than there are.
  let (o, code) = finish(s)
  doAssert "PASS   treads" in o, "a file that reads its input:\n" & o
  doAssert code == 1 and "FAIL   tcrash (signal 11, log " in o,
    "exit " & $code & ":\n" & o

proc checkMemory(s: Started) =
  ## `s` ran the four tmem files with memory for two and a half.
  let (o, code) = finish(s)
  doAssert code == 0, o
  let most = toSeq(walkFiles(s.home / "state" / "tmem*")).mapIt(parseInt(readFile(it)))
  doAssert most.len == 4 and most.max == 2, "files at once, as each saw it: " & $most

proc checkNohup(s: Started) =
  ## `s` was started with SIGHUP ignored and runs twaits.nim.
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

proc checkAll() =
  ## The testers work side by side: most of their time they wait for the compiler.
  checkWrapper()
  checkReserve()
  writeFile(
    fx / "meminfo", "MemAvailable: " & $(6 * 1024 * 1024 + 1250 * 1024) & " kB\n"
  )
  let
    early = start(
      fx / "early", testerExe, ["tquick", "--once"], extra = {"FX_MOMENT": "early"}
    )
    late =
      start(fx / "late", testerExe, ["tquick", "--once"], extra = {"FX_MOMENT": "late"})
    ends = start(
      fx / "ends",
      testerExe,
      ["treads", "tcrash", "--once", "--timeout:60"],
      extra = {"NIM_DEV_MIN_GB": $int.high},
    )
    memory = start(
      fx / "memory",
      testerExe,
      ["tmem1", "tmem2", "tmem3", "tmem4", "--once", "--jobs:4"],
      extra = {"FX_MEMINFO": fx / "meminfo"},
    )
    forgets = start(
      fx / "forgets", testerExe, ["tquick", "--once"], extra = {"FX_MOMENT": "forgets"}
    )
    quick = start(fx / "alone", testerExe, ["tquick", "--once"])
    term = start(
      fx / "term",
      testerExe,
      ["thang", "tcalm", "--once", "--jobs:2"],
      extra = {"NIM_DEV_MIN_GB": "0"},
    )
    hangup = start(fx / "hangup", testerExe, ["tcalm", "--once"])
    nohup = start(
      fx / "nohup",
      "/bin/sh",
      ["-c", "trap '' HUP; exec \"$@\"", "sh", testerExe, "twaits", "--once"],
    )
    interrupted = start(fx / "interrupted", testerExe, ["tcompile", "--once"])
    nested = start(fx / "nested", testerExe, ["tnested", "--once"])
    byHand = start(
      fx / "byhand",
      getCurrentCompilerExe(),
      [
        "c",
        "-r",
        "--skipParentCfg",
        "--hints:off",
        "--warnings:off",
        "-o:" & fx / "byhand" / "tester",
        tests / "tester.nim",
        "thang",
        "--once",
      ],
      leads = true,
    )
    task = start(
      fx / "task",
      getCurrentCompilerExe(),
      ["--skipParentCfg", "test", "thang"],
      leads = true,
    )
  let waiting = early.pidIn("early")
  discard posix.kill(early.p.processID.Pid, SIGTERM)
  checkStopped(early, 15, 143, [waiting])

  let (first, firstCode) = finish(quick)
  doAssert firstCode == 0, first
  copyDir(fx / "alone", fx / "shared")
  let shared = startOnHalfObjects(fx / "shared", shared = true)
  let alone = startOnHalfObjects(fx / "alone", shared = false)

  let compiler = interrupted.pidIn("compiler")
  let (half, whole) = interrupted.plant("tcompile")
  writeFile(interrupted.home / "state" / "planted", half)
  discard posix.kill(interrupted.p.processID.Pid, SIGINT)
  checkStopped(interrupted, 2, 130, [compiler])
  doAssert not fileExists(interrupted.home / "state" / "removed-first"),
    "the temporary directories were removed before the empty object files"
  doAssert not fileExists(half), "an ended compile's empty object file was kept"
  doAssert fileExists(whole), "a full object file was removed"

  let taskPids = [task.pidIn("hang"), task.pidIn("deaf")]
  # Only now: the task before it has built the tester that both use.
  let release = start(
    fx / "release", getCurrentCompilerExe(), ["--skipParentCfg", "testRelease", "thang"]
  )
  discard posix.kill(-task.p.processID.Pid, SIGINT)
  let running = [term.pidIn("hang"), term.pidIn("deaf"), term.pidIn("calm")]
  discard posix.kill(term.p.processID.Pid, SIGTERM)
  let inner = nested.pidIn("calm")
  discard posix.kill(nested.p.processID.Pid, SIGTERM)
  let handPids = [byHand.pidIn("hang"), byHand.pidIn("deaf")]
  discard posix.kill(-byHand.p.processID.Pid, SIGINT)
  checkStopped(late, 15, 143, [])
  checkStopped(term, 15, 143, running)
  doAssert not fileExists(term.home / "state" / "killed-over"),
    "SIGKILL went to a group that was over"
  let calm = hangup.pidIn("calm")
  discard posix.kill(hangup.p.processID.Pid, SIGHUP)
  checkStopped(hangup, 1, 129, [calm])
  checkNohup(nohup)
  checkStopped(nested, 15, 143, [inner])
  checkStopped(byHand, 2, 1, handPids)
  checkStopped(task, 2, 1, taskPids)
  let releasePids = [release.pidIn("hang"), release.pidIn("deaf")]
  discard posix.kill(release.pidIn("tester").Pid, SIGTERM)
  checkStopped(release, 15, 1, releasePids)
  checkNextStart(shared, alone)
  let (forgotten, forgottenCode) = finish(forgets)
  doAssert forgottenCode == 1 and "FAIL   tquick" in forgotten,
    "a file that was not run (exit " & $forgottenCode & "):\n" & forgotten
  checkEnds(ends)
  checkMemory(memory)

proc main() =
  for sig in [SIGHUP, SIGINT, SIGTERM]:
    discard posix.signal(sig, endGroups)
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
