# Lever 45 — Settings/About conversion audit

Issue: #139 (first 100 installs). Funnel at audit time (grade
7979565105): impressions ~187/day, conversion 13.9%, reviews 0.
pcqpcq/fluttergems stay held (impressions above the 131–174/day
cooling band). No new SEO article/locale.

## Surface audited

The in-app Settings sheet as a conversion surface — not covered by
levers 1–44 (website, listing, GitHub, docs, review-prompt trigger,
CTA referrers, share-video, first-run all audited; the Settings
sheet itself never was).

## Proven gap (main 03f2ea2)

The sheet had Map / Front / Rear / Captions, session details and
debug tuning — and no About section at all: no Rate, no Share
StoryCam, no version/help path.

- The only review path was the automatic in-app prompt. Lever 40
  showed it has issued at most 2 requests ever and Play throttles
  display silently, so a happy user had no manual way to rate —
  with reviews still 0, that is a real conversion gap, not a
  denominator-only story.
- Lever 43 added attribution to shared videos, but recommending
  the app itself (no video handy) had no share path.

## Fix

"About StoryCam" block at the end of Settings (before Session
details), Android only:

- **Rate StoryCam** — `in_app_review` `openStoreListing()` behind
  the existing `ReviewPrompt` seam. Not quota-throttled (that is
  the documented use for a permanent rate button); no new
  dependency. Hidden on iOS: `openStoreListing` there needs an
  App Store id we do not have. Failure (no Play Store) sets
  status text, never crashes.
- **Share StoryCam** — native text share via the existing
  `ShareChannel` (`shareApp`), Play link with install referrer
  `utm_source=share&utm_medium=app`, mirroring lever 42 (website)
  and lever 43 (video, `utm_medium=video`) so the next funnel
  grade can split app-share installs. Hidden on iOS (share is
  native Android; iOS hides Share by precedent).
- One honest line: front & back at once, captions on-device in
  Russian and English, free, no ads, no watermark.

Widget test T1b (existing `widget_test.dart`, no new test file):
About block present, Rate tap calls `openStoreListing` once and
never the quota prompt, Share tap calls `shareApp`.

Ships in the next release cut after 0.5.28 (vc35 staged 20%);
no release cut in this lever.

## Guard for future levers

Any new store/share entry point must keep the referrer scheme
(`utm_source` = surface, `utm_medium` = variant) and must not
trigger `requestReview()` from a button — Play's quota makes that
a dead button; buttons open the listing instead.
