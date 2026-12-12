# مترجم TSV

تطبيق آيفون يترجم ملفات TSV من الإنجليزية إلى العربية. بيغيّر عمود `text` بس؛ الـ Id وباقي الأعمدة ورموز اللعبة بتضل متل ما هية.

## خطوات TestFlight (مرة وحدة)

1. **Bundle ID:** [developer.apple.com](https://developer.apple.com/account/resources/identifiers/list) ← Identifiers ← + ← App IDs ← App ← Explicit: `com.malekalhamwe56.tsvtranslator`
2. **التطبيق:** [App Store Connect](https://appstoreconnect.apple.com/apps) ← + ← New App ← iOS، اختار نفس الـ Bundle ID. الاسم لازم ما يكون محجوز لحدا.
3. **مفتاح الرفع:** App Store Connect ← Users and Access ← Integrations ← App Store Connect API ← + بصلاحية **Admin**. نزّل ملف `.p8` (بينزل مرة وحدة)، وانسخ Key ID و Issuer ID.
4. **Team ID:** developer.apple.com/account ← Membership details.
5. **أسرار GitHub:** بهالمستودع Settings ← Secrets and variables ← Actions ← New repository secret:

| الاسم | القيمة |
|---|---|
| `APPLE_TEAM_ID` | Team ID |
| `ASC_KEY_ID` | Key ID |
| `ASC_ISSUER_ID` | Issuer ID |
| `ASC_PRIVATE_KEY` | محتوى ملف `.p8` كامل |

6. **البناء:** Actions ← iOS ← Run workflow. بعد البناء استنى Apple تعالج النسخة، وبعدين ضيف حالك Internal Tester بتبويب TestFlight.

لا تبعت ملف `.p8` ولا مفتاح API لأي حدا، ولا تحطهم بالكود.

## استعمال التطبيق

حط مفتاح API من [console.anthropic.com](https://console.anthropic.com) (الدفع منفصل عن اشتراك Claude)، اختار الملف واللهجة، وترجم. للملف الكبير استعمل «ترجمة الملف كله بالخلفية»، وشوف التكلفة قبل ما تبعت.
