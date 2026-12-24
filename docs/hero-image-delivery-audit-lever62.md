# Lever 62 design — responsive hero image delivery

**Surface:** hero demo images on `website/index.html` (back + front) and
`website/storycam.html` (back). Not covered by levers 1–61: prior website
levers added discovery/share/QR/favicon/manifest surfaces; none changed how
the hero `<img>` elements download. This is delivery weight only — no copy,
claim, caption-language, rating, or download-count change.

**Context at design:** main `74e83c5ca0d2dd738ced76a95d43d5a1c5c2a46f`, no open
PRs at claim. Funnel impressions ~188/day (above the 131–174 cooling band),
Play 0.5.28 staged at 20%, so no SEO article/locale this lever; a faster hero
is the install-funnel improvement that does not depend on new traffic.

## Proven gap (verified on main above)

| File | Dimensions | Bytes | Used by |
|---|---|---:|---|
| `website/assets/demo-back-primary.jpg` | 1080×1920 | 286,587 | index hero, storycam hero, storycam OG/Twitter |
| `website/assets/demo-front-primary.jpg` | 1080×1920 | 484,653 | index hero |

- Index hero downloads both originals: **771,240 B**. StoryCam hero: **286,587 B**.
- Rendered phone width is far smaller than 1080 CSS px: index
  `.phone { width: clamp(150px, 17vw, 222px) }`, `42%` at ≤900px, `44%` at
  ≤520px; storycam `.phone { width: clamp(190px, 21vw, 264px) }` with no
  phone-width override. Both use `aspect-ratio: 9 / 19.2`; the image fills
  `.screen` (`object-fit: cover`), inside 7–10px phone padding.
- Neither page has `srcset`, `sizes`, `fetchpriority`, `loading`, or
  `decoding` on the demo images, and they lack `width`/`height` (the QR image
  already carries `width="132" height="132"`). Every visitor — including a
  390px phone at DPR 2 needing ≈350px of image — pays for 1080px originals.

## Design

Generate four JPEG derivatives from the originals, quality 80, metadata
stripped, sRGB, no crop (same 9:16 content, so `object-fit: cover` framing is
identical). Record the exact encoder/command in the implementation PR.

| Derivative | Dimensions | Proof bytes (q80) |
|---|---|---:|
| `website/assets/demo-back-primary-540.jpg` | 540×960 | 62,047 |
| `website/assets/demo-back-primary-720.jpg` | 720×1280 | 100,426 |
| `website/assets/demo-front-primary-540.jpg` | 540×960 | 105,313 |
| `website/assets/demo-front-primary-720.jpg` | 720×1280 | 170,424 |

Each demo `<img>` gets `srcset` with 540w/720w/1080w candidates (1080w = the
retained original), `src` = the 720w derivative as the no-`srcset` fallback,
`width="1080" height="1920"` (intrinsic ratio; CSS still controls display
size), and `decoding="async"`. `fetchpriority="high"` goes **only** on each
page's first hero demo image (back-primary on both pages); the index
front-primary image keeps default priority. No `loading` attribute: the hero
is above the fold and must not be deferred.

`sizes` mirrors each page's own `.phone` CSS (outer phone width; the screen
is 14–20px narrower, so this slightly over-estimates and never under-fetches):

- Index (both images):
  `sizes="(max-width: 520px) calc((100vw - 48px) * 0.44), (max-width: 900px) calc((100vw - 48px) * 0.42), (max-width: 1306px) 17vw, 222px"`
  — 44%/42% of the `.wrap` content width (24px padding each side) at the two
  breakpoints; above 900px `17vw` until it reaches the 222px clamp cap at
  1306px viewport (the 150px floor is unreachable above 900px, where
  17vw ≥ 153px).
- StoryCam:
  `sizes="(max-width: 905px) 190px, (max-width: 1257px) 21vw, 264px"`
  — the `clamp(190px, 21vw, 264px)` bounds: 21vw hits 190px at 905px viewport
  and 264px at 1257px.

Expected download: typical DPR-2 phone/desktop picks 540w — index hero
771,240 → 167,360 B (**−603,880 B, −78%**), storycam 286,587 → 62,047 B
(**−224,540 B, −78%**). DPR-3 / large screens pick 720w (−65% on both pages)
or the retained 1080w original where the slot × DPR exceeds 720px (e.g.
storycam at max width), so sharpness is never traded away. OG/Twitter meta
is unchanged: storycam keeps pointing at the 1080×1920 original, index keeps
its `banner.png`.

## Rejected

- `loading="lazy"` on hero images: delays the largest above-fold paint.
- Service worker / cache headers: GitHub Pages gives no header control and a
  worker is heavy machinery for three static images.
- Manifest screenshots: install-prompt surface, unrelated to hero download
  weight (and the native prompt already shows Play info).
- WebP/AVIF-only: smaller, but adds format-fallback markup (`<picture>`) and
  encoder variance; JPEG derivatives capture most of the win with one
  attribute change. Revisit only if hero weight is still the bottleneck.

## Honesty limits

Byte savings are proven from local q80 derivatives; the shipped files must
match dimensions and land near those bytes (encoder differences allowed, to
be reported in the PR). No claim is made about measured LCP or install lift —
that needs post-deploy field data; this design only removes provably wasted
bytes. Visual identity is by construction (same source, same crop) but still
gets the visual check below.

## Verification plan (implementation PR)

1. Derivatives: dimensions exactly 540×960 / 720×1280, bytes reported vs the
   proof table; originals byte-identical to main.
2. HTML: both pages carry the exact `srcset`/`sizes` above,
   `width`/`height`/`decoding` on all three demo images,
   `fetchpriority="high"` exactly once per page (first demo image), no
   `loading` on demo images, OG/Twitter meta untouched, alt text unchanged.
3. Deploy + live proof: fetch both live pages and each derivative URL;
   confirm 200s, content type, and that live HTML contains the new attributes.
4. Visual: screenshot both heroes at ~390px and ~1280px before/after; phone
   frames, notch, captions, and image framing unchanged, no blur at DPR 2/3.

## Guard for future hero images

Any new hero/demo image ships with 540w/720w derivatives, a `srcset` whose
`sizes` is derived from the `.phone` CSS in the same change, `width`/`height`,
`decoding="async"`, and `fetchpriority="high"` only if it is the page's first
hero image. If `.phone` widths or breakpoints change, update `sizes` in the
same PR.
