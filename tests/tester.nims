import std/os

# The compiler cache of the test runner lies in its own checkout, however it is built: in the
# user's shared cache two checkouts would link each other's objects. A --nimcache on the
# command line wins. ($projectDir is not the project's folder while its own .nims file runs.)
switch("nimcache", thisDir().parentDir / "bin" / "tester-cache")
