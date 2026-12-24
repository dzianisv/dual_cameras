# Lever 55 audit — Android home-screen app widget

Issue #139 (first 100 installs). Non-SEO conversion/retention surface,
not covered by levers 1–54.

## Proven gap

At main `a17ca07` there was no `AppWidgetProvider`, no widget layout,
and no `appwidget-provider` XML anywhere under `packages/`. The
long-press launcher shortcut exists (lever 50), but StoryCam had no
home-screen presence a user can pin next to their camera app — the
highest-frequency re-entry surface on Android. Every return visit had
to go through the app drawer or a launcher icon hunt.

## Surfaces audited and rejected

- **TalkBack semantics** — already present: the capture control, the
  last-video thumbnail, and tooltips on the icon buttons in
  `story_camera.dart` all carry labels.
- **MP4 metadata tags** (title/comment attribution inside the file) —
  `MediaMuxer` exposes no title/comment API, only location and
  orientation hint; not implementable without a second muxing pass.
- **Share `EXTRA_SUBJECT`** — chooser titles are already set on both
  share intents.

## Fix

- `StoryCamWidgetProvider` (Kotlin `AppWidgetProvider`): static tile,
  tap opens `MainActivity` where the camera auto-starts on open. It
  does not start recording by itself — same entry as the launcher
  icon and the lever-50 shortcut, no auto-record claim.
- `res/layout/widget_storycam.xml`: launcher icon + "Record front &
  back" label on the brand navy `#0D0B35` (adaptive-icon background,
  lever 47), whole tile is the click target.
- `res/xml/storycam_widget_info.xml`: 2×2 cells by default, resizable
  both ways, `updatePeriodMillis=0` (static content),
  `widgetCategory=home_screen`.
- Strings in `res/values/strings.xml`; manifest receiver
  `exported=false` (only the system AppWidgetManager delivers
  `APPWIDGET_UPDATE`).

## Honesty

No caption claim on the widget (captions are Russian/English only and
the widget does not mention them). Play truth unchanged: 0.5.28
staged 20%; this ships in the next cut after 0.5.28. No invented
ratings or downloads. pcqpcq/fluttergems channels stay held (Total
impressions ~188/day, above the 131–174/day cooling band).
