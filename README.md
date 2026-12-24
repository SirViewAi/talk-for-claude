# Jarvis

Mac'inde yaşayan sesli asistan. Konuşursun, anlar; ekranını görür, programları açıp kapatır, fareyi ve klavyeyi kullanır, monitörler arasında geçer ve "şuraya bak" diyerek ekrana işaret çizer. Beyni Claude API'dir; istersen NVIDIA'nın ücretsiz modeliyle de çalışır.

macOS 26 veya üstü ister. Apple silicon bir Mac'te, macOS 27.3 ve Xcode 27.3 ile denendi.

## Kurulum

Önce iki şey gerekir:

- **Xcode.** App Store'dan kur ve bir kez açıp istediği bileşenleri yüklemesini bekle.
- **Bir API hesabı.** Önerilen Claude'dur: [platform.claude.com](https://platform.claude.com) adresinde hesap aç ve Billing bölümünden kredi yükle. Claude.ai aboneliği bunun yerine geçmez. Ücretsiz denemek için [build.nvidia.com](https://build.nvidia.com/settings/api-keys) anahtarı da olur.

Sonra Terminal'i aç, bu klasöre geç ve uygulamayı oluştur:

```sh
cd talk-for-claude            # klasörü nereye indirdiysen
./scripts/build-app.sh --run
```

Uygulama `build/Jarvis.app` içinde oluşur; istersen Uygulamalar klasörüne taşı. İlk açılışta ayarlar penceresi gelir:

1. Modeli seç ve [API anahtarını](https://platform.claude.com/settings/keys) yapıştır. Anahtar, Anahtar Zinciri'nde saklanır. Kaydederken modele tek kelimelik bir soru sorulur, böylece kredin olup olmadığı da belli olur. Claude anahtarın yoksa ve OpenCode'da NVIDIA anahtarın kayıtlıysa "Ücretsiz başla"ya bas: modeli ve anahtarı kendisi ayarlar. Elle yapmak için model olarak Nemotron'u seçip anahtarı yapıştır.
2. Üç izni ver: mikrofon, ekran kaydı, erişilebilirlik. Ekran kaydı, uygulama yeniden başlayınca geçerli olur.

Her şey tamam olunca Jarvis "Hazırım" der. Dock'ta simgesi yoktur: ekranın altındaki damlada ve menü çubuğundaki damla simgesinde yaşar, ayarlar da o menüdedir.

## Kullanım

| Ne yapmak istiyorsun | Nasıl |
| --- | --- |
| Konuşmak | "Jarvis, …" de. Cevaptan sonra birkaç saniye adını söylemeden devam edebilirsin. |
| Adını söylemeden konuşmak | <kbd>⌃</kbd><kbd>⌥</kbd><kbd>Boşluk</kbd> tuşlarını basılı tut ya da damlaya tıkla. |
| Durdurmak | <kbd>Esc</kbd>, "Jarvis dur" ya da Durdur düğmesi. |
| Kontrolü geri almak | O fareyi ya da klavyeyi kullanırken fareyi oynat, tıkla, kaydır ya da bir tuşa bas. |
| Yazarak sormak | İmleci damlanın üstüne götür ya da menüden "Yazarak sor…" de. |

Örnekler: "Jarvis, Spotify'ı aç", "şu pencereyi diğer ekrana taşı", "bu hata ne demek", "wifi ayarı nerede, göster", "ekranımı izle, indirme bitince söyle", "beş dakika sonra çayı hatırlat", "daha yavaş konuş".

Damlanın rengi ne yaptığını söyler: gri bekliyor, turkuaz dinliyor, sarı düşünüyor, lacivert konuşuyor, kırmızı bilgisayarı kullanıyor. Kırmızıyken kullandığı ekranın kenarı da kırmızı olur. Ekranını izlerken menü çubuğundaki simge göze dönüşür.

Çizdiği işaretler, gösterdiği yere tıklayınca ya da yarım dakika sonra kaybolur.

## Neyi gönderir, ne harcar

- Ses bu Mac'te yazıya çevrilir ve hiçbir yere gönderilmez.
- Cevaptan sonraki birkaç saniyede adını söylemeden de dinler. O sırada odada ya da televizyonda konuşulan bir söz de istek sanılıp gidebilir. İstemiyorsan ayarlardan "Yalnızca tuşa basınca"yı seç.
- Bir şey istediğinde seçtiğin modelin sahibine (Anthropic ya da NVIDIA) şunlar gider: söylediğin cümle, ekran görüntüsü, açık pencerelerin yeri ve çalışan uygulamaların adları. İş sürerken her adımdan sonra yeni bir görüntü gider. "Ekranımı görebilsin" ayarı kapalıyken görüntü ve pencere bilgisi gitmez.
- Ekran izleme kapalı başlar. Açıkken bütün ekranlara bakar, yalnızca bir şey değişince ve en az ayarladığın süre arayla görüntü gönderir. Bunun için hızlı ve ucuz olan Haiku modelini kullanır; ayarlardan değişir.
- Günlük harcama sınırı 5 dolardır, ayarlardan değişir ya da kapanır. Gösterilen tutar liste fiyatlarından hesaplanan bir tahmindir.
- Opus 5.6, Anthropic'in gönderilenleri 30 gün saklamasını şart koşar.
- NVIDIA'nın modeli ücretsizdir ama Claude'dan daha az yeteneklidir ve servisi zaman zaman aksar. Görüntü servisi aksadığında ekranı görmeden devam eder ve bunu söyler.

## Sınırları

- Mesaj göndermeden, satın almadan, silmeden ve güvenlik ayarlarını değiştirmeden önce sorması söylenmiştir. Bu, modelin uyduğu bir kuraldır, teknik bir engel değildir; önemli işlerde gözün üzerinde olsun.
- Şifre alanı olduğunu algıladığı yerlere yazmaz, senden ister.
- Ekrandaki yazılara değil yalnızca sana uyması söylenmiştir; yine de güvenmediğin sayfalar açıkken bilgisayarı ona bırakma.
- Hoparlörden konuşurken sesi seninkini bastırırsa "Jarvis dur"u duymayabilir. <kbd>Esc</kbd> o zaman da durdurur; kulaklıkta bu sorun olmaz.
- Mac kilitliyken ve ekranları uykudayken dinlemez. Yoksa Mac hiç uyuyamazdı.
- Yeniden başlayınca önceki konuşmaları hatırlamaz. Kurduğun hatırlatmalar kalır.

## Geliştirme

```sh
swift test                                  # çekirdek testleri
swift build                                 # aşağıdakiler yalnızca bu geliştirme sürümünde vardır
.build/debug/Jarvis --check [klasör]        # ekran, fare, klavye ve işaretleri bu Mac'te dener
.build/debug/Jarvis --check-voice           # duyma ve konuşmayı ses çıkarmadan dener (konuşma için BlackHole gerekir)
.build/debug/Jarvis --ask "Saat kaç?"       # tek bir istek; anahtarı ANTHROPIC_API_KEY'den okur
```

`Sources/JarvisCore` ekrana ve sese dokunmayan kısımdır: API protokolü, koordinatlar, "bana mı dedi?" kararı. `Sources/Jarvis` geri kalanıdır: `Voice` kulak ve ses, `Screen` göz ve işaretler, `Input` ile `Apps` eller, `Assistant` hepsini yöneten kısım.

`.signing` klasörü, izinler her derlemede sıfırlanmasın diye oluşturulan imza anahtarını tutar. Onunla imzalanan her program Jarvis'in izinlerini alabilir: kimseyle paylaşma. Git'e eklenmez.

Günlük `~/Library/Logs/Jarvis.log` dosyasındadır; konuşulanı, yazılanı ya da ekrandakini içermez.
