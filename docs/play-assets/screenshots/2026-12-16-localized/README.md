# Play screenshot cards 2026-12-16-localized

Bundle: 35 cards, 1080×1920, EN + RU + ES + PT + HI + ID + DE.
EN/RU are byte-copies of the 2026-12-16 bundle. ES/PT/HI/ID are new:
the es-ES/pt-BR/hi-IN/id listings shipped 2026-12-16 (issue #139,
levers 10–13) showed English screenshot cards by fallback; this
bundle localizes the headline/sub copy for those four locales.

Method: text zone (y<640) repainted with the same layout/brand
(gradient, icon, headline, coral accent, sub); the phone-frame
visual below y=640 is pixel-identical to the live EN card for every
slot (verified 20/20, max diff 0). Hindi set in Noto Sans
Devanagari. Slot-3 sub states captions are Russian/English only in
each language — no localized-caption claim.

DE added 2026-12-16 (issue #139, lever 25): the de-DE listing
shipped the same day (lever 24) showed English cards by fallback.
Same method — text zone repainted, visual below y=640
pixel-identical to the live EN card (verified 5/5, max diff 0);
slot-3 sub states captions are Russian/English only in German.

Push route: update-play-screenshots workflow (defaults to this
bundle via `screenshots/CURRENT`); verify with verify-play-listing.
