## With `-d:nimOrcStats` (tests/config.nims), every test is followed by a full
## cycle collection, and a test that left a reference cycle behind is named.
## Ed avoids cycles so it can run under `--mm:arc`, where they leak.
import std/unittest
import ed

when defined(nimOrcStats) and defined(gcOrc):
  type CycleFormatter = ref object of OutputFormatter
    seen: int
    tests: seq[string]

  let formatter = CycleFormatter()

  method testEnded(self: CycleFormatter, result: TestResult) =
    GC_fullCollect()
    let freed = GC_orcStats().freedCyclicObjects
    if freed > self.seen:
      self.tests.add result.testName & " (" & $(freed - self.seen) & " objects)"
      self.seen = freed

  # Registering any formatter skips the default one, so add it back.
  add_output_formatter(default_console_formatter())
  add_output_formatter(formatter)

proc check_cycles*() =
  ## Fail the run if any test left a cycle. `-d:nimOrcLeakDetector` prints
  ## where each object was allocated.
  when defined(nimOrcStats) and defined(gcOrc):
    # What's still in the thread's context lives as long as it does.
    Ed.thread_ctx.destroy
    GC_fullCollect()
    let freed = GC_orcStats().freedCyclicObjects
    if freed > formatter.seen:
      formatter.tests.add "(left in the thread context) (" &
        $(freed - formatter.seen) & " objects)"
    if formatter.tests.len > 0:
      echo "\nReference cycles, which leak under --mm:arc:"
      for test in formatter.tests:
        echo "  ", test
      quit 1
