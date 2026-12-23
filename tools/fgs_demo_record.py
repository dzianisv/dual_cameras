#!/usr/bin/env python3
"""Host-side screen recorder + notification-shade choreography for the
StoryCam FGS demo video (issue #155).

Runs on the CI runner next to .github/workflows/emulator-fgs-demo-video.yml
while integration_test/fgs_demo_test.dart drives the app. The demo must
show the dataSync foreground service doing its job, so this script:

  1. Screen-records the emulator in rotating segments
     (adb shell screenrecord, 120 s each — under the 180 s cap) and
     pulls each segment to ./fgs-segments/.
  2. Polls `dumpsys notification` for the caption-job progress
     notification ("Adding captions"). When it first appears: expand
     the notification shade for 7 s (progress bar + Stop action on
     camera), collapse, press HOME (user leaves the app), expand the
     shade over the launcher for 7 s (the FGS notification persists
     with the app backgrounded — the core of the declaration), then
     relaunch the app.
  3. Terminal notifications: the demo runs TWO jobs (record leg,
     then the speech-fixture burn leg), and each posts its own
     terminal notification (distinct ids, CaptionJobNotifications
     terminalId). The record leg's silent emulator take ends in
     "No speech detected" — film that shade, but do NOT finish:
     finishing on the first terminal would stop the recording
     before the burn leg completes. Finish only on the burn leg's
     completion: "Captions ready" present. ("Captions ready" can
     only be the burn leg's success — the terminal posts only on
     completion — so ready alone is the proof. An earlier revision
     also required no active progress record on the same poll;
     run 51311582843 proved progress text can linger in the
     `dumpsys notification` dump after the job ends, leaving
     saw_terminal False although both jobs succeeded. Another
     earlier revision required a progress-absent-then-present
     episode after the first terminal; run 48303855809 proved
     that window can fall entirely inside a shade_show block,
     leaving the terminal beat unarmed although the job
     completed.) Then expand the
     shade, relaunch, record 25 s more, stop. The backgrounded
     beat runs twice: once during the first progress episode and
     again during the burn leg's progress, so the declaration
     shows the FGS persisting over the launcher while the long
     burn job runs, not only during the short record leg.
  4. Captures a still (adb exec-out screencap) at every shade-expanded
     moment as frame-level evidence.
  5. Stops early when the workflow touches ./fgs-stop.txt, and writes
     ./fgs-recorder-done.txt on exit either way. Hard cap 90 min.

State is logged to stdout (the workflow redirects it to
fgs-recorder.log, uploaded with the artifact).
"""

import os
import re
import subprocess
import sys
import time

SEG_DIR = "fgs-segments"
STOP_FILE = "fgs-stop.txt"
DONE_FILE = "fgs-recorder-done.txt"
SEG_SECONDS = 120
MAX_SECONDS = 90 * 60
POLL_SECONDS = 3


def log(msg):
    print(f"[fgs-recorder {time.strftime('%H:%M:%S')}] {msg}", flush=True)


def adb(*args, timeout=30):
    try:
        r = subprocess.run(
            ["adb", *args], capture_output=True, text=True, timeout=timeout
        )
        return r.stdout or ""
    except Exception as e:  # adb hiccup: log and keep recording
        log(f"adb {args[0]} failed: {e}")
        return ""


def notifications_text():
    return adb("shell", "dumpsys", "notification", "--noredact", timeout=20)


def beat_flags(text):
    """(progress, strict_progress, ready, any_terminal) from a
    dumpsys notification dump.

    Titles are the production strings in CaptionJobNotifications.kt
    (progress setContentTitle "Adding captions"; terminal titles
    "Captions ready" / "No speech detected" / "Captioning failed").
    `progress` also matches the bare title substring, which the
    channel listing can carry once the "Adding captions" channel
    exists — fine for the shade beats (the channel is created by
    the first progress notification). `strict_progress` matches
    only an active progress record (its android.title extra or its
    "<stage> · <n>%" content text), so the finish condition can
    tell "job still running" from "channel exists, job done"."""
    progress = "Adding captions" in text
    strict_progress = ("android.title=Adding captions" in text) or bool(
        re.search(r"·\s*\d+%", text)
    )
    ready = "Captions ready" in text
    any_terminal = (
        ready or "No speech detected" in text or "Captioning failed" in text
    )
    return progress, strict_progress, ready, any_terminal


def screencap(name):
    path = os.path.join(SEG_DIR, name)
    try:
        with open(path, "wb") as f:
            subprocess.run(
                ["adb", "exec-out", "screencap", "-p"],
                stdout=f,
                stderr=subprocess.DEVNULL,
                timeout=20,
            )
        log(f"still {path} ({os.path.getsize(path)} bytes)")
    except Exception as e:
        log(f"screencap {name} failed: {e}")


def expand_caption_notification():
    """Tap the caption notification's expand chevron so its action
    row (Stop) is on camera. expand-notifications alone leaves the
    notification collapsed (run 48282735559 stills: progress bar
    visible, no Stop). Best-effort: locate the notification title
    in a uiautomator dump and tap the right edge of its bounds;
    any failure leaves the collapsed shade, which still films the
    progress bar."""
    adb("shell", "uiautomator", "dump", "/data/local/tmp/fgs-ui.xml", timeout=20)
    xml = adb("shell", "cat", "/data/local/tmp/fgs-ui.xml", timeout=20)
    for title in ("Adding captions", "Captions ready", "No speech detected"):
        m = re.search(
            r'text="' + re.escape(title) + r'"[^>]*bounds="\[(\d+),(\d+)\]\[(\d+),(\d+)\]"',
            xml,
        )
        if m:
            x2, y1, y2 = int(m.group(3)), int(m.group(2)), int(m.group(4))
            # The chevron sits at the notification's right edge,
            # level with the title row.
            adb("shell", "input", "tap", str(x2 - 30), str((y1 + y2) // 2))
            log(f"expanded '{title}' notification (tap {x2 - 30},{(y1 + y2) // 2})")
            time.sleep(1)
            return
    log("caption notification not found in UI dump; filming collapsed shade")


def shade_show(tag):
    adb("shell", "cmd", "statusbar", "expand-notifications")
    time.sleep(2)
    expand_caption_notification()
    screencap(f"still-{tag}.png")
    time.sleep(5)
    adb("shell", "cmd", "statusbar", "collapse")
    time.sleep(1)


def relaunch_app():
    adb(
        "shell",
        "monkey",
        "-p",
        "app.storycam",
        "-c",
        "android.intent.category.LAUNCHER",
        "1",
    )
    time.sleep(3)


class SegmentRecorder:
    def __init__(self):
        self.n = 0
        self.proc = None
        self.started = 0.0

    def start(self):
        self.n += 1
        remote = f"/data/local/tmp/fgs-seg-{self.n}.mp4"
        self.proc = subprocess.Popen(
            [
                "adb",
                "shell",
                "screenrecord",
                "--time-limit",
                str(SEG_SECONDS),
                "--bit-rate",
                "4000000",
                remote,
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        self.started = time.time()
        log(f"segment {self.n} recording -> {remote}")

    def _pull(self):
        remote = f"/data/local/tmp/fgs-seg-{self.n}.mp4"
        local = os.path.join(SEG_DIR, f"fgs-seg-{self.n}.mp4")
        adb("pull", remote, local, timeout=60)
        size = os.path.getsize(local) if os.path.exists(local) else 0
        log(f"segment {self.n} pulled ({size} bytes)")

    def rotate_if_due(self):
        if self.proc is None:
            self.start()
            return
        if self.proc.poll() is not None or time.time() - self.started > SEG_SECONDS + 10:
            time.sleep(2)  # let the file finalize
            self._pull()
            self.start()

    def stop(self):
        if self.proc is None:
            return
        # SIGINT finalizes the mp4; --time-limit expiry also finalizes.
        pid = adb("shell", "pidof", "screenrecord").strip().split()
        if pid:
            adb("shell", "kill", "-INT", pid[0])
            log(f"sent SIGINT to screenrecord pid {pid[0]}")
        try:
            self.proc.wait(timeout=20)
        except subprocess.TimeoutExpired:
            self.proc.kill()
        time.sleep(2)
        self._pull()
        self.proc = None


def main():
    os.makedirs(SEG_DIR, exist_ok=True)
    rec = SegmentRecorder()
    rec.start()
    t0 = time.time()
    saw_progress = False
    backgrounded = False
    saw_terminal = False
    terminal_at = None
    filmed_first_terminal = False
    burn_beats_done = False

    while time.time() - t0 < MAX_SECONDS:
        if os.path.exists(STOP_FILE):
            # One final poll before finishing: the workflow touches
            # the stop file right after the test exits, which can
            # land between the burn leg's terminal notification and
            # this loop's next poll — the beats must reflect the
            # final notification state, not the last poll's.
            progress, strict_progress, ready, any_terminal = beat_flags(
                notifications_text()
            )
            if progress:
                saw_progress = True
            # "Captions ready" posts only when the burn job completes,
            # so ready alone proves the terminal beat. Requiring no
            # strict_progress text as well raced the dump: progress
            # text can linger in `dumpsys notification` after the job
            # ends (run 51311582843: ready present, strict_progress
            # still true at the final poll, saw_terminal stayed False
            # although both jobs succeeded).
            if ready:
                saw_terminal = True
            log("stop file seen; finishing")
            break
        rec.rotate_if_due()
        progress, strict_progress, ready, any_terminal = beat_flags(
            notifications_text()
        )

        if progress and not saw_progress:
            saw_progress = True
            log("progress notification seen; showing shade in-app")
            time.sleep(4)  # let progress advance past 0%
            shade_show("progress-inapp")

        if progress and saw_progress and not backgrounded:
            backgrounded = True
            log("backgrounding app (HOME) with job running")
            adb("shell", "input", "keyevent", "3")  # HOME
            time.sleep(3)
            shade_show("progress-backgrounded")
            relaunch_app()
            log("app relaunched; job still running")

        # Two jobs run back to back. The first terminal (record
        # leg) is filmed but never finishes the recording — the
        # burn leg still has to run. Terminal notifications
        # persist (autoCancel, per-job ids), so the first
        # terminal's text stays in the dump during leg 2.
        if any_terminal and not filmed_first_terminal:
            filmed_first_terminal = True
            log("first terminal notification seen; showing shade")
            shade_show("terminal-first")
            relaunch_app()

        # Burn-leg beats: progress active after the first terminal
        # was filmed means the long burn job is running. Show its
        # progress shade in-app, then background the app again so
        # the declaration's core beat — FGS notification persisting
        # over the launcher — is filmed during the burn, not only
        # during the short record leg (run 48303855809's
        # backgrounded still caught the record leg's terminal).
        if (
            filmed_first_terminal
            and strict_progress
            and not burn_beats_done
        ):
            burn_beats_done = True
            log("burn-leg progress seen; showing shade in-app")
            time.sleep(4)
            shade_show("progress-inapp-burn")
            log("backgrounding app (HOME) with burn job running")
            adb("shell", "input", "keyevent", "3")  # HOME
            time.sleep(3)
            shade_show("progress-backgrounded-burn")
            relaunch_app()
            log("app relaunched; burn job still running")

        # Ready alone is the terminal proof (see stop-file poll):
        # strict_progress text can linger in the dump after the burn
        # job completes. Burn beats above are checked first in the
        # same poll, so the backgrounded-burn beat still films before
        # this terminal beat when both become true together.
        if ready and not saw_terminal:
            saw_terminal = True
            terminal_at = time.time()
            log("burn-leg terminal (Captions ready) seen; showing shade")
            shade_show("terminal")
            relaunch_app()

        if saw_terminal and time.time() - terminal_at > 25:
            log("post-completion dwell done; finishing")
            break

        time.sleep(POLL_SECONDS)

    rec.stop()
    with open(DONE_FILE, "w", encoding="utf-8") as f:
        f.write(
            f"saw_progress={saw_progress} backgrounded={backgrounded} "
            f"saw_terminal={saw_terminal} segments={rec.n}\n"
        )
    log(f"done: progress={saw_progress} backgrounded={backgrounded} "
        f"terminal={saw_terminal} segments={rec.n}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
