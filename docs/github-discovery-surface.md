# GitHub discovery surface — lever 30 (2026-12-17)

Issue: #139 (100 installs; funnel 14/100, impressions cooling, discovery binding).
CEO decision 2026-12-16 held: no new SEO article, no new listing locale, and the
prepared pcqpcq / fluttergems channel submissions (levers 27–28) are not executed
before the Dec 18+ funnel grade. This lever fixes the destination those channels
link to, so their traffic lands on an honest, convertible page.

## Stale state found (verified via GitHub API, 2026-12-17)

- Repo topics: `[]` (empty — invisible to GitHub topic search).
- Repo description: upstream generic plugin line, no StoryCam mention.
- Repo homepage: `https://dualcameras.com` (not our site; our site
  `https://dzianisv.github.io/dual_cameras/` returns 200).
- README StoryCam section: "sideload only for now — Google Play submission in
  preparation", no Google Play link — while Play is live at 0.5.27, staged
  rollout at 20%.

## Fix applied

- Description: "StoryCam: record front & back cameras at once on Android, with
  on-device Russian/English captions. Open-source Flutter dual-camera plugin +
  app, live on Google Play."
- Homepage: `https://dzianisv.github.io/dual_cameras/`
- Topics: android, camera, captions, dual-camera, flutter, open-source,
  picture-in-picture, speech-recognition, video-recording, whisper.
- README StoryCam section: Google Play link added
  (https://play.google.com/store/apps/details?id=app.storycam — free, no ads,
  no watermark), status corrected to live on Play (0.5.27, staged rollout at
  20%), captions Russian and English only stated plainly.

Honesty constraints held: captions Russian/English only; no invented ratings,
downloads, or model-compatibility guarantees; version stated as 0.5.27 staged
rollout at 20%.

## Verification

Repo metadata read back via API after the update (description, homepage, and
all 10 topics present). README change lands via PR with independent Stage 4
review before merge; live proof is the merged README on main.
