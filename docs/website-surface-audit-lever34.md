# Website surface audit — lever 34 (2026-12-17)

Audit of remaining public surfaces at main `dc781d7`: website secondary pages
(`index.html`, `storycam.html`, `privacy.html`, `latest.html`), `llms.txt`,
`llms-full.txt`, `sitemap.xml`, `robots.txt`, blog hub, and all 22 blog
articles. Checked against: Play production 0.5.27 staged rollout 20%,
captions Russian/English only, no invented ratings/downloads.

## Clean

- Version claims read 0.5.27 (staged/rolling out) on root, storycam.html,
  privacy.html, latest.html, llms files, blog hub, and all 23
  `softwareVersion` JSON-LD blocks.
- `sitemap.xml` lists all 22 articles plus root, storycam.html, blog hub,
  privacy.html.
- Captions stated as Russian/English only consistently; no ratings or
  download-count claims anywhere.

## Proven stale, fixed in this PR

1. `website/blog/intervyu-na-odin-telefon.html` said version 0.5.26
   (vc33, superseded 2026-12-16) → 0.5.27.
2. `website/llms.txt` blog language list omitted German (German article
   landed in lever 26) → German added.
3. "Six languages" → seven in `website/llms-full.txt`, blog hub
   og:description, and the map / compatibility / short-form articles.

## Guard for future levers

When a new article language or release lands, grep `website/` for the old
language count and the previous version string before settling the lever:
`grep -rn 'six languages\|0.5.<prev>' website/`.
