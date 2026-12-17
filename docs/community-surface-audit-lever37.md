# GitHub community surface audit — lever 37 (2026-12-17)

Scope: public GitHub community surfaces not covered by levers 27–36 —
`CONTRIBUTING.md`, `.github/ISSUE_TEMPLATE/*`, `distribution/whatsnew/*`.
No SEO article, locale, or listing change (CEO decision 2026-12-16);
pcqpcq + fluttergems channel execution stays held for the Dec 18+ funnel
grade. The held channel submissions link this repo, so its contributor
surfaces are part of the discovery path.

## Proven stale, fixed in this PR

- `CONTRIBUTING.md` claimed "on-device multilingual captions".
  Captions are Russian/English only — the same false claim removed from
  the v0.5.27 release body in lever 31. Now stated plainly.
- `CONTRIBUTING.md` told external contributors "this machine has no
  Flutter/Android SDK" — internal wording, meaningless publicly.
  Replaced with neutral CI guidance.
- Bug report template version example was `v0.5.3`; Play is 0.5.27
  (staged rollout at 20%). Example updated and points at the Play
  listing or release tag.

## Checked clean

- `distribution/whatsnew/en-US.txt` / `ru-RU.txt`: current release
  bullets, captions stated as Russian/English, no ratings/downloads
  claims.
- Feature request template and issue-template config (website contact
  link): accurate, no stale claims.
- `CONTRIBUTING.md` CI claim verified: `build-apk.yml` runs
  `flutter analyze` and `flutter test`.
- Repo metadata (description, homepage, topics) was fixed in lever 30
  and still reads correctly.

## Guard

Before any channel submission executes, grep the repo's public docs for
`multilingual` — captions must always be described as Russian/English
only.
