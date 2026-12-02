# Play screenshot cards — 2026-12-02

10 cards, 1080×1920 (promotion-eligible size), EN + RU, 5 slots each.
Rebuild of the 2026-11-21 bundle: slots 1, 2 and 4 rebuilt with
real-content screens (the 2026-11-21 cards showed the emulator's
synthetic test-pattern preview and failed the critic, but shipped to
the live listing on 2026-11-26 under #119). Slots 3 and 5 are
unchanged from 2026-11-21 (UI-led; they passed the 2026-11-21
critic — the 2026-12-02 critic recorded a pre-existing slot-3
defect, half-clipped 1080p/4K chips, as a residual on #124; it is
outside this upload's scope and slot 3 stays live unchanged). Same order,
copy and brand as 2026-11-21. See `CRITIC.md` in this folder for the
verdicts. Tracked in #124.

| Slot | EN headline | RU headline | Source |
| --- | --- | --- | --- |
| 1 | You and the scene, one take. | Вы и сцена — один дубль. | rebuilt: demo output frame + 0.5.17 UI |
| 2 | Your route, right on screen. | Ваш маршрут — прямо на экране. | rebuilt: demo frame + genuine map crop |
| 3 | Captions that keep up. | Субтитры успевают за вами. | 2026-11-21, unchanged |
| 4 | Make it look like a movie. | Сделайте это похожим на кино. | rebuilt: demo frame, Vice City grade |
| 5 | Shot. Shared. Done. | Снято. Отправлено. Готово. | 2026-11-21, unchanged |

Method (honesty basis): preview content is the app's own real demo
output frame (`website/assets/demo-back-primary.jpg`, back camera
full-frame + selfie inset), already public on the StoryCam site —
actual dual-camera output, not stock imagery. The map circle is
cropped from a genuine emulator capture taken with a Sierra Nevada
geo fix (CI run 46810248909), so the map coheres with the alpine
demo scene; the place pill ("Yosemite Village, California") and
the OSM attribution are redrawn from the `map_circle.dart` styles
at the genuine position. Header, filter row, record controls and
bottom menu are redrawn to match the genuine 0.5.17 captures'
measured geometry and enabled/disabled styling, with translucent
values (white54/white38/black54) composited at their source
alphas. Each slot's grade matches its selected filter, replicated
from the app's shader formula with the real `GradeParams`: slot 1
Moody, slot 4 Vice City; slot 2 selects Original and is ungraded.
Every depicted feature exists in v0.5.19.

Build: `~/workspace/storycam/play-cards/build_screens_20261202.py`
(screens) + `build_cards_20261202.py` (cards), PIL.
Published copies for Notion embeds: `website/play-cards/2026-12-02/`.

Upload: slots 1, 2 and 4 (EN + RU) replace the live test-pattern
cards in Play Console; slots 3 and 5 stay. See #124 for the Console
submission state.
