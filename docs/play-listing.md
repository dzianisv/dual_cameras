# StoryCam — Google Play listing text

Source for the Play Console listing. Every claim matches the v0.5.34
build — nothing invented. Short descriptions refreshed 2026-12-02
(monthly ASO refresh): the no-ads / no-watermark differentiator moved
into the short description after the Dec 2 competitor check
(growth/competitors.md) showed rival dual-camera apps carrying ads,
subscriptions, or free-tier time caps. Later the same day (#117
conversion audit) the short and full texts were keyword-aligned to
docs/aso-keywords.md: the RU short description carried no core search
phrase ("фронт и тыл" is slang) and dropped the no-watermark line, and
both full descriptions omitted the documented caption phrases
(EN "auto captions"/"subtitles"/"offline"; RU "автосубтитры"/
"субтитры на видео"). Titles changed 2026-12-04 (#117): the old
titles lacked the "Front & Back" core search phrase (ranked gap #2,
Dec 2 settle 7350661358), and the Dec 4 funnel grade found
conversion binding — title only, descriptions untouched. Dec 16 ASO
iteration: with twelve SEO articles live, impressions cooling, and
period conversion softening to 14.8%, the full descriptions now name
shipped interview/podcast, sports/travel, and background-caption use
cases already targeted by the site. Spanish (es-ES) listing added
2026-12-16 (#139 discovery lever 10): new locale surface; the text
states plainly that captions are Russian/English only. Portuguese
(pt-BR) listing added 2026-12-16 (#139 discovery lever 11): next
locale by Android market size; captions Russian/English only, stated
plainly including the short description. Hindi (hi-IN) listing
added 2026-12-16 (#139 discovery lever 12): largest remaining
Android market; captions Russian/English only, stated plainly
including the short description. Indonesian (id) listing added
2026-12-16 (#139 discovery lever 13): next Android-dominant market
after Hindi; captions Russian/English only, stated plainly
including the short description. German (de-DE) listing added
2026-12-16 (#139 discovery lever 24): next large Play market after
Indonesian; captions Russian/English only, stated plainly including
the short description.
2026-12-26 ASO fixes (issue #276, appeeky android-aso audit):
EN full description now uses the exact core phrase "dual camera"
4 times (was 0; only "dual-camera" appeared) and closes with a
CTA. No social-proof block was added, deliberately: the install
count is still too low for a proof line to help — revisit when
there is a real number. The es/pt/hi/id/de titles were extended
with each locale's #2 core phrase from docs/aso-keywords.md
(chars counted with code, all ≤ 30; id uses the core phrase
"dua kamera sekaligus" — the full #2 phrase "kamera depan
belakang" plus the brand prefix is 31 chars, over the limit). EN and RU titles unchanged
(repo rule: title changes last).
2026-12-29 ASO pass (aso skill, arnabbagxd/brand-building-skills,
applied per app-builder section 10; ordered by Den 2026-12-29):
titles rebuilt to the section-10 formula [Brand] + [primary keyword]
+ [differentiator] and filled toward 30 chars in all 7 locales —
this deliberately overrides the "title changes last" repo rule for
this pass. EN title now carries the #1 core term "Dual Camera" plus
the "No Ads" differentiator; "Front & Back" moves to the short
description (Play indexes every field, so nothing is lost). Short
descriptions lead with the primary action keyword and the top
secondary keywords in every locale. EN full description opening
rewritten keyword-front-loaded (primary keyword + primary benefit
in the first two lines); the other locales' openings already
front-load their core phrase, so they only gain the closing CTA
line the EN text already had. Deliberate deviations, kept from the
Dec 26 audit: (1) the short description repeats the title's primary
keyword — iOS logic says not to, but Play indexes all fields and
the repo strategy does this on purpose; (2) no social-proof block
in any full description — the install count is still too low for a
proof line to help, revisit when there is a real number; (3) the id
title keeps the documented core phrase "dua kamera sekaligus"
(30 chars) because brand + "kamera ganda" + the simultaneity word
is 32 chars, over the limit. Limits:
title ≤ 30 characters, short description ≤ 80 characters, full
description ≤ 4000 characters.
Keywords (docs/aso-keywords.md) are placed in the text, not submitted
separately — Play has no keyword field.

## English

**Title (30 chars):** StoryCam – Dual Camera, No Ads

**Short description (78 chars):**
Record dual camera video — front & back at once, captions, no ads or watermark

**Full description:**

StoryCam is a dual camera recorder that films the front and back
cameras at the same time — one take, one video, both sides of the
moment together in a single portrait video. Built for reaction
videos, interviews, travel vlogs, and sports clips, with auto
captions in Russian and English made on your phone.

WHAT YOU GET
• Dual camera recording in one file — front + back together,
  picture-in-picture, circle, or split layout, live swap of the
  main lens
• Live map and place name in the corner while you record — they move
  with you and are burned into the saved video
• Live filters and exposure control while you record, including
  game-look filters Vice City and San Andreas
• Auto captions on-device — subtitles in Russian and English with
  automatic language detection, or force a language for short clips;
  karaoke highlighting follows the words as they are spoken
• Silence stays silent: captions only appear where speech is detected
• Background caption jobs — finish recording and leave the app;
  progress and a Stop button stay in notifications
• Your original video is always kept; the captioned copy is saved to
  your gallery
• No account, no ads, no watermark

MADE FOR
• Interviews and video podcasts — both people in one phone video,
  with captions for the clips you share
• Cycling, running, and travel — a dual camera sports video with
  your face, the road or trail, and the live map in one take
• Reaction videos — the scene and your response together, with no
  second camera to sync in an editor

HOW IT WORKS
Captions run fully offline, entirely on your phone. The caption model (~160 MB)
downloads once, on first use, and is verified before it is trusted.
After that, everything — recording, transcription, burn-in — happens
on-device.

PLEASE NOTE
• Dual camera recording needs a phone that supports concurrent cameras
  (Pixel 6+, Galaxy S22+ and similar). StoryCam checks your phone and
  tells you if it can't do both at once.
• Concurrent capture is capped at about 720p by the camera system.
• Automatic language detection is least reliable on single words — use
  the language picker for short clips.

Free, no account, no ads. Your videos stay on your phone.

Download StoryCam today — film both sides of the moment.

---

## Русский

**Название (30 символов):** StoryCam: двойная камера сразу

**Краткое описание (79 символов):**
Снимайте видео с двух камер сразу — автосубтитры, без рекламы и водяных знаков.

**Полное описание:**

Снимайте передней и задней камерами одновременно — один дубль, одно
видео. StoryCam — это запись с двух камер сразу для видео-реакций,
интервью, travel-влогов и спортивных клипов: обе стороны момента в
одном вертикальном видео, с субтитрами на русском и английском прямо
на устройстве.

ЧТО ВЫ ПОЛУЧАЕТЕ
• Запись с двух камер в одном файле — картинка в картинке, круг или
  разделение экрана, переключение основной камеры на лету
• Живая карта и название места в углу во время записи — они движутся
  за вами и записываются прямо в сохранённое видео
• Живые фильтры и управление экспозицией во время записи, включая
  игровые фильтры Vice City и San Andreas
• Автосубтитры на устройстве — субтитры на видео на русском и
  английском; автоматическое определение языка или принудительный
  выбор языка для коротких клипов; подсветка караоке следует за словами
• Тишина остаётся тишиной: субтитры появляются только там, где есть речь
• Фоновые субтитры — закончите запись и выйдите из приложения;
  прогресс и кнопка «Стоп» останутся в уведомлениях
• Оригинальное видео всегда сохраняется; копия с субтитрами — в галерее
• Без аккаунта, без рекламы, без водяных знаков

ДЛЯ ЧЕГО
• Интервью и видеоподкасты — оба собеседника в одном видео с
  телефона, с субтитрами для коротких клипов
• Велосипед, бег и путешествия — ваше лицо, дорога или трасса и
  живая карта в одном дубле
• Видео-реакции — сцена и ваша реакция вместе, без второй камеры и
  синхронизации в редакторе

КАК ЭТО РАБОТАЕТ
Автосубтитры создаются полностью на вашем телефоне — офлайн. Модель (~160 МБ)
скачивается один раз при первом запуске и проверяется перед
использованием. После этого всё — запись, распознавание, вжигание
субтитров — происходит на устройстве.

ОБРАТИТЕ ВНИМАНИЕ
• Запись с двух камер требует телефона с поддержкой одновременной
  работы камер (Pixel 6+, Galaxy S22+ и подобные). StoryCam проверит
  ваш телефон и скажет, если он не может снимать обеими камерами сразу.
• При одновременной съёмке разрешение ограничено системой камер
  (около 720p).
• Автоопределение языка хуже всего работает на одиночных словах —
  выбирайте язык вручную для коротких клипов.

Бесплатно, без аккаунта, без рекламы. Ваши видео остаются на телефоне.

Скачайте StoryCam сегодня — снимайте обе стороны момента.

---

## Español

**Título (29 caracteres):** StoryCam: doble cámara gratis

**Descripción corta (76 caracteres):**
Graba con doble cámara: frontal y trasera a la vez, subtítulos, sin anuncios

**Descripción completa:**

Graba con la cámara frontal y la trasera al mismo tiempo — una toma,
un vídeo. StoryCam es una grabadora de doble cámara para vídeos de
reacción, entrevistas, vlogs de viaje y clips deportivos: los dos
lados del momento juntos en un solo vídeo vertical, con subtítulos
automáticos en ruso e inglés generados en el propio teléfono.

QUÉ OBTIENES
• Grabación frontal + trasera en un solo archivo — imagen en imagen,
  círculo o pantalla dividida, cambio de cámara principal en directo
• Mapa en vivo y nombre del lugar en una esquina mientras grabas —
  se mueven contigo y quedan grabados en el vídeo guardado
• Filtros en vivo y control de exposición mientras grabas, incluidos
  los filtros de estilo videojuego Vice City y San Andreas
• Subtítulos automáticos en el dispositivo — en ruso e inglés (todavía
  no en español), con detección automática de idioma o idioma forzado
  para clips cortos; el resaltado karaoke sigue las palabras al hablar
• El silencio sigue en silencio: los subtítulos solo aparecen donde
  hay voz
• Subtítulos en segundo plano — termina de grabar y sal de la app;
  el progreso y un botón de detener quedan en las notificaciones
• Tu vídeo original siempre se conserva; la copia con subtítulos se
  guarda en tu galería
• Sin cuenta, sin anuncios, sin marca de agua

PENSADO PARA
• Entrevistas y videopodcasts — las dos personas en un vídeo de un
  solo teléfono, con subtítulos para los clips que compartas
• Ciclismo, running y viajes — tu cara, la carretera o el sendero y
  el mapa en vivo en una sola toma
• Vídeos de reacción — la escena y tu respuesta juntas, sin una
  segunda cámara que sincronizar en un editor

CÓMO FUNCIONA
Los subtítulos se generan totalmente sin conexión, en tu teléfono. El
modelo de subtítulos (~160 MB) se descarga una vez, en el primer uso,
y se verifica antes de confiar en él. Después, todo — grabación,
transcripción e incrustación de subtítulos — ocurre en el dispositivo.

TEN EN CUENTA
• La grabación con doble cámara necesita un teléfono compatible con
  cámaras simultáneas (Pixel 6+, Galaxy S22+ y similares). StoryCam
  comprueba tu teléfono y te avisa si no puede grabar con ambas a la vez.
• La grabación simultánea está limitada a unos 720p por el sistema
  de cámaras.
• La detección automática de idioma es menos fiable con palabras
  sueltas — usa el selector de idioma para clips cortos.

Gratis, sin cuenta, sin anuncios. Tus vídeos se quedan en tu teléfono.

Descarga StoryCam hoy: graba los dos lados del momento.

---

## Português

**Título (pt-BR, 30 caracteres):** StoryCam: câmera dupla sem ads

**Descrição curta (77 caracteres):**
Grave câmera dupla: frontal e traseira ao mesmo tempo, legendas, sem anúncios

**Descrição completa:**

Grave com a câmera frontal e a traseira ao mesmo tempo — uma tomada,
um vídeo. StoryCam é um gravador de câmera dupla para vídeos de
reação, entrevistas, vlogs de viagem e clipes esportivos: os dois
lados do momento juntos em um único vídeo vertical, com legendas
automáticas em russo e inglês geradas no próprio celular.

O QUE VOCÊ RECEBE
• Gravação frontal + traseira em um único arquivo — imagem em imagem,
  círculo ou tela dividida, troca da câmera principal ao vivo
• Mapa ao vivo e nome do lugar em um canto enquanto você grava — eles
  se movem com você e ficam gravados no vídeo salvo
• Filtros ao vivo e controle de exposição enquanto grava, incluindo
  os filtros estilo videogame Vice City e San Andreas
• Legendas automáticas no aparelho — em russo e inglês (ainda não em
  português), com detecção automática de idioma ou idioma forçado
  para clipes curtos; o destaque karaokê acompanha as palavras
  conforme são faladas
• O silêncio continua silêncio: as legendas só aparecem onde há voz
• Legendas em segundo plano — termine de gravar e saia do app; o
  progresso e um botão de parar ficam nas notificações
• Seu vídeo original é sempre mantido; a cópia com legendas é salva
  na sua galeria
• Sem conta, sem anúncios, sem marca d'água

FEITO PARA
• Entrevistas e videopodcasts — as duas pessoas em um vídeo de um
  único celular, com legendas para os clipes que você compartilhar
• Ciclismo, corrida e viagens — seu rosto, a estrada ou a trilha e o
  mapa ao vivo em uma única tomada
• Vídeos de reação — a cena e a sua reação juntas, sem uma segunda
  câmera para sincronizar em um editor

COMO FUNCIONA
As legendas são geradas totalmente offline, no seu celular. O modelo
de legendas (~160 MB) é baixado uma vez, no primeiro uso, e
verificado antes de ser usado. Depois disso, tudo — gravação,
transcrição e incorporação das legendas — acontece no aparelho.

OBSERVE
• A gravação com câmera dupla precisa de um celular compatível com
  câmeras simultâneas (Pixel 6+, Galaxy S22+ e similares). O StoryCam
  verifica seu celular e avisa se ele não consegue gravar com as duas
  ao mesmo tempo.
• A gravação simultânea é limitada a cerca de 720p pelo sistema de
  câmeras.
• A detecção automática de idioma é menos confiável com palavras
  soltas — use o seletor de idioma para clipes curtos.

Grátis, sem conta, sem anúncios. Seus vídeos ficam no seu celular.

Baixe o StoryCam hoje: grave os dois lados do momento.

---

## हिन्दी

**शीर्षक (hi-IN, 29 अक्षर):** StoryCam: डुअल कैमरा रिकॉर्डर

**संक्षिप्त विवरण (80 अक्षर):**
आगे-पीछे एक साथ रिकॉर्ड करें — डुअल कैमरा, रूसी/अंग्रेज़ी कैप्शन, बिना विज्ञापन।

**पूर्ण विवरण:**

आगे और पीछे के कैमरे से एक साथ रिकॉर्ड करें — एक टेक, एक वीडियो।
StoryCam रिएक्शन वीडियो, इंटरव्यू, ट्रैवल व्लॉग और स्पोर्ट्स क्लिप के
लिए डुअल कैमरा रिकॉर्डर है: पल के दोनों पहलू एक ही वर्टिकल वीडियो
में, फ़ोन पर ही बने रूसी और अंग्रेज़ी कैप्शन के साथ।

आपको क्या मिलता है
• एक ही फ़ाइल में आगे + पीछे रिकॉर्डिंग — पिक्चर-इन-पिक्चर, सर्कल
  या स्प्लिट लेआउट, मुख्य कैमरा लाइव बदलें
• रिकॉर्डिंग के दौरान कोने में लाइव मैप और जगह का नाम — ये आपके
  साथ चलते हैं और सेव किए गए वीडियो में दर्ज हो जाते हैं
• रिकॉर्डिंग के दौरान लाइव फ़िल्टर और एक्सपोज़र कंट्रोल, Vice City
  और San Andreas गेम-लुक फ़िल्टर सहित
• डिवाइस पर ऑटो कैप्शन — रूसी और अंग्रेज़ी में (अभी हिंदी में नहीं),
  ऑटोमैटिक भाषा पहचान के साथ या छोटे क्लिप के लिए भाषा चुनकर;
  कराओके हाइलाइट बोले गए शब्दों के साथ चलता है
• खामोशी खामोश रहती है: कैप्शन सिर्फ़ वहीं आते हैं जहाँ आवाज़ है
• बैकग्राउंड कैप्शन जॉब — रिकॉर्डिंग खत्म करके ऐप से बाहर निकलें;
  प्रोग्रेस और Stop बटन नोटिफ़िकेशन में रहते हैं
• आपका ओरिजिनल वीडियो हमेशा सुरक्षित रहता है; कैप्शन वाली कॉपी
  आपकी गैलरी में सेव होती है
• कोई अकाउंट नहीं, कोई विज्ञापन नहीं, कोई वॉटरमार्क नहीं

किसके लिए बनाया गया है
• इंटरव्यू और वीडियो पॉडकास्ट — दोनों लोग एक ही फ़ोन के वीडियो में,
  शेयर करने वाले क्लिप के लिए कैप्शन के साथ
• साइक्लिंग, रनिंग और यात्रा — आपका चेहरा, सड़क या ट्रेल और लाइव
  मैप एक ही टेक में
• रिएक्शन वीडियो — सीन और आपकी प्रतिक्रिया साथ-साथ, एडिटर में
  सिंक करने के लिए दूसरे कैमरे के बिना

यह कैसे काम करता है
कैप्शन पूरी तरह ऑफ़लाइन, आपके फ़ोन पर ही बनते हैं। कैप्शन मॉडल
(~160 MB) पहली बार इस्तेमाल पर एक बार डाउनलोड होता है और भरोसा
करने से पहले जाँचा जाता है। उसके बाद सब कुछ — रिकॉर्डिंग,
ट्रांसक्रिप्शन, कैप्शन दर्ज करना — डिवाइस पर ही होता है।

कृपया ध्यान दें
• डुअल-कैमरा रिकॉर्डिंग के लिए एक साथ दोनों कैमरे सपोर्ट करने
  वाला फ़ोन चाहिए (Pixel 6+, Galaxy S22+ और इसी तरह के)। StoryCam
  आपके फ़ोन की जाँच करता है और बताता है अगर वह दोनों एक साथ नहीं
  चला सकता।
• एक साथ कैप्चर कैमरा सिस्टम द्वारा लगभग 720p तक सीमित है।
• ऑटोमैटिक भाषा पहचान अकेले शब्दों पर सबसे कम भरोसेमंद है —
  छोटे क्लिप के लिए भाषा चुनने वाला विकल्प इस्तेमाल करें।

मुफ़्त, कोई अकाउंट नहीं, कोई विज्ञापन नहीं। आपके वीडियो आपके फ़ोन पर रहते हैं।

StoryCam आज ही डाउनलोड करें — पल के दोनों पहलू कैद करें।

---

## Bahasa Indonesia

**Judul (id, 30 karakter):** StoryCam: dua kamera sekaligus

**Deskripsi singkat (77 karakter):**
Rekam kamera ganda: depan & belakang sekaligus, takarir otomatis, tanpa iklan

**Deskripsi lengkap:**

Rekam kamera depan dan belakang sekaligus — satu take, satu video.
StoryCam adalah perekam kamera ganda untuk video reaksi, wawancara,
vlog perjalanan, dan klip olahraga: kedua sisi momen dalam satu
video vertikal, dengan takarir Rusia dan Inggris yang dibuat di
ponsel Anda.

Yang Anda dapatkan
• Rekaman depan + belakang dalam satu file — picture-in-picture,
  lingkaran, atau tata letak split, ganti kamera utama secara live
• Peta live dan nama tempat di pojok saat merekam — ikut bergerak
  bersama Anda dan tercetak ke video yang tersimpan
• Filter live dan kontrol eksposur saat merekam, termasuk filter
  gaya game Vice City dan San Andreas
• Takarir otomatis di perangkat — dalam bahasa Rusia dan Inggris
  (belum bahasa Indonesia), dengan deteksi bahasa otomatis atau
  pilih bahasa untuk klip pendek; sorotan karaoke mengikuti kata
  yang diucapkan
• Keheningan tetap hening: takarir hanya muncul di tempat ada suara
• Tugas takarir latar belakang — selesai merekam lalu keluar dari
  aplikasi; progres dan tombol Stop tetap ada di notifikasi
• Video asli Anda selalu aman; salinan bertakarir tersimpan ke galeri
• Tanpa akun, tanpa iklan, tanpa watermark

Dibuat untuk
• Wawancara dan podcast video — dua orang dalam video satu ponsel,
  dengan takarir untuk klip yang siap dibagikan
• Bersepeda, lari, dan perjalanan — wajah Anda, jalan atau jalur,
  dan peta live dalam satu take
• Video reaksi — adegan dan reaksi Anda berdampingan, tanpa kamera
  kedua untuk disinkronkan di editor

Cara kerjanya
Takarir dibuat sepenuhnya offline, di ponsel Anda. Model takarir
(~160 MB) diunduh sekali saat pertama digunakan dan diverifikasi
sebelum dipercaya. Setelah itu semuanya — perekaman, transkripsi,
pencetakan takarir — terjadi di perangkat.

Perlu diperhatikan
• Rekaman kamera ganda butuh ponsel yang mendukung kedua kamera
  sekaligus (Pixel 6+, Galaxy S22+, dan sejenisnya). StoryCam
  memeriksa ponsel Anda dan memberi tahu jika tidak bisa menjalankan
  keduanya bersamaan.
• Perekaman bersamaan dibatasi sistem kamera hingga sekitar 720p.
• Deteksi bahasa otomatis paling tidak andal pada kata tunggal —
  gunakan pilihan bahasa untuk klip pendek.

Gratis, tanpa akun, tanpa iklan. Video Anda tetap di ponsel Anda.

Unduh StoryCam hari ini — rekam kedua sisi momen.

---

## Deutsch

**Titel (de-DE, 29 Zeichen):** StoryCam: Doppelkamera gratis

**Kurzbeschreibung (76 Zeichen):**
Doppelkamera: beide Kameras gleichzeitig aufnehmen, Untertitel, ohne Werbung

**Vollständige Beschreibung:**

Front- und Rückkamera gleichzeitig aufnehmen — ein Take, ein Video.
StoryCam ist eine Doppelkamera-App für Reaktionsvideos, Interviews,
Reise-Vlogs und Sportclips: beide Seiten des Moments in einem
vertikalen Video, mit Untertiteln auf Russisch und Englisch, die
direkt auf Ihrem Handy entstehen.

Was Sie bekommen
• Front- + Rückkamera in einer Datei — Bild-in-Bild, Kreis oder
  Split-Layout, Hauptkamera live wechseln
• Live-Karte und Ortsname in der Ecke während der Aufnahme — bewegt
  sich mit Ihnen und wird ins gespeicherte Video eingebrannt
• Live-Filter und Belichtungssteuerung während der Aufnahme,
  darunter die Spiel-Filter Vice City und San Andreas
• Automatische Untertitel auf dem Gerät — auf Russisch und Englisch
  (noch nicht auf Deutsch), mit automatischer Spracherkennung oder
  Sprachauswahl für kurze Clips; Karaoke-Hervorhebung folgt den
  gesprochenen Wörtern
• Stille bleibt still: Untertitel erscheinen nur, wo gesprochen wird
• Untertitel-Jobs im Hintergrund — Aufnahme beenden und die App
  verlassen; Fortschritt und Stopp-Button bleiben in der
  Benachrichtigung
• Ihr Originalvideo ist immer sicher; die Kopie mit Untertiteln
  landet in der Galerie
• Kein Konto, keine Werbung, kein Wasserzeichen

Gemacht für
• Interviews und Video-Podcasts — zwei Personen in einem
  Handy-Video, mit Untertiteln für teilbare Clips
• Radfahren, Laufen und Reisen — Ihr Gesicht, die Straße oder der
  Trail und die Live-Karte in einem Take
• Reaktionsvideos — Szene und Ihre Reaktion nebeneinander, ohne
  zweite Kamera, die im Editor synchronisiert werden müsste

So funktioniert es
Die Untertitel entstehen komplett offline, auf Ihrem Handy. Das
Untertitel-Modell (~160 MB) wird bei der ersten Verwendung einmal
heruntergeladen und vor dem Einsatz geprüft. Danach passiert alles
— Aufnahme, Transkription, Einbrennen der Untertitel — auf dem
Gerät.

Bitte beachten
• Doppelkamera-Aufnahmen brauchen ein Handy, das beide Kameras
  gleichzeitig unterstützt (Pixel 6+, Galaxy S22+ und ähnliche).
  StoryCam prüft Ihr Handy und sagt Ihnen, wenn es beide nicht
  gleichzeitig betreiben kann.
• Gleichzeitige Aufnahmen sind vom Kamerasystem auf etwa 720p
  begrenzt.
• Automatische Spracherkennung ist bei einzelnen Wörtern am
  unzuverlässigsten — nutzen Sie für kurze Clips die Sprachauswahl.

Kostenlos, kein Konto, keine Werbung. Ihre Videos bleiben auf Ihrem
Handy.

Laden Sie StoryCam heute herunter — filmen Sie beide Seiten des
Moments.
