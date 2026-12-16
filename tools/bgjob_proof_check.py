#!/usr/bin/env python3
"""Evidence checks for the emulator background-job proof (issue #139).

Used by .github/workflows/emulator-bgjob-proof.yml after the
integration test (integration_test/background_job_test.dart) writes
bgjob-proof.json. Kept as a committed tool (like tools/longrec_check.py)
so every emulator-script line stays a single self-contained command —
android-emulator-runner runs each script line as a separate sh -c, so
multi-line shell/python constructs in the workflow would silently break.

Subcommands:
  output-path <bgjob-proof.json>
      Print the burn leg's output mp4 path (legs.burn.output) — the
      only thing this subcommand ever writes to stdout, because the
      workflow captures stdout into the exec-out run-as cat argument.
      Failures print to stderr and exit 1, so the pull fails loudly
      instead of catting a garbage path.
  probe <mp4>
      Probe with ffmpeg -i (imageio-ffmpeg's static binary; ffprobe is
      not shipped by that wheel). Fail when no Duration is reported or
      it is zero — a burned file with no duration is not a video.
  framecount <burned.mp4> <fixture.mp4>
      Decode both files fully and compare video frame counts. FAIL
      when they differ by more than 2 — a burn must encode each
      decoded frame exactly once (Stage 4 finding on PR #160: a
      retry loop that did not break queued every frame ~36x,
      341 -> 12,255 frames, while duration/frame-sample gates
      still passed).
  frames <burned.mp4> <fixture.mp4> <out-prefix>
      Extract the t=2 s frame from both files to <out-prefix>-burned.png
      and <out-prefix>-fixture.png, then compare pixels with Pillow:
      mean absolute per-channel diff over the bottom 25% band (where
      burned captions land) and over the full frame. Both numbers are
      printed. FAIL only when the bottom band differs by < 3.0 AND the
      full frame by < 1.0 — captions landing outside the bottom band
      still pass on the full-frame number, while a byte-identical
      re-encode (no captions burned) fails both.
  legs <bgjob-proof.json>
      Assert every expected leg is present in legs.* with its
      expected terminal state (and, where named, noSpeech / stage /
      label / error / sweepSurvived). The integration test asserts
      these in-process; this gate re-checks the pulled evidence so
      a leg that silently never ran cannot pass the proof.
"""

import json
import re
import subprocess
import sys


def ffmpeg_exe():
    import imageio_ffmpeg

    return imageio_ffmpeg.get_ffmpeg_exe()


def cmd_output_path(proof_path):
    try:
        with open(proof_path, encoding="utf-8") as f:
            proof = json.load(f)
    except (OSError, json.JSONDecodeError) as e:
        print(f"BGJOB-CHECK FAILED: cannot read {proof_path}: {e}",
              file=sys.stderr)
        return 1
    burn = (proof.get("legs") or {}).get("burn") or {}
    output = burn.get("output") or (burn.get("raw") or {}).get("output")
    if not output:
        print("BGJOB-CHECK FAILED: no burn output path in proof JSON; "
              f"legs present: {sorted((proof.get('legs') or {}).keys())}",
              file=sys.stderr)
        return 1
    print(output)
    return 0


def cmd_probe(mp4):
    result = subprocess.run(
        [ffmpeg_exe(), "-i", mp4],
        capture_output=True, text=True)
    text = result.stderr or ""
    match = re.search(r"Duration:\s*(\d+):(\d+):(\d+(?:\.\d+)?)", text)
    if not match:
        print(f"BGJOB-CHECK FAILED: no Duration in ffmpeg probe of {mp4}")
        print(text[-2000:])
        return 1
    seconds = (int(match.group(1)) * 3600 + int(match.group(2)) * 60
               + float(match.group(3)))
    print(f"BGJOB-CHECK probe: {mp4} duration {seconds:.2f} s")
    if seconds <= 0:
        print(f"BGJOB-CHECK FAILED: {mp4} duration is zero")
        return 1
    return 0


def count_frames(mp4):
    result = subprocess.run(
        [ffmpeg_exe(), "-i", mp4, "-map", "0:v:0", "-f", "null", "-"],
        capture_output=True, text=True)
    counts = re.findall(r"frame=\s*(\d+)", result.stderr or "")
    if result.returncode != 0 or not counts:
        print(f"BGJOB-CHECK FAILED: frame count decode of {mp4} failed")
        print((result.stderr or "")[-2000:])
        return None
    return int(counts[-1])


def cmd_framecount(burned_mp4, fixture_mp4):
    burned = count_frames(burned_mp4)
    fixture = count_frames(fixture_mp4)
    if burned is None or fixture is None:
        return 1
    print(f"BGJOB-CHECK framecount: burned {burned} frames, "
          f"fixture {fixture} frames")
    if abs(burned - fixture) > 2:
        print("BGJOB-CHECK FAILED: burned frame count differs from "
              "the fixture by more than 2 — frames were duplicated "
              "or dropped in the burn")
        return 1
    print("BGJOB-CHECK framecount: PASS")
    return 0


def extract_frame(mp4, png, at_seconds=2.0):
    result = subprocess.run(
        [ffmpeg_exe(), "-y", "-ss", str(at_seconds), "-i", mp4,
         "-frames:v", "1", png],
        capture_output=True, text=True)
    if result.returncode != 0:
        print(f"BGJOB-CHECK FAILED: frame extract from {mp4} failed")
        print((result.stderr or "")[-2000:])
        return False
    return True


def mean_abs_diff(a, b, y0_frac=0.0):
    """Mean absolute per-channel diff of PIL images a/b over rows from
    y0_frac to the bottom. Images must share size/mode (RGB)."""
    width, height = a.size
    y0 = int(height * y0_frac)
    pa = a.crop((0, y0, width, height)).tobytes()
    pb = b.crop((0, y0, width, height)).tobytes()
    total = sum(abs(x - y) for x, y in zip(pa, pb))
    return total / len(pa)


def cmd_frames(burned_mp4, fixture_mp4, out_prefix):
    from PIL import Image

    burned_png = f"{out_prefix}-burned.png"
    fixture_png = f"{out_prefix}-fixture.png"
    if not extract_frame(burned_mp4, burned_png):
        return 1
    if not extract_frame(fixture_mp4, fixture_png):
        return 1
    burned = Image.open(burned_png).convert("RGB")
    fixture = Image.open(fixture_png).convert("RGB")
    if burned.size != fixture.size:
        print(f"BGJOB-CHECK frames: resizing burned {burned.size} to "
              f"fixture {fixture.size} for comparison")
        burned = burned.resize(fixture.size)
    bottom = mean_abs_diff(burned, fixture, y0_frac=0.75)
    full = mean_abs_diff(burned, fixture, y0_frac=0.0)
    print(f"BGJOB-CHECK frames: bottom-25% mean abs diff {bottom:.3f}, "
          f"full-frame mean abs diff {full:.3f}")
    if bottom < 3.0 and full < 1.0:
        print("BGJOB-CHECK FAILED: burned frame matches the fixture "
              "(bottom band < 3.0 and full frame < 1.0) — no captions "
              "appear burned in")
        return 1
    print("BGJOB-CHECK frames: PASS (caption band differs)")
    return 0


# Expected evidence per leg (integration_test/background_job_test.dart).
# state is exact; noSpeech exact when present; stage/label/error are
# case-insensitive substrings; sweepSurvived must be true when named.
# mapCircleRed checks the leg's decoded-frame map-circle mean RGB
# (Stage 4 Finding 3): True requires snapshot-red dominance
# (r > 190, r-g > 110, r-b > 110 — the pale fallback disc and a
# captions-only re-encode cannot satisfy it); False is the negative
# control (the captions-only burn must NOT be red-dominant).
# gallerySaved (issue #49 flip fix) requires the leg's burn to have
# landed in the gallery: the test records it only after a new
# MediaStore video row appears after the job settles.
EXPECTED_LEGS = {
    "nospeech": {"state": "succeeded", "noSpeech": True},
    "burn": {"state": "succeeded", "noSpeech": False,
             "mapCircleRed": False, "gallerySaved": True},
    "stop": {"state": "cancelled"},
    "map": {"state": "succeeded", "noSpeech": False,
            "mapCircleRed": True, "gallerySaved": True},
    "maponly": {"state": "succeeded", "noSpeech": False,
                "mapCircleRed": True, "gallerySaved": True},
    "nospeechmap": {"state": "succeeded", "noSpeech": False},
    "malformed": {"state": "succeeded", "noSpeech": False},
    "defaultseam": {"state": "succeeded", "noSpeech": True},
    "retrykeeps": {"state": "succeeded", "noSpeech": False,
                   "sweepSurvived": True, "mapCircleRed": True},
    "retrymissing": {"state": "failed", "error": "frames"},
    "mapfail": {"state": "failed", "stage": "Map burn failed",
                "label": "Map burn failed"},
    "mapstop": {"state": "cancelled", "stage": "Map burn stopped",
                "label": "Map burn stopped"},
    # Issue #182: three back-to-back jobs, serialized — the test
    # asserts maxRunning <= 1 itself; the checker gates the leg's
    # recorded outcome + gallery save.
    "concurrent": {"state": "succeeded", "maxRunning": 1,
                   "sawQueuedWhileRunning": True, "gallerySaved": True},
}


def cmd_legs(proof_path):
    try:
        with open(proof_path, encoding="utf-8") as f:
            proof = json.load(f)
    except (OSError, json.JSONDecodeError) as e:
        print(f"BGJOB-CHECK FAILED: cannot read {proof_path}: {e}")
        return 1
    legs = proof.get("legs") or {}
    failures = []
    for name, expected in EXPECTED_LEGS.items():
        leg = legs.get(name)
        if not isinstance(leg, dict):
            failures.append(f"leg {name}: missing from evidence "
                            f"(legs present: {sorted(legs.keys())})")
            continue
        for key, want in expected.items():
            got = leg.get(key)
            if key == "mapCircleRed":
                circle = leg.get("mapCircle") or {}
                r = circle.get("r")
                g = circle.get("g")
                b = circle.get("b")
                if not all(isinstance(v, (int, float))
                           for v in (r, g, b)):
                    failures.append(
                        f"leg {name}: mapCircle={circle!r} missing "
                        f"numeric r/g/b — pixel proof not recorded")
                elif want and not (r > 190 and r - g > 110
                                   and r - b > 110):
                    failures.append(
                        f"leg {name}: mapCircle r={r} g={g} b={b} "
                        f"is not snapshot-red — snapshots did not "
                        f"composite (fallback disc or missing map)")
                elif not want and r - g >= 110:
                    failures.append(
                        f"leg {name}: mapCircle r={r} g={g} b={b} "
                        f"is red-dominant in the captions-only "
                        f"control — pixel proof cannot discriminate")
            elif key in ("stage", "label", "error"):
                if want.lower() not in str(got or "").lower():
                    failures.append(
                        f"leg {name}: {key}={got!r} does not contain "
                        f"{want!r}")
            elif got != want:
                failures.append(
                    f"leg {name}: {key}={got!r}, expected {want!r}")
    if failures:
        for failure in failures:
            print(f"BGJOB-CHECK FAILED: {failure}")
        return 1
    print(f"BGJOB-CHECK legs: PASS ({len(EXPECTED_LEGS)} legs: "
          f"{', '.join(EXPECTED_LEGS)})")
    return 0


def main(argv):
    if len(argv) < 2:
        print(__doc__)
        return 2
    cmd = argv[1]
    if cmd == "legs" and len(argv) == 3:
        return cmd_legs(argv[2])
    if cmd == "output-path" and len(argv) == 3:
        return cmd_output_path(argv[2])
    if cmd == "probe" and len(argv) == 3:
        return cmd_probe(argv[2])
    if cmd == "framecount" and len(argv) == 4:
        return cmd_framecount(argv[2], argv[3])
    if cmd == "frames" and len(argv) == 5:
        return cmd_frames(argv[2], argv[3], argv[4])
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
