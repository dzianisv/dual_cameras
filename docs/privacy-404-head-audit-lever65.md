# Privacy/404 head + privacy install-path audit (lever 65)

## Proven gap

Audited all 28 website HTML pages at main `a3280d7` (internal links,
anchors, img alt, canonical/meta/OG presence, hreflang reciprocity,
JSON-LD validity, blog-hub coverage). Links, anchors, alt text,
hreflang, and JSON-LD are clean. Two content pages stand out:

- `website/privacy.html` and `website/404.html` are the only content
  pages with no Open Graph / Twitter card and no Atom autodiscovery
  link. Lever 58 added the feed link to 25 pages (hub, 22 articles,
  index, storycam); lever 48 unified the icon head on all 28.
  `latest.html` is a redirect and correctly excluded. Shared links
  to the privacy policy or a 404 render bare.
- `privacy.html` has no Play install path. It is linked from the
  Play listing, from in-app Settings (lever 53), and from both
  landing pages — read at the trust-check moment before install —
  yet its only footer link goes to `index.html` (the plugin page),
  not `storycam.html`, and there is no Google Play link at all.

## Fix

- `privacy.html`: OG/Twitter head block matching the `storycam.html`
  pattern (same `demo-back-primary.jpg` image, 1080x1920), Atom
  autodiscovery link, and a footer with a referrer-tagged Play CTA
  (`utm_source=website&utm_medium=cta&utm_campaign=privacy`, lever 42
  convention) plus an About StoryCam link; the Dual Cameras index
  link is kept.
- `404.html`: same OG/Twitter + Atom head additions; `noindex`
  robots meta and the existing tagged Play CTA are unchanged. No
  `og:url` — a 404 has no canonical URL of its own.

Website/docs only. No app code, no listing change, no SEO article or
locale. Captions are Russian/English only; Play 0.5.28 staged 20%;
no ratings or download counts claimed.

## Rejected with evidence

- Focus-visible / reduced-motion CSS: no `outline` suppression
  anywhere, so the browser default focus ring stands; only 0.12s
  transitions exist on the landing pages.
- Predictive back opt-in: targetSdk 36 gets it by default on
  Android 16; no `WillPopScope` in the app.
- `supportsRtl`: UI is English-only (lever 58 reasoning).
- `uses-feature` front-camera filtering: Android TV is already
  filtered (no leanback declaration); remaining impact unproven.

## Future-page guard

- Every new website content page gets the icon head block (lever 48),
  the Atom autodiscovery link (lever 58), and an OG/Twitter block.
  Redirect pages (`latest.html`) are the only exception.
