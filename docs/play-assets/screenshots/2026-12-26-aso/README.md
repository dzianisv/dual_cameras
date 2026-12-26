# Play screenshot cards 2026-12-26-aso

Bundle: 56 cards, 1080×1920, EN + RU + ES + PT + HI + ID + DE,
8 slots per locale (Play maximum). Issue #276 (appeeky
android-aso audit fixes, 2026-12-26).

Slots 1–5 are byte-copies of the 2026-12-16-localized bundle —
the live, verified cards are unchanged.

Slots 6–8 are new, built in the same card system (navy gradient,
icon top-right, white bold headline with coral accent, coral bar,
light sub, phone-frame visual) with one idea per card and a
headline of at most 6 words (Product Hunt gallery method). The
visual is identical for every locale; only the text zone is
localized, the same method as the 2026-12-16-localized bundle.

- Slot 6 — karaoke captions close-up. Visual: enlarged crop of
  the Captions section of the real settings-sheet capture used
  in slot 3 (Auto-captions, karaoke subtitles, language picker).
- Slot 7 — map-burn result close-up. Visual: enlarged crop of
  the map circle + place-name chip region of the real recording
  capture used in slot 2.
- Slot 8 — CTA recap. Visual: the real front-primary recorded
  output frame (website/assets/demo-front-primary.jpg — selfie
  main view + scene circle) in the phone frame. Copy: the offer
  recap (free, no ads, no watermark, no account).

Real captures only — no mockups, no emulator test-pattern feed.
The tools (tools/update_play_screenshots.py,
tools/verify_play_listing.py) were extended from 5 to 8 cards in
the same PR; the update tool also replaces the feature graphic.

Push route: update-play-screenshots workflow (defaults to this
bundle via `screenshots/CURRENT`); verify with verify-play-listing.
