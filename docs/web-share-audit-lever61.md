# Lever 61 audit — Web Share on landing pages

Surface: `navigator.share` share button on `website/index.html` and
`website/storycam.html`. Not covered by levers 1–60 (lever 43 was in-app
share text, lever 56 the Android install prompt, lever 59 the desktop QR).

Gap at main `aae9353`: zero `navigator.share` hits and no share button in
either hero CTA, so a mobile website visitor had no one-tap way to pass the
Play link to someone else.

Fix: a hidden "Share StoryCam" button beside the existing CTA on both
pages, revealed by `website/assets/share.js` only when `navigator.share`
exists. It shares the Play listing with install referrer
`utm_source=website&utm_medium=share&utm_campaign=home` (index) or
`...=storycam` (storycam.html), so share-driven installs are attributable
in Play Console. Primary referrer-tagged CTA unchanged; dismissal is a
no-op. Captions claim stays Russian/English only; no ratings/downloads.

Rejected: OG/Twitter cards, canonical, theme-color (already present);
manifest shortcuts/screenshots (native related-app prompt shows Play info).
