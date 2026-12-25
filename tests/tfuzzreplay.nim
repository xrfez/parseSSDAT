## Builds the fuzz target tests/fuzz/fuzzparse.nim without libFuzzer and lets it replay its
## synthetic inputs, so that it cannot stop compiling, or fail on them, unnoticed. The
## compiler flags of the test run (NIM_TEST_FLAGS) apply to it too.
##
## Seen to fail: with an undeclared name in the target (the build), and with `quit 3` at the
## end of its replay (the run).

import std/[os, osproc, tempfiles]

proc run(exe: string, args: openArray[string]): int =
  ## Runs `exe`, its output going to this program's own, and returns its exit code.
  let p = startProcess(exe, args = args, options = {poParentStreams})
  result = p.waitForExit
  p.close

proc main() =
  let
    tests = currentSourcePath().parentDir
    tmp = createTempDir("ssdat-fuzzreplay-", "")
    exe = tmp / "fuzzparse".addFileExt(ExeExt)
  try:
    # The path to `src` is given here: tests/config.nims does not reach tests/fuzz/.
    let args =
      @["c", "--hints:off", "--warnings:off"] & parseCmdLine(getEnv("NIM_TEST_FLAGS")) &
      @[
        "-d:fuzzStandalone",
        "--panics:on",
        "--path:" & tests.parentDir / "src",
        "--nimcache:" & tmp / "nimcache",
        "-o:" & exe,
        tests / "fuzz" / "fuzzparse.nim",
      ]
    let built = run(getCurrentCompilerExe(), args)
    doAssert built == 0, "fuzzparse.nim does not compile: exit " & $built
    let replayed = run(exe, [])
    doAssert replayed == 0, "the replay failed: exit " & $replayed
  finally:
    removeDir(tmp)

main()
