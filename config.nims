# Build configuration and tasks of parseSSDAT.
import std/os

switch("outdir", "bin")

# The package itself is on the path for every build under this folder, whatever
# nim.cfg holds: a dependency fetch rewrites nim.cfg and may drop a path line there.
switch("path", thisDir() / "src")

proc namesAfter(task: string): string =
  ## Everything after the word `task` on the command line: test names and options for the tester.
  var seen = false
  for i in 1 .. paramCount():
    if seen:
      result.add " " & quoteShell(paramStr(i))
    elif paramStr(i) == task:
      seen = true

proc runTests(args: string) =
  ## Builds and runs tests/tester.nim with `args`. Exits as the tester does: 1 when a file
  ## failed, 2 when the arguments are wrong.
  # A program and a compiler cache of the tasks' own, in this checkout: neither a build of the
  # tester by hand nor another checkout touches them.
  let exe = "bin" / "tester-task".addFileExt(ExeExt)
  let cache = "bin" / "tester-task-cache"
  # nimBetterRun: an unchanged tester is not linked again, which would pull the program out
  # from under another `nim test` that is running it.
  selfExec "c -d:nimBetterRun --hints:off --warnings:off --nimcache:" & cache & " -o:" & exe &
    " tests/tester.nim"
  try:
    exec exe & args
  except OSError:
    # `exec` does not tell the exit code, so the tester is asked about the arguments.
    let badArgs = gorgeEx(exe & args & " --check-args").exitCode == 2
    quit(if badArgs: 2 else: 1)

task test, "Run the tests: every tests/t*.nim, in parallel (names narrow it)":
  runTests namesAfter("test")

task testRelease, "Run the tests in -d:release and -d:danger builds (names narrow it)":
  # The task's own --flags come last, here and in `asan`: for the compiler a later flag wins.
  let names = namesAfter("testRelease")
  runTests names & " --flags:-d:release"
  runTests names & " --flags:-d:danger"

task asan, "Run the tests under AddressSanitizer (clang; names narrow it)":
  runTests namesAfter("asan") & " " & quoteShell("--flags:--cc:clang -d:useMalloc -d:noSignalHandler " &
    "--debugger:native --passC:-fsanitize=address --passC:-fno-omit-frame-pointer " &
    "--passL:-fsanitize=address")

task fmt, "Format every Nim file with nph (only when no one is editing them)":
  selfExec "r --hints:off --warnings:off tests/tformat.nim --write"

task bench, "Files per second and MB/s of the decoder on synthetic files (release build)":
  ## `nim c -d:release -r bench/bench.nim <folder>` runs it over your own files.
  selfExec "c -d:release -r --hints:off --warnings:off bench/bench.nim"

task docs, "Generate HTML documentation into htmldocs/":
  selfExec "doc --project --outdir:htmldocs src/parseSSDAT.nim"

const depsTool = "r --hints:off --warnings:off tools/deps.nim "

task depsStatus, "Show each locked dependency: locked vs checked-out commit":
  selfExec depsTool & "status"

task depsSync, "Check out every dependency at its locked commit (no Atlas)":
  selfExec depsTool & "sync"

task depsCheck, "Verify atlas.lock, nim.cfg and deps/ agree":
  selfExec depsTool & "check"
