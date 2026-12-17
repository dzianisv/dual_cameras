# Privacy policy surface audit (lever 36, 2026-12-17)

Audited `website/privacy.html` body against main code (only its
metadata was checked in lever 35). Two proven stale claims fixed:

1. Caption-model download named Hugging Face only.
   `model_manager.dart` rotates across sources: Hugging Face primary,
   GitHub `models-v1` release mirror fallback. IP exposure to
   github.com was undisclosed. Policy now names both sources.
2. Crash reporting was called "opt-in". It is build-enabled via the
   `SENTRY_DSN` dart-define; there is no user opt-in. Wording fixed.

Effective date bumped to 17 December 2026 per the policy's Changes
clause. Rest checked clean: version 0.5.27, PostHog events list,
location only to OpenStreetMap tile/Nominatim servers, videos stay
on device, captions Russian/English product claims unaffected
(policy makes no caption-language claim).

Guard: when a download source, analytics event, or crash-reporting
gate changes in code, update privacy.html in the same PR.
