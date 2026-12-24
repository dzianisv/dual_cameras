# Lever 70 — Play release-notes localization audit

Issue: #139 (first 100 installs). Claim 8039529839, decision 8039576634.
Main audited: 1e29afa. Play production: 0.5.28 (vc35) staged 20%.
Captions are Russian/English only; no ratings/downloads are claimed anywhere
in this change.

## Surface

Play release notes ("What's new") per language. This is the text a user in
each listing locale sees on the update prompt and the listing's
"What's new" section. Levers 1-69 covered listing text, screenshots,
icon/feature graphic (68), contact details (69), implied-feature
filtering (67), and the website/app surfaces; none audited release-notes
languages.

## Proven gap

- Listings and phone screenshots are live in 7 locales: en-US, ru-RU,
  es-ES, pt-BR, hi-IN, id, de-DE (verify-play-listing run 51617788507).
- `distribution/whatsnew/` contains only `en-US.txt` and `ru-RU.txt`.
- `tools/promote_play_release.py:read_whatsnew` builds releaseNotes from
  every `*.txt` file in that directory (language = file stem), and
  `publish-play-store.yml` passes `--whatsnew-dir distribution/whatsnew`
  on promote. So every promote ships release notes in exactly the
  languages present as files: today 2 of 7. Users in es/pt/hi/id/de
  locales fall back to the default-language (en-US) notes.
- `tools/verify_play_listing.py` prints the production track's name,
  versionCodes, status and userFraction, but not which languages the
  live releaseNotes carry, so the gap is invisible in the standing
  readback (same invisibility class as levers 68/69).

## Design

1. Add `distribution/whatsnew/{es-ES,pt-BR,hi-IN,id,de-DE}.txt`:
   translations of the current en-US notes, same four bullets, each file
   under Play's 500-character release-notes limit, each stating plainly
   that captions are Russian/English. File stems match the listing
   locale codes exactly (`id`, not `id-ID`, matching the live listing).
   No code change needed for the promote path: the existing glob picks
   them up on the next promote. Scope limit (Stage 2 condition,
   PR comment 8039636548): the fresh-AAB upload step
   (r0adkll/upload-google-play, pinned) only reads files named
   `whatsnew-<LOCALE>`, so `<lang>.txt` files are silently ignored on
   that path — pre-existing for en-US/ru-RU too, no regression. The
   guarantee here covers the promote path, which is what sets
   production release notes; the internal-track upload carries no
   notes until the naming is unified (recorded, not fixed here).
2. `tools/verify_play_listing.py`: in the PRODUCTION TRACK section, also
   print each release's releaseNotes languages and character lengths.
   Informational only; exit-code contract unchanged (screenshot match
   still gates). Header docstring updated to name the new readback.
3. No production-track write in this lever. vc35 is mid staged rollout
   (20%, step-up watch running); re-promoting only to change notes
   would touch the production track for a cosmetic gain. The localized
   notes ship with the next promote that passes `--whatsnew-dir`.
   Carriage is conditional (Stage 2): a 20% -> 50% step-up carries
   them only if dispatched as a promote with version_code=35; a
   Console fraction change does not update notes, and the promote
   script rejects production -> production. Whoever dispatches the
   step-up promote gets the 7-language notes on the same release.
   Staleness guard: if the next promote is a new versionCode, all 7
   whatsnew files refresh together in the bump PR.

## Risks / checks

- Translation accuracy: keep sentences short and literal; Stage 4 review
  checks each file against en-US line by line, length < 500 chars, and
  the Russian/English caption limit present in every file.
- Language-code validity: stems copied from the live listing locale set
  already accepted by the Publisher API in verify/update tooling.
- Verify-tool change must not break the gating path: printing only,
  inside the existing track loop, no new API call.

## Acceptance

- Stage 2 independent PASS on this doc before implementation.
- PR with the 5 whatsnew files + verify-tool readback + this doc;
  independent Stage 4 PASS on the PR head before merge.
- After merge: verify-play-listing run on merged main succeeds and its
  PRODUCTION TRACK section shows the live releaseNotes languages
  (expected today: en-US, ru-RU), proving the readback works and
  recording the pre-fix live state; repo readback shows 7 whatsnew
  files. Next promote carries all 7.
