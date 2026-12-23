# FGS demo teardown fix — SemanticsHandle race

Issue: #153 (model downloads) board row
`storycam-fgs-semantics-teardown-fix-153`; the FGS demo leg is the
next-cut gate for lever43–45. Design decision: #153 comment
7992893911.

## Failure

Run 51311582843 (head a57eafe, lever45), both attempts: record leg
succeeded ("No speech detected"), burn leg succeeded ("Captions
ready", 2,141,907 B output), then teardown threw
"A SemanticsHandle was active at the end of the test"
(`WidgetTester._verifySemanticsHandlesWereDisposed`).

## Root cause

Not app code. The host recorder (`tools/fgs_demo_record.py`) runs
`adb shell uiautomator dump` inside every `shade_show` to find the
notification expand chevron. UiAutomator binds an accessibility
service; Android enables Flutter semantics; the framework holds a
`SemanticsHandle` (`SemanticsBinding._handleSemanticsEnabledChanged`)
until the platform disables semantics. flutter_test records the
outstanding-handle count before the test body and fails teardown if
the count grew, so semantics still enabled at test end reads as a
leaked handle.

With the speech model pre-staged, both jobs now finish fast and the
recorder's beats overlap test teardown. Attempt 2 timeline: burn
already "Captions ready" at the 11:40:53 dump; recorder backgrounded
the app 11:41:01, dumped again ~11:41:05–08; test final evidence
11:41:06; teardown assertion 11:41:06.697. On ce30bbe (lever44) the
beats finished earlier and semantics had disabled by teardown —
lever45 shifted timing, the race is the defect.

Second race, same leg: recorder `saw_terminal=False` although
"Captions ready" was present, because its finish condition also
required no `strict_progress` match in the `dumpsys notification`
text, and progress text lingered in the dump after the job ended.
The workflow evidence gate
(`saw_progress=True backgrounded=True saw_terminal=True`) would have
failed next even if the test had passed.

## Fix

- `integration_test/fgs_demo_test.dart`: after the final dwell,
  bounded wait (180 s, pumping) for the platform semantics flag
  (`platformDispatcher.semanticsEnabled`) to stay false for a
  sustained 15 s; evidence records `semanticsWaitSeconds` and
  `platformSemanticsEnabledAtEnd`. The wait keys on the platform
  flag, not `SemanticsBinding.semanticsEnabled`: `testWidgets`
  holds its own `ensureSemantics()` handle for the whole body
  (`semanticsEnabled` defaults true), so the binding flag can never
  read false inside the test (Stage 4 FAIL on PR #245 head 6415b8c,
  comment 7993043945). The sustained window stops a between-beats
  toggle-off from exiting the wait before the recorder's
  terminal-beat dump re-enables semantics inside the teardown
  window. The external accessibility client is legitimate (it films
  the shade); the test lets it release instead of racing it. If it
  never releases, the teardown assertion still fires and the
  evidence says why.
- `tools/fgs_demo_record.py`: "Captions ready" alone proves burn
  completion (terminal posts only on completion), so the terminal
  beat and the stop-file final poll no longer require absence of
  `strict_progress` text. Beat ordering unchanged: burn beats are
  checked before terminal in the same poll.

`background_job_test.dart` needs no guard: no host
recorder/uiautomator client runs beside it.

## Guard for future levers

Any host-side `uiautomator` use beside a flutter_test integration
test enables semantics in the app under test. The test must wait for
semantics to disable before returning, or the teardown verification
will flake whenever the last dump lands near test end. Recorder
finish conditions must key on terminal-notification presence, not on
absence of progress text in a notification dump.
