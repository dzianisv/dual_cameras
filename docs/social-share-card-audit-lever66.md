# Social share card audit — lever 66

Date: 2026-12-24. Base: `main` 97986da. Issue: #139.

## Gap

Pages declaring `twitter:card=summary_large_image` (a landscape crop)
pointed `og:image` / `twitter:image` at portrait 1080x1920 demo photos, so
social previews cropped the portrait image to landscape instead of showing a
designed card.

Verified counts on `main` (28 HTML pages under `website/`):

- 26 pages used a portrait demo as `og:image` (13 `demo-back-primary.jpg`,
  13 `demo-front-primary.jpg`), each declaring `og:image:width` 1080 and
  `og:image:height` 1920.
- `website/index.html` (plugin page) already uses landscape
  `assets/banner.png` 1600x773 — left unchanged.
- `website/latest.html` is a redirect with no OG tags — left unchanged.
- JSON-LD: 25 pages carry `application/ld+json`; none of them contains an
  `"image"` field or a demo-image reference, so no JSON-LD changes were
  needed.

## Fix

- New `website/assets/og-card.jpg`: 1200x630 JPEG, quality 85, 102,796 bytes
  (sha256 e0fef499ef9209002a2f8a51e6e054818790178d520a82c3eeb15afa3b5dd86e).
- Design: navy `#0D0B35` background (launcher-icon brand color), the two
  existing demo images (`demo-back-primary.jpg`, `demo-front-primary.jpg`)
  shown as two portrait phone-like panels side by side labelled BACK and
  FRONT, plus text "StoryCam", "Front & Back Camera", and
  "Captions on-device / Russian / English". No ratings, download counts, or
  other claims.
- On all 26 affected pages: `og:image` and `twitter:image` now point to
  `https://dzianisv.github.io/dual_cameras/assets/og-card.jpg`,
  `og:image:width` is 1200, `og:image:height` is 630, and
  `og:image:alt` / `twitter:image:alt` read "StoryCam: front and back camera
  recording with on-device captions".
- In-page `<img>` hero `srcset` markup is unchanged; only `og:` / `twitter:`
  meta tags were edited.

## Files changed

- Added: `website/assets/og-card.jpg`, this audit doc.
- Updated (26): `website/404.html`, `website/privacy.html`,
  `website/storycam.html`, `website/blog/index.html`, and the 22 blog posts
  under `website/blog/` that used a portrait demo as `og:image`.

## Verification

- Card generated with Python PIL (Noto Sans), read back visually: both panels
  fully in frame, text legible, no other claims.
- Post-edit check: every updated page contains the og-card URL with
  width 1200 / height 630, and no `og:image` / `twitter:image` still points
  at a portrait demo. `index.html` and `latest.html` untouched.

Website/docs only; no app code, no release cut. Captions are Russian/English
only.
