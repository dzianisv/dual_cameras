# Notification small icon audit — lever 51 (issue #139)

Date: 2026-12-23. Main audited: `da5ee22` (lever 50 merged).
Funnel: 14/100 installs (2026-12-16 Console read); Console impressions
unverified since then, so pcqpcq/fluttergems stay held and no new SEO
article/locale ships this lever.

## Surface

Android notification small icon — not covered by levers 38–50
(share text, first-run permission, Settings Rate/Share, website 404,
adaptive icon, favicon/manifest, splash, launcher shortcut, CTA
referrers). Website OG/Twitter cards were checked live the same run
and are already present (`og:image`, `summary_large_image`).

## Proven gap

`CaptionJobNotifications.kt` used generic system glyphs for every
background caption/map job notification — the default Android path:

- progress: `android.R.drawable.stat_sys_download`
- complete: `android.R.drawable.stat_sys_download_done`
- failed: `android.R.drawable.stat_notify_error`

In the status bar and notification shade these read as a system
download/error, not StoryCam — at the exact moment the user is told
their video is ready to watch or share, the brand surface that should
pull them back into the app (and into the share flow) is anonymous.

## Fix

- New `res/drawable/ic_stat_storycam.xml`: monochrome
  white-on-transparent vector, dual-lens rings (large rear lens,
  smaller front lens overlapping), per Android small-icon guidance
  (system tints it; no brand color).
- All three builders now use `R.drawable.ic_stat_storycam`. Failure
  state stays unambiguous in the title text ("Captioning failed" /
  "Map burn failed"); the small icon's job is app identity.

No behavior, channel, permission, or copy change. Ships in the next
cut after 0.5.28 (vc35 staged 20%); no release cut in this lever.
Captions remain Russian/English only; no ratings/downloads claimed.
