# Share-surface audit — lever 43 (2026-12-23)

Surface: the in-app Android share sheet. Not covered by levers 1–42
(website, Play listing, GitHub, docs, review prompt, website CTA
referrers). Funnel context: impressions ~187/day (above the
131–174/day cooling band, so pcqpcq/fluttergems stay held),
conversion 13.9%, reviews 0. No new SEO article/locale.

## Proven gap

At main `f4018ed` both native share intents put only `EXTRA_STREAM`
on `ACTION_SEND`:

- `ShareChannel.shareVideo` (just-recorded video, issue #14)
- `CaptionJobsChannel.share` (captioned job output)

No `EXTRA_TEXT`, no app name, no install link. A shared StoryCam
video carried zero attribution — the recipient had no path to
discover or install the app, and share-driven installs were
unattributable even if they happened.

## Fix

One shared constant, `ShareChannel.SHARE_TEXT`, added as
`EXTRA_TEXT` at both sites:

> Recorded with StoryCam — front & back camera at once:
> https://play.google.com/store/apps/details?id=app.storycam&referrer=utm_source%3Dshare%26utm_medium%3Dvideo

- The video file is untouched: still no watermark, matching the
  listing claim.
- Targets that surface text let the user edit or delete the line
  before sending; targets that ignore `EXTRA_TEXT` behave as before.
- The install referrer (`utm_source=share`, `utm_medium=video`)
  mirrors the website CTA referrers from lever 42, so the next
  funnel grade can split share-driven installs in Play Console.
- Captions claim: none made. Version claim: none made. No ratings
  or download numbers.

Ships in the next release cut after 0.5.28 (vc35, production staged
20%); no release is cut by this lever.

## Guard

Any new share site must put `ShareChannel.SHARE_TEXT` on the intent
(or record why not here). Grep check:
`grep -rn EXTRA_TEXT packages/dual_cameras/example/android` should
return both share sites; `grep -rn SHARE_TEXT` adds the constant
definition in `ShareChannel.kt`.
