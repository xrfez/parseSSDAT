## Test runner: compiles and runs every `tests/t*.nim` in its own process, several
## at a time, so a crash or leftover state in one file cannot reach another and a
## failure names its file. Works the same on Linux and Windows (no shell tools).
##
##   nim test [names [options]]
##   nim c -r tests/tester.nim [names] [options]
##
## `nim test`, `nim testRelease` and `nim asan` take options only after a name: nim refuses
## an option it does not know when no name stands before it. For every file with an option,
## use the second form.
##
## A name is that of a tests/t*.nim file; any other is an argument error. A named file that an
## option or its own mark leaves out is printed as SKIP with the reason.
##
## Options:
##   --jobs:N          parallel files (default: half the cores)
##   --timeout:S       seconds before a file counts as hung (default 300)
##   --flags:'...'     extra compiler flags for every file (e.g. sanitizers; never -r), also
##                     given to the tests as NIM_TEST_FLAGS (read it with parseCmdLine);
##                     split like a command line, so a quoted value keeps its spaces:
##                     --flags:'--path:"dir with space"'; given twice, both count
##   --no-display      leave out files marked `## Needs display`
##   --no-timing       leave out files marked `## Runs alone` (timing-sensitive)
##   --only-timing     run only those
##   --once            no second try for a failing file
##   --compile-only    compile every file, run none (a changed signature must not leave a
##                     test that no longer builds)
##   --check-args      check the names and options, then stop: exit 0, or 2 with the reason
##
## NIM_DEV_MIN_GB (default 6): while the machine has fewer GB of memory available, no file is
## started beside a running one. Only where /proc/meminfo exists.
##
## A file's first comment lines can say:
##   ## Needs display: <why>     a window or GL context; under Xvfb when it exists
##   ## Runs alone: <why>        measures time: run after the others, one at a time
##   ## Not on Windows: <why>    POSIX-only (sockets, signals, modes): skipped on Windows
## A file is reported as timed out only when the tester killed it: a file that exits 124
## itself is reported as "exit 124".
## Every compile and every run of a file gets its own empty temporary directory (TMPDIR,
## TMP, TEMP, so getTempDir() returns it), removed when the tester ends: two files, a retry,
## or two testers at once never share temporary files. Programs, compiler caches and logs
## are kept in a folder per checkout and --flags value, under XDG_CACHE_HOME when it is set:
## neither two checkouts nor a release and a danger run ever use each other's. In it each run
## has a folder of its own, `run-<the tester's process id>`, for its programs and logs, so two
## runs in one checkout never touch each other's; the compiler caches they share. The programs
## are removed when the tester ends. The logs stay for whoever reads the report, until a later
## run with the same --flags starts: it removes the folders of runs whose tester is gone.
## A temporary directory, program or old run's folder that cannot be removed is named in one
## line before the report.
## Ctrl-C ends the tester but not a test already running. The run's temporary directories then
## stay, and its programs until that later run.
## The tester's own compiler cache is bin/tester-cache in the checkout (tests/tester.nims);
## `nim test` and the other tasks use bin/tester-task-cache.
## A failing file is run once more; if it then passes it is reported FLAKY (a bug
## to chase, not noise). The failing run's log is kept as `<name>.fail.log` and its
## end is printed with either verdict. Prints "N of M passed, K FAILED, F flaky" and exits 1 on
## any failure, 2 when the arguments match no test (a run that tested nothing is a
## failure). When every file passed, no test was named and none of --no-display, --no-timing
## and --only-timing was given, the last line is "All test files completed.", which scripts read.

import std/[algorithm, hashes, os, osproc, parseopt, sequtils, strtabs, strutils, times]
when defined(windows):
  import std/[streams, winlean]
else:
  import std/posix

const project = "parseSSDAT" ## names the cache and temporary folders

type
  Test = object
    name, file: string
    log, failLog, compileLog: string
      ## failLog: the first run's log, when there was a second
    display, alone, notWindows: bool

  Running = object
    idx: int
    p: Process
    started: float

  Outcome = object
    code: int ## the exit code (124 for a hung file, as timeout(1) says)
    hung: bool
      ## killed by --timeout: kept apart from the code, which a file can also exit with

proc header(f: string): tuple[display, alone, notWindows: bool] =
  for line in lines(f):
    if not line.startsWith("##"):
      break
    let l = line.toLowerAscii
    if l.startsWith("## needs display"):
      result.display = true
    if l.startsWith("## runs alone"):
      result.alone = true
    if l.startsWith("## not on windows"):
      result.notWindows = true

proc splitFlags(s: string): seq[string] =
  ## --flags split like a command line: whitespace separates words except inside '...' or
  ## "..." (anywhere in a word: --path:"a b" is one word), and the quotes are dropped.
  ## Backslashes are kept as they are, so Windows paths pass unchanged.
  var word = ""
  var inWord = false
  var quote = '\0'
  for ch in s:
    if quote != '\0':
      if ch == quote:
        quote = '\0'
      else:
        word.add ch
    elif ch in {'\'', '"'}:
      quote = ch
      inWord = true
    elif ch in Whitespace:
      if inWord:
        result.add word
      word = ""
      inWord = false
    else:
      word.add ch
      inWord = true
  if inWord:
    result.add word

proc wholeNumber(key, val: string): int =
  ## An option's value as a whole number of 0 or more, else the argument error (exit 2).
  try:
    result = parseInt(val)
  except ValueError:
    quit "tester: --" & key & " needs a whole number, not '" & val & "'", 2
  if result < 0:
    quit "tester: --" & key & " needs 0 or more, not " & val, 2

proc isOver(pid: int): bool =
  ## Whether no process has the id `pid`. False when the system does not say so for certain, as
  ## for a process of another user that may not be asked about.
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

proc runFolder(cache: string, pid: int): string =
  ## Where the tester with the process id `pid` keeps its programs and logs.
  cache / "run-" & $pid

proc oldRuns(cache: string): seq[string] =
  ## The run folders in `cache` whose tester is gone. One with this tester's own process id is
  ## an earlier tester's that had the same id.
  for kind, dir in walkDir(cache):
    let name = dir.lastPathPart
    if kind == pcDir and name.startsWith("run-"):
      let pid =
        try:
          parseInt(name["run-".len .. ^1])
        except ValueError:
          0
      if pid in 1 .. int32.high.int and (pid == getCurrentProcessId() or pid.isOver):
        result.add dir

proc cleanUp(dirs, programs: seq[string]) =
  ## Removes what this run or an old one made. What cannot be removed (on Windows a file that a
  ## process still holds open) is named and left behind: it must not cost the report.
  for d in dirs:
    try:
      removeDir(d)
    except OSError as e:
      echo "LEFT   ", d, " (", e.msg.splitLines[0], ")"
  for p in programs:
    try:
      removeFile(p)
    except OSError as e:
      echo "LEFT   ", p, " (", e.msg.splitLines[0], ")"

proc execMode() =
  ## tester --exec <log> <exe> [args]: run exe, its output (stdout and stderr) to log, and exit
  ## with its exit code. On POSIX it first leads a new process group, so a timeout can kill
  ## the whole tree (xvfb-run, Xvfb, the test).
  when not defined(windows):
    discard setsid()
  let log = paramStr(2)
  var args: seq[string]
  for i in 4 .. paramCount():
    args.add paramStr(i)
  let f = open(log, fmWrite)
  let p = startProcess(paramStr(3), args = args, options = {poStdErrToStdOut})
  # Written as it arrives (read() returns what is there), so a test killed for hanging still
  # leaves what it printed before it hung.
  var buf = newString(4096)
  while true:
    let n =
      when defined(windows):
        p.outputStream.readData(buf[0].addr, buf.len)
      else:
        posix.read(p.outputHandle.cint, buf[0].addr, buf.len)
    if n <= 0:
      break
    f.write buf[0 ..< n]
    f.flushFile
  let code = p.waitForExit
  p.close
  f.close
  quit code

proc main() =
  if paramCount() >= 3 and paramStr(1) == "--exec":
    execMode()
  var
    jobs = max(1, countProcessors() div 2)
    flags = ""
    timeout = 300
    noDisplay, noTiming, onlyTiming, once, compileOnly, checkArgs = false
    names: seq[string]
  for kind, key, val in getopt():
    case kind
    of cmdLongOption, cmdShortOption:
      case key
      of "jobs", "j":
        jobs = max(1, wholeNumber(key, val))
      of "flags":
        # In the order given: `nim testRelease` and `nim asan` put theirs last.
        flags = strip(flags & " " & val)
      of "timeout":
        timeout = wholeNumber(key, val)
      of "no-display":
        noDisplay = true
      of "no-timing":
        noTiming = true
      of "only-timing":
        onlyTiming = true
      of "once":
        once = true
      of "compile-only":
        compileOnly = true
      of "check-args":
        checkArgs = true
      else:
        quit "tester: unknown option --" & key, 2
    of cmdArgument:
      names.add key.extractFilename.changeFileExt("")
    of cmdEnd:
      discard

  # The tester runs the tests itself (under its timeout, never during --compile-only).
  for f in flags.splitFlags:
    if f in ["-r", "--run", "--r"] or f.startsWith("--run:") or f.startsWith("-r:"):
      quit "tester: --flags must not contain " & f & ": the tester runs the tests itself",
        2
  # Tests that build something themselves build it the same way. Quoted again word by word:
  # parseCmdLine does not know a quote inside a word (--path:"a b").
  putEnv("NIM_TEST_FLAGS", flags.splitFlags.quoteShellCommand)

  let
    dir = currentSourcePath().parentDir
    # Two checkouts with one cache folder would compile over and run each other's programs.
    runTag = hash(dir & "\n" & flags).toHex
    cache =
      getEnv("XDG_CACHE_HOME", getTempDir()) / "nim" / (project & "-tests-" & runTag)
    runDir = runFolder(cache, getCurrentProcessId())
    nim = getCurrentCompilerExe()
    xvfb =
      when defined(windows):
        ""
      else:
        findExe("xvfb-run")
  var tests: seq[Test]
  for f in walkFiles(dir / "t*.nim"):
    let n = f.extractFilename.changeFileExt("")
    if n == "tester" or (names.len > 0 and n notin names):
      continue
    let h = header(f)
    tests.add Test(
      name: n,
      file: f,
      log: runDir / n & ".log",
      failLog: runDir / n & ".fail.log",
      compileLog: runDir / n & ".compile.log",
      display: h.display,
      alone: h.alone,
      notWindows: h.notWindows,
    )
  tests.sort(
    proc(a, b: Test): int =
      cmp(a.name, b.name)
  )
  for n in names:
    if not tests.anyIt(it.name == n):
      quit "tester: no test named " & n, 2

  proc leftOutBy(t: Test): string =
    ## The option or mark that keeps `t` out of this run, "" when none does.
    if defined(windows) and t.notWindows:
      "Not on Windows"
    elif noDisplay and t.display:
      "--no-display"
    elif noTiming and t.alone:
      "--no-timing"
    elif onlyTiming and not t.alone:
      "--only-timing"
    else:
      ""

  if names.len > 0:
    for t in tests:
      if t.leftOutBy.len > 0:
        echo "SKIP   ", t.name, " (", t.leftOutBy, ")"
  tests.keepItIf(it.leftOutBy.len == 0)
  if tests.len == 0:
    quit "tester: no tests to run (check the names and filters)", 2
  if checkArgs:
    quit 0

  # Not before --check-args has left: `nim test` asks with it after a failed run, whose logs
  # are still to be read.
  cleanUp(oldRuns(cache), @[])
  createDir(runDir)
  var tmpDirs: seq[string]

  proc wrapped(log, exe: string, args: seq[string], tmp = ""): Process =
    # This program again, in --exec mode: it runs exe and saves its output to log, so this
    # loop holds no pipes and never blocks on a test's output.
    let env = newStringTable(modeCaseSensitive)
    for k, v in envPairs():
      if k != "WAYLAND_DISPLAY":
        env[k] = v
    if tmp.len > 0:
      for k in ["TMPDIR", "TMP", "TEMP"]:
        env[k] = tmp
    startProcess(
      getAppFilename(),
      args = @["--exec", log, exe] & args,
      env = env,
      options = {poParentStreams},
    )

  proc binary(t: Test): string =
    # The process id in the file's name too: the compiler names its build list in the shared
    # cache for it, and refuses a list that another run has written for its own program.
    runDir / (t.name & "-" & $getCurrentProcessId()).addFileExt(ExeExt)

  proc freshTmp(t: Test): string =
    # This tester's pid and a count: unique between files, compiles, retries and testers.
    result =
      getTempDir() / project & "-" & t.name & "-" & $getCurrentProcessId() & "-" &
      $tmpDirs.len
    removeDir(result)
    createDir(result)
    tmpDirs.add result

  proc compile(t: Test): Process =
    var args = @[
      "c",
      "--hints:off",
      "--warnings:off",
      "--nimcache:" & cache / t.name,
      "-o:" & t.binary,
    ]
    for f in flags.splitFlags:
      args.add f
    args.add t.file
    wrapped(t.compileLog, nim, args, freshTmp(t))

  proc run(t: Test): Process =
    let tmp = freshTmp(t)
    if t.display and xvfb.len > 0:
      # Its own virtual display; no WAYLAND_DISPLAY, so no window reaches a desktop.
      wrapped(t.log, xvfb, @["-a", "-s", "-screen 0 1920x1080x24", t.binary], tmp)
    else:
      wrapped(t.log, t.binary, @[], tmp)

  proc killTree(p: Process): bool =
    ## Kills p and everything it started; true when p is gone. Never waits without a limit: a
    ## process that cannot be stopped is left behind (and reported), not waited for.
    when defined(windows):
      # taskkill as a program, not through a shell: its arguments only.
      var ok = false
      try:
        let tk = startProcess(
          "taskkill",
          args = ["/T", "/F", "/PID", $p.processID],
          options = {poUsePath, poStdErrToStdOut},
        )
        ok = tk.waitForExit(10_000) == 0
        tk.close
      except OSError:
        discard
      if not ok:
        p.kill # the --exec wrapper at least
    else:
      if posix.kill(-p.processID.Pid, SIGKILL) != 0: # --exec mode leads its own group
        p.kill
    discard p.waitForExit(10_000)
    not p.running

  proc shortOfMemory(): bool =
    ## Less than 6 GB (NIM_DEV_MIN_GB) available on the machine. False where /proc/meminfo is not there.
    try:
      for line in lines("/proc/meminfo"):
        if line.startsWith("MemAvailable:"):
          let least = parseInt(getEnv("NIM_DEV_MIN_GB", "6"))
          return parseInt(line.splitWhitespace[1]) < least * 1024 * 1024
    except IOError, ValueError:
      discard

  # Runs `step` for each index, `parallel` at a time; `limit` seconds each (0: none).
  proc runAll(
      idxs: seq[int], parallel: int, step: proc(t: Test): Process, limit: int
  ): seq[Outcome] =
    result = newSeq[Outcome](tests.len)
    var queue = idxs
    var running: seq[Running]
    while queue.len > 0 or running.len > 0:
      # Short of memory: one at a time, so that several testers at once cannot fill the machine.
      while queue.len > 0 and running.len < parallel and
          (running.len == 0 or not shortOfMemory()):
        let i = queue[0]
        queue.delete(0)
        running.add Running(idx: i, p: step(tests[i]), started: epochTime())
      var k = 0
      while k < running.len:
        let r = running[k]
        if not r.p.running:
          result[r.idx] = Outcome(code: r.p.peekExitCode)
          r.p.close
          running.delete(k)
          continue
        if limit > 0 and epochTime() - r.started > limit.float:
          let gone = r.p.killTree
          let f = open(tests[r.idx].log, fmAppend)
          f.write "\n(timed out after " & $limit & "s" & (
            if gone: ")\n"
            else: "; it could not be stopped: pid " & $r.p.processID & " left)\n"
          )
          f.close
          r.p.close
          result[r.idx] = Outcome(code: 124, hung: true)
          running.delete(k)
          continue
        inc k
      sleep(50)

  # Compile everything first (the timeout is for running, not compiling); a file that does
  # not compile fails with the compiler's output as its log.
  proc test(idxs: seq[int], parallel: int): seq[Outcome] =
    result = runAll(idxs, parallel, compile, 0)
    var ok: seq[int]
    for i in idxs:
      if result[i].code == 0:
        ok.add i
      else:
        copyFile(tests[i].compileLog, tests[i].log)
    if compileOnly:
      return
    let ran = runAll(ok, parallel, run, timeout)
    for i in ok:
      result[i] = ran[i]

  # Display tests share one desktop when there is no Xvfb: they run one at a time.
  var normal, serial: seq[int]
  for i, t in tests:
    if t.alone or (t.display and xvfb.len == 0):
      serial.add i
    else:
      normal.add i
  let t0 = epochTime()
  var codes = test(normal, jobs)
  let serialCodes = test(serial, 1)
  for i in serial:
    codes[i] = serialCodes[i]

  var failed, flaky: seq[int]
  for i, c in codes:
    if c.code != 0 or c.hung:
      failed.add i
  let first = codes # the first run's codes; a retry overwrites `codes` for failed files
  if failed.len > 0 and not once and not compileOnly:
    for i in failed:
      moveFile(tests[i].log, tests[i].failLog) # the retry rewrites the log
    let again = test(failed, 1)
    var still: seq[int]
    for i in failed:
      codes[i] = again[i]
      if again[i].code == 0 and not again[i].hung:
        flaky.add i
      else:
        still.add i
    failed = still
  cleanUp(tmpDirs, tests.mapIt(it.binary))

  proc why(o: Outcome): string =
    if o.hung:
      "timed out after " & $timeout & "s"
    else:
      "exit " & $o.code

  proc tail(log: string) =
    let lines = readFile(log).strip.splitLines
    for l in lines[max(0, lines.len - 20) .. ^1]:
      echo "       ", l

  for i, t in tests:
    if i in failed:
      echo "FAIL   ", t.name, " (", why(codes[i]), ", log ", t.log, ")"
      tail t.log
      if fileExists(t.failLog):
        echo "       first run: ", why(first[i]), ", log ", t.failLog
    elif i in flaky:
      echo "FLAKY  ",
        t.name,
        " (first run ",
        why(first[i]),
        ", log ",
        t.failLog,
        "; passed on retry, log ",
        t.log,
        ")"
      tail t.failLog
    else:
      echo (if compileOnly: "BUILT  " else: "PASS   "), t.name
  if compileOnly:
    echo tests.len - failed.len,
      " of ",
      tests.len,
      " compiled, ",
      failed.len,
      " FAILED (",
      formatFloat(epochTime() - t0, ffDecimal, 1),
      "s; nothing was run)"
    quit(if failed.len > 0: 1 else: 0)
  echo tests.len - failed.len - flaky.len,
    " of ",
    tests.len,
    " passed, ",
    failed.len,
    " FAILED, ",
    flaky.len,
    " flaky (",
    formatFloat(epochTime() - t0, ffDecimal, 1),
    "s)"
  if failed.len > 0:
    quit 1
  if names.len == 0 and not (noDisplay or noTiming or onlyTiming):
    echo "All test files completed."

main()
