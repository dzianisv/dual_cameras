# Play screenshot cards 2026-12-27-design

Bundle: 56 cards, 1080x1920, EN + RU + ES + PT + HI + ID + DE,
8 slots per locale (Play maximum). Issue #278: full creative redesign
under the product-framework skills — growth-design (one-glance rule,
headline 3-6 words, at most one supporting line of 4 words or fewer,
exactly one coral emphasis word per headline per growth/brand.md,
real captures only) and product-hunt-launch S4 gallery order mapped
to Play's 8 slots:

1. Hero — the recorded output itself (website/assets/demo-back-primary.jpg,
   the real dual-view frame) inside the phone frame.
   "You and the scene, one take."
2. Core action — the real recording screen (stop button, "Recording
   your story"). "Tap record. Both cameras roll."
3. Captions / karaoke — the full, unclipped Captions settings capture.
   "Karaoke captions, word by word." Non-EN subs keep the factual
   captions-are-Russian/English-only line (es/pt run 5 words for that
   line — deliberate honesty exception, same as the listing text).
4. Map burn — the map circle + place-name close-up.
   "Your map, in the video."
5. Swap mode — the real front-primary output frame
   (website/assets/demo-front-primary.jpg) inside the phone frame.
   "Swap who's in front."
6. Differentiation — live filters capture (Vice City).
   "Make it look cinematic."
7. Proof / result — the finished file in the share sheet.
   "Shot. Shared. Done."
8. CTA recap — designed closer (labelled designed, real photo):
   the back-primary frame full-bleed, the brand tagline as headline,
   the offer line as the only footer. "Film front & back at once." /
   "Free - No ads - No watermark".

Method: same repo pipeline as the localized bundles — visuals are the
live bundle's real captures (slots 2/3/4/6/7 reuse the 2026-12-26-aso
visuals pixel-identically below the text zone; slots 1/5 fit the real
recorded output frames into the same phone-frame geometry, verified
distortion-free with a test-circle render; slot 8 is a designed
closer over the real frame). Only the text zone is localized; the
visual is identical for every locale. Hindi set in Noto Sans
Devanagari (raqm shaping).

What this fixes vs 2026-12-26-aso (critique, see CRITIC.md): slots
1/2/4 repeated one capture; slot 6's zoom crop clipped UI text at the
right edge; slots 6/7 carried two coral emphasis words; supporting
lines ran 5-7 words; slot 3's headline (background captions) did not
match its visual (settings sheet); there was no swap-mode card.

Feature graphic: unchanged — the 2026-12-26 rebuild
(docs/play-assets/storycam-feature-graphic-1024x500.png) passes the
growth-design gate as-is (tagline under ten words, one visual, no
tiny text) and is re-uploaded by the update tool with this bundle.

Push route: update-play-screenshots workflow (defaults to this
bundle via screenshots/CURRENT); verify with verify-play-listing.
