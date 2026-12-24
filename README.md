# NetToolbox

## البناء
    make clean && make FINALPACKAGE=1
الناتج: .theos/obj/NetToolbox.dylib

## التركيب بدون جلبريك
احقن الملف في IPA مفكوك التشفير لتطبيق يحق لك تعديله (مثل Sideloadly: Inject dylibs)، ثم وقّعه وثبته.
لا يحتاج Substrate.

## تغيير DNS
اختر ملف التعريف من القسم ٦ واحفظه في "الملفات"، ثم افتحه وثبته من الإعدادات.
إذا لم يظهر في الإعدادات فأرسله لنفسك وافتحه عبر Safari أو البريد.
