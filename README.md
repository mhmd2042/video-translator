# مترجم الفيديو

تطبيق أندرويد يترجم فيديوهاتك ويركب الترجمة عليها مباشرة. شغال بشكل كامل مجاناً وبدون إنترنت للتفريغ — الإنترنت يُستخدم للترجمة بس.

## إيش يسوي؟

1. تختار فيديو من جهازك
2. التطبيق يستخرج الصوت ويفرغ الكلام (Whisper — شغال على الجوال نفسه)
3. يرسل النص للخادم يترجمه لأي لغة
4. يحرق الترجمة على الفيديو ويحفظه عندك

- يشتغل مع **+50 لغة** (عربي، إنجليزي، فرنسي، ياباني...)
- التفريغ **خصوصي 100%** — الصوت ما يطلع من جهازك
- حرق الترجمة **جودة عالية** (CRF 18، خط واضح مع حدود)
- يدعم **ترجمة الروايات** (TXT/EPUB) و**المانغا/المانهوا**

## إيش تحتاج؟

- جوال أندرويد (التطبيق)
- سيرفر (يشتغل على أي جهاز لينوكس أو حتى جوال عبر Termux)

## تركيب التطبيق

```bash
cd app
flutter pub get
flutter build apk --release
```

> **ملاحظة عن whisper_kit:** الحزمة اللي يستخدمها التطبيق للتفريغ على الجوال فيها مشكلتين:
> 1. إصدار NDK المثبت خطأ — لازم تغيّره لـ `28.2.13676358` في `build.gradle.kts`
> 2. وضع `language: "auto"` ما يشتغل صح — لازم ت投稿 `detect_language = false` في `main.cpp`
>
> التفاصيل في `scripts/patch_whisper_kit.sh`

## تركيب السيرفر

السيرفر مكتوب بـ Python عادي (stdlib فقط + ffmpeg) — ما يحتاج FastAPI ولا حزم معقدة.

### على Termux (جوال أندرويد):

```bash
pkg install python ffmpeg tesseract
cp s8_server.py doc_translator.py ~/project/
cd ~/project
python s8_server.py    # يشتغل على 0.0.0.0:8001
```

### على أي سيرفر لينوكس:

```bash
apt install python3 ffmpeg tesseract-ocr tesseract-ocr-ara tesseract-ocr-eng
python3 s8_server.py
```

### نقاط الوصول الرئيسية:

| الطريقة | الرابط | الوصف |
|----------|--------|-------|
| GET | `/health` | هل السيرفر شغّال؟ |
| GET | `/languages` | اللغات المتاحة |
| POST | `/translate-batch` | ترجمة نصوص |
| POST | `/burn` | حرق SRT على فيديو |
| POST | `/translate-novel` | ترجمة رواية TXT/EPUB |
| POST | `/translate-manga` | ترجمة صور مانغا |
| GET | `/` | لوحة متابعة (داشبورد) |

## الهيكل

```
translator/
├── app/                  # تطبيق Flutter
│   ├── lib/
│   │   ├── screens/      # الشاشات (رئيسية + المستندات)
│   │   ├── services/     # الاتصال بالسيرفر + التفريغ المحلي
│   │   ├── providers/    # إدارة الحالة (Riverpod)
│   │   ├── models/       # نماذج البيانات
│   │   └── widgets/      # عناصر الواجهة
│   └── pubspec.yaml
├── s8/                   # السيرفر
│   ├── s8_server.py      # السيرفر الرئيسي
│   ├── doc_translator.py # مترجم الروايات والمانغا
│   ├── control_server.py # لوحة التحكم
│   └── watchdog.sh       # مراقبة وإعادة تشغيل تلقائية
└── README.md
```

## تقنيات التطبيق

- **Flutter** — واجهة أندرويد
- **whisper_kit** (whisper.cpp) — تفريغ الكلام على الجوال
- **Riverpod** — إدارة حالة التطبيق
- **Google Translate** (مجاني) — الترجمة الأساسية
- **Bing Translate** ( عبر deep-translator) — بديل
- **MyMemory** — بديل أخير

## تقنيات السيرفر

- **Python stdlib** — بدون FastAPI أو Django
- **ffmpeg** — حرق الترجمة (CRF 18, preset slow)
- **Tesseract** — OCR للمانغا
- **deep-translator** — ترجمة Bing كخيار إضافي

## الرخصة

MIT — استخدمه وتعلّم منه وطوّره какما تحب.


## ملاحظة: السيرفر المرجعي هو `s8/`

السيرفر المرجعي للمشروع هو `s8/s8_server.py` ويعمل على جوال Termux (Galaxy S8+)
ويُستخدم تجريبياً عبر Tailscale فقط.
مجلد `backend/` (FastAPI) **مهمل**: لا يُشغَّل ولا يُنشر، وبلا مصادقة إطلاقاً،
ويُحتفظ به للمرجع فقط.
التدفق العامل هو: تفريغ على الجهاز ← `POST /translate-batch` ← `POST /burn`.
مسار `POST /upload` في سيرفر `s8` غير منفذ ويعيد `501`.

## نسخة التجربة (debug)
نسخة التجربة تبنى بامر flutter build apk --debug وتوقع بمفاتيح debug
المضمنة في app/android/app/build.gradle.kts - هذا مقصود للتجربة
المباشرة على جهاز واحد فقط. لنشر المتجر يلزم keystore خاص وربطه عبر
ملف key.properties (مستثنى في .gitignore) قبل اي بناء release.
