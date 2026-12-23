# Website favicon audit (lever 48)

## Proven gap

StoryCam pages used a generic inline SVG data-URI glyph (blue `#027DFD`
rounded square, two white circles), not the navy StoryCam art used on
Google Play and as the launcher icon. `privacy.html` and `latest.html` had
no icon or theme-color at all. Blog pages and `404.html` had the data-URI
icon but no apple-touch-icon; `index.html` and `storycam.html` declared
apple-touch-icon as an SVG data URI, which iOS Safari does not accept for
home-screen icons. The tree had no `website/favicon.ico`,
`website/apple-touch-icon.png`, or web manifest.

No Google Search favicon benefit is claimed: the site is a subdirectory
(`dzianisv.github.io/dual_cameras/`) on a shared host. The value is
tab, bookmark, and home-screen brand consistency and returning-visitor
recognition.

## Fix

Generated from `docs/play-assets/storycam-icon-512.png` (512x512):

- `website/favicon.ico` (16, 32, and 48 px)
- `website/apple-touch-icon.png` (180x180)
- `website/assets/icon-192.png` (192x192)
- `website/assets/icon-512.png` (512x512)
- `website/site.webmanifest` — name/short_name `StoryCam`, the 192 and
  512 icons (`purpose: any`), `theme_color`/`background_color` `#0D0B35`,
  relative `start_url`/`scope` (`.` , subpath-safe), `display: minimal-ui`
  (this is a website, not an installed app, so minimal browser UI rather
  than a standalone app claim).

All 28 website HTML pages (5 root, blog index, 22 articles) carry the
same head block, with absolute `/dual_cameras/` paths so deep 404s
resolve:

```html
<meta name="theme-color" content="#0D0B35">
<link rel="icon" href="/dual_cameras/favicon.ico" sizes="any">
<link rel="icon" type="image/png" sizes="192x192" href="/dual_cameras/assets/icon-192.png">
<link rel="apple-touch-icon" sizes="180x180" href="/dual_cameras/apple-touch-icon.png">
<link rel="manifest" href="/dual_cameras/site.webmanifest">
```

## Future-page guard

- Every new website HTML page gets the same head block above, verbatim.
- Regenerate icons from the 512 source
  (`docs/play-assets/storycam-icon-512.png`) whenever the art changes;
  never hand-edit a downscale.
- No data-URI icons (`data:image/svg+xml` icon links) on any page.

## Acceptance checks

- Scripted grep over `website/**/*.html`: 28/28 pages carry all four link
  tags plus `theme-color` `#0D0B35`; zero `data:image/svg+xml` icon links.
- Icon dimensions/format: favicon.ico contains 16/32/48; PNGs are
  180x180, 192x192, and 512x512.
- `site.webmanifest` parses as valid JSON.
- After deploy: live icon/manifest URLs return 200 with correct types.
