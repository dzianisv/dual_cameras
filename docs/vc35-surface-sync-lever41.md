# vc35 (0.5.28) release surface sync — lever41 audit (2026-12-23)

Claim: #139 comment 7980826234. vc35 (0.5.28) production staged 20% since
2026-12-23T05:16Z. Funnel grade #139 comment 7979565105: impressions
~187/day, above the 131–174 cooling band, so the pcqpcq/fluttergems
channel pack stays held (trigger not met). No new SEO article/locale.

## Audited at main 1e3a58d (all website text files + README, via API)

- Version mentions: 72 × 0.5.28, zero 0.5.27 or older current-version
  claims. The single older mention is historical ("In version 0.5.15 the
  map is burned into the recorded video", dual-camera-recording-guide).
- Blog/storycam JSON-LD `softwareVersion`: 0.5.28 in 24 files (22 blog
  articles + blog hub + storycam.html). Root `softwareVersion` 0.1.2 is
  the legacy plugin version, not the app.
- `website/latest.html` → v0.5.28 APK; root line "version 0.5.28, staged
  rollout at 20%"; privacy.html "App version 0.5.28"; llms.txt /
  llms-full.txt 0.5.28; README status "live on Google Play (0.5.28,
  staged rollout at 20%)", captions Russian and English only.
- No "multilingual" claim anywhere in website/ or README.
- Live site verified 2026-12-23: root, latest.html, privacy.html all
  serve 0.5.28.

## Proven stale, fixed

GitHub release v0.5.28 body was sideload-only with no Google Play link —
the workflow release-notes template does not carry the Play-first install
section lever31 added by hand to v0.5.27. Body edited 2026-12-23:
Play install first (free, no ads, no watermark; staged rollout at 20%
stated plainly, previous version may still be offered), APK sideload kept
as alternative, captions Russian/English only, verification/limitations
unchanged. Read back via API: tag v0.5.28, prerelease=false (Latest),
Play section present.

## Guard for the next release

The bump PR syncs website/README/llms; the release body does not sync
itself. After every tag build, check `releases/latest` body for the
Play-first install section and the staged percentage, and edit it the
same run if missing. Fixing the workflow template itself remains
deferred to a release bump PR (workflow change).
