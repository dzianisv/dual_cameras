# Critic — 2026-12-27-design (growth-design gate + brand critic)

Gate run on the rendered files (full size, 300 px wide, contact
sheet), 2026-12-27, before shipping. Verdict: PASS after one fix.

## Caught and fixed during the gate
- CTA card (slot 8, all locales + App Store): the selfie circle of
  the full-bleed frame ran under the footer strip and was clipped by
  it. Fixed by fitting the photo into the window between the headline
  panel and the footer strip with a bottom-aligned crop; the circle
  now clears the strip. Re-rendered and re-checked at full size.

## Checks
- Dimensions (code): Play 56/56 at 1080x1920; App Store 8/8 at
  1320x2868.
- Less-text rule, every card: headline 3-6 words (two lines), at most
  one supporting line; supporting lines 4 words or fewer except the
  slot-3 factual captions-language line in es/pt (5 words, honesty
  exception carried over from the listing text).
- Exactly one coral emphasis word per headline (brand.md style);
  slot 8 headline is the all-white brand tagline, as on the feature
  graphic.
- One idea per card; no visual repeats (the old set used one capture
  for slots 1, 2 and 4). Contact sheet reads as one system: same
  navy gradient, icon position, coral bar, lavender sub.
- 300 px wide: every headline readable, every visual recognisable,
  one idea per card in about a second.
- Real captures only: app UI captures and the app's real recorded
  output frames; no mock UI, no invented numbers, no testimonials.
  Slot 8 is a designed closer over a real frame (labelled in the
  bundle README).
- Frame-fit geometry verified distortion-free with a test-circle
  render (540 px circle -> 319x319 px in the frame).

## Brand critic (growth-design three checks)
1. KPI alignment: screenshots serve activation — slot 1 is the core
   loop's output, slot 2 the core action, slot 3 the differentiator
   chain (captions), per the PH gallery order. PASS.
2. Product alignment: every headline states a shipped feature
   (dual recording, on-device karaoke captions RU/EN, map burn,
   swap, live filters, one-tap share, free/no ads/no watermark —
   same claims as docs/play-listing.md). PASS.
3. Brand alignment: growth/brand.md tokens (navy, coral #FF8A5C,
   lavender #C9CDE8, Noto Sans, tagline "Film front & back at
   once." on the closer, matching the feature graphic). PASS.

## Known limits (accepted, not hidden)
- Slot 3's visual is the real Captions settings sheet: dense
  in-UI text is the product's own UI, kept because the honest
  karaoke result (captions on a recorded frame) has no capture in
  the repo yet. Revisit when a real captioned-output capture exists.
- Slot 4's close-up keeps the map render's own truncated street
  label ("Northside Driv") — that is the app's real map output.
