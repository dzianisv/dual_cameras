# Lever 59 audit — desktop-to-phone install bridge (QR code)

Surface: website landing pages (`website/index.html`, `website/storycam.html`).
Not covered by levers 1–58: lever 42 tagged website→Play CTAs with install
referrers, lever 56 added the Chrome native install prompt (Android visitors
only). Neither helps a desktop visitor, who must manually re-find the app on
their phone — the classic leak between web discovery and Play install.

## Proven gap (main be281fe)

- Code search in dzianisv/dual_cameras: `QR` = 0 hits, `navigator.share` = 0 hits.
- `index.html` hero offers only the Play CTA, the hidden install-prompt button,
  the app-page link, and the GitHub APK link. No scan-to-install path.

## Fix

- `website/assets/play-qr.png` (424×424): QR encoding
  `https://play.google.com/store/apps/details?id=app.storycam&referrer=utm_source%3Dwebsite%26utm_medium%3Dqr%26utm_campaign%3Dhome`
  (error correction M). Generated with python-qrcode; decoded back with
  zxing-cpp to the exact URL before commit.
- Both landing pages show the QR beside the CTA with the caption
  "On a computer? Scan with your phone camera to install StoryCam from
  Google Play." QR installs are attributable in Play Console via
  `utm_medium=qr`, separate from `utm_medium=cta` clicks (lever 42).

## Honesty

Play 0.5.28 staged rollout at 20% unchanged; captions Russian/English only
unchanged; no ratings or download counts claimed. No new SEO article, no new
listing locale; pcqpcq/fluttergems channels stay held (Total impressions
~188/day, above the 131–174/day cooling band).
