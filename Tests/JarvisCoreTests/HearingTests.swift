import Testing

@testable import JarvisCore

@Suite struct HearingTests {
    typealias Heard = Attention.Heard

    @Test(arguments: [
        ("Jarvis, Safari'yi aç", "Safari'yi aç"),
        ("Hey Jarvis saat kaç", "saat kaç"),
        ("Saat kaç Jarvis?", "Saat kaç"),
        ("Çarvis şunu kapat", "şunu kapat"),
        ("car vis pencereyi taşı", "pencereyi taşı"),
        ("Hey Jarvis", ""),
        // Either side can turn the meaning around.
        ("Gönderme Jarvis lütfen", "Gönderme Jarvis lütfen"),
        ("Hayır Jarvis, teşekkürler.", "Hayır Jarvis, teşekkürler."),
        ("Jarvis'i durdur", "durdur"),
        ("Jarvis", ""),
    ])
    func findsTheName(_ said: String, _ request: String) { #expect(WakeWord.strip(from: said) == request) }

    @Test(arguments: ["Servis saat kaçta geliyor", "Bugün hava güzel", "Harvard çok pahalı", "Tarif ver", ""])
    func leavesOtherSpeechAlone(_ said: String) { #expect(WakeWord.strip(from: said) == nil) }

    @Test func tellsStoppingFromRequestsAboutStopping() {
        for said in ["Dur", "Dur dur dur!", "Yeterli artık", "Tamam yeter artık", "Kes sesini", "İptal et", "Sessiz ol", "Jarvis dur", "Bekle bir dakika"] {
            #expect(StopPhrase.matches(said), "\(said)")
        }
        for said in ["Müziği durdur", "Durum nedir", "Tamam", "Evet", "Bir dakika", "Servisi iptal edelim mi", ""] {
            #expect(!StopPhrase.matches(said), "\(said)")
        }
    }

    @Test func needsTheNameWhenNobodyIsTalkingToIt() {
        let idle = Attention.Situation(mode: .wakeWord)
        #expect(Attention.decide(Heard("Safari'yi aç"), in: idle) == .ignore)
        #expect(Attention.decide(Heard("Jarvis Safari'yi aç"), in: idle) == .command("Safari'yi aç"))
        #expect(Attention.decide(Heard("Jarvis"), in: idle) == .listen)
        #expect(Attention.decide(Heard("dur"), in: idle) == .ignore)
        #expect(Attention.decide(Heard("Jarvis dur"), in: idle) == .stop)
        #expect(Attention.decide(Heard("Jarvis dur, onu değil öbürünü aç"), in: idle) == .command("dur, onu değil öbürünü aç"))
        #expect(Attention.decide(Heard("Safari'yi aç"), in: .init(mode: .always)) == .command("Safari'yi aç"))
        #expect(Attention.decide(Heard("Jarvis Safari'yi aç"), in: .init(mode: .holdToTalk)) == .ignore)
        #expect(Attention.decide(Heard("Safari'yi aç"), in: .init(mode: .holdToTalk, isHeld: true)) == .command("Safari'yi aç"))
    }

    @Test func doesNotTakeNoiseForConsent() {
        let asked = Attention.Situation(mode: .wakeWord, isConversing: true)
        #expect(Attention.decide(Heard("Evet", confidence: 0.67), in: asked) == .ignore)
        #expect(Attention.decide(Heard("Evet", confidence: 0.99), in: asked) == .command("Evet"))
        #expect(Attention.decide(Heard("evet gönder", confidence: 0.7), in: asked) == .command("evet gönder"))
        // Holding the talk key without speaking is silence too.
        for mode in Attention.Mode.allCases {
            let held = Attention.Situation(mode: mode, isConversing: true, isHeld: true)
            #expect(Attention.decide(Heard("Evet", confidence: 0.37), in: held) == .ignore)
            #expect(Attention.decide(Heard("Evet Evet", confidence: 0.6), in: held) == .ignore)
            #expect(Attention.decide(Heard("Evet", confidence: 0.98), in: held) == .command("Evet"))
            #expect(Attention.decide(Heard("Dur", confidence: 0.3), in: held) == .stop)
        }
    }

    @Test func stopsWhileBusyEvenWhenTheLastWordWasDropped() {
        for activity in [Attention.Activity.thinking, .speaking, .acting] {
            let busy = Attention.Situation(mode: .wakeWord, activity: activity)
            #expect(Attention.decide(Heard("dur"), in: busy) == .stop)
            #expect(Attention.decide(Heard("Jarvis", alternatives: ["Jarvis", "Jarvis dur"]), in: busy) == .stop)
            #expect(Attention.decide(Heard("Jarvis"), in: busy) == .listen)
        }
    }

    @Test func hearsTheRestOfASentenceAfterAPause() {
        #expect(Attention.decide(Heard("ve hava durumuna bak"), in: .init(mode: .wakeWord, activity: .thinking, isConversing: true)) == .command("ve hava durumuna bak"))
        #expect(Attention.decide(Heard("ve hava durumuna bak"), in: .init(mode: .wakeWord, activity: .thinking)) == .ignore)
        #expect(Attention.decide(Heard("saat kaç"), in: .init(mode: .holdToTalk, isConversing: true)) == .command("saat kaç"))
    }

    @Test func pausesAVideoWhenThereIsNothingOfItsOwnToStop() {
        let idle = Attention.Situation(mode: .wakeWord)
        #expect(Attention.decide(Heard("Jarvis durdur"), in: idle) == .command("durdur"))
        #expect(Attention.decide(Heard("Jarvis dur"), in: idle) == .stop)
        #expect(Attention.decide(Heard("durdur"), in: idle) == .ignore)
        #expect(Attention.decide(Heard("Jarvis durdur"), in: .init(mode: .wakeWord, hasJustStopped: true)) == .stop)
        #expect(Attention.decide(Heard("Jarvis durdur"), in: .init(mode: .wakeWord, activity: .acting)) == .stop)
    }

    @Test func onlyTheNameInterruptsWork() {
        let acting = Attention.Situation(mode: .always, activity: .acting)
        #expect(Attention.decide(Heard("bugün ne yesek"), in: acting) == .ignore)
        #expect(Attention.decide(Heard("Jarvis öbür sekmeye geç"), in: acting) == .command("öbür sekmeye geç"))
        #expect(Attention.decide(Heard("onu değil diğerini"), in: .init(mode: .wakeWord, activity: .speaking)) == .command("onu değil diğerini"))
    }

    @Test func ignoresItsOwnVoiceFromTheSpeakers() {
        var now = Attention.Situation(
            mode: .always, activity: .speaking, echoes: true, ownWords: "Merhaba, ben Jarvis. Safari'yi açıyorum, bir saniye bekle.")
        #expect(Attention.decide(Heard("merhaba ben Jarvis Safari'yi açıyorum"), in: now) == .ignore)
        #expect(Attention.decide(Heard("bekle bir saniye"), in: now) == .ignore)
        #expect(Attention.decide(Heard("Jarvis dur yeter"), in: now) == .stop)
        #expect(Attention.decide(Heard("hava bugün nasıl"), in: now) == .ignore)
        // It has just finished, but this began before that.
        now.activity = .idle
        now.isConversing = true
        #expect(Attention.decide(Heard("bir saniye bekle"), in: now) == .ignore)
        // This was said in the quiet after it.
        now.ownWords = ""
        #expect(Attention.decide(Heard("hava bugün nasıl"), in: now) == .command("hava bugün nasıl"))
    }

    /// What the recogniser really made of these answers.
    @Test func doesNotNeedToRecogniseItsOwnWords() {
        let now = Attention.Situation(mode: .always, isConversing: true, echoes: true, ownWords: "Saat üçü on geçiyor. Servis yedi buçukta geliyor.")
        #expect(Attention.decide(Heard("Saat 3:10"), in: now) == .ignore)
    }

    @Test func hearsItsNameOverItsOwnVoice() {
        let story = "Bugün hava parçalı bulutlu, yer yer durgun. Akşama doğru yağmur bekleniyor, şemsiye için yeterli sebep."
        let now = Attention.Situation(mode: .wakeWord, activity: .speaking, echoes: true, ownWords: story)
        #expect(Attention.decide(Heard("bugün hava parçalı bulutlu Jarvis dur bekleniyor"), in: now) == .stop)
        #expect(Attention.decide(Heard("bugün hava parçalı Jarvis"), in: now) == .listen)
        #expect(Attention.decide(Heard("bugün hava Jarvis Safari'yi aç"), in: now) == .command("Safari'yi aç"))
        #expect(Attention.decide(Heard("hava parçalı bulutlu dur akşama doğru"), in: .init(mode: .wakeWord, activity: .speaking, echoes: true, ownWords: "Hava parçalı bulutlu. Akşama doğru yağmur bekleniyor.")) == .stop)
        // "Varmış" sounds a little like the name, but mustn't keep the user from being heard.
        #expect(Attention.decide(Heard("bir varmış bir yokmuş Jarvis saat kaç"), in: .init(mode: .wakeWord, activity: .speaking, echoes: true, ownWords: "Bir varmış bir yokmuş.")) == .command("saat kaç"))
        // Its own words, not yet fully recognised.
        for beginning in ["Yeter", "yağmur bekle", "dur"] { #expect(Attention.decide(Heard(beginning), in: now) == .ignore, "\(beginning)") }
    }

    /// With headphones on, everything the microphone picks up is the user's.
    @Test func keepsWhatPrecedesTheNameWhenItIsNotAnEcho() {
        var now = Attention.Situation(mode: .wakeWord, activity: .speaking, ownWords: "Mesajı Ahmet'e gönderiyorum.")
        #expect(Attention.decide(Heard("Gönderme Jarvis lütfen"), in: now) == .command("Gönderme Jarvis lütfen"))
        now.ownWords = "Bugün hava parçalı bulutlu."
        #expect(Attention.decide(Heard("Jarvis bugün hava parçalı mı"), in: now) == .command("bugün hava parçalı mı"))
        // Speakers taken for headphones.
        #expect(Attention.decide(Heard("bugün hava parçalı Jarvis yarın nasıl"), in: now) == .command("yarın nasıl"))
    }

    @Test func knowsItsOwnVoiceEvenFromSupposedHeadphones() {
        var now = Attention.Situation(mode: .always, activity: .speaking, echoes: false, ownWords: "Hangisini açayım, Spotify mı Müzik mi?")
        #expect(Attention.decide(Heard("hangisini açayım"), in: now) == .ignore)
        #expect(Attention.decide(Heard("Spotify mı Müzik mi"), in: now) == .ignore)
        #expect(Attention.decide(Heard("boş ver kapat gitsin"), in: now) == .command("boş ver kapat gitsin"))
        now.activity = .idle
        now.isConversing = true
        #expect(Attention.decide(Heard("hangisini açayım Spotify"), in: now) == .ignore)
        // The answer to that question is one of its words.
        #expect(Attention.decide(Heard("Spotify"), in: now) == .command("Spotify"))
    }
}

@Suite struct SpeakingTests {
    private func chunks(_ pieces: [String]) -> [String] {
        var chunker = SentenceChunker()
        return pieces.flatMap { chunker.add($0) } + chunker.flush()
    }

    @Test func speaksSentenceBySentence() {
        #expect(chunks(["Mer", "haba! Safari", "'yi açtım. Baş", "ka?"]) == ["Merhaba!", "Safari'yi açtım.", "Başka?"])
    }

    @Test func turkishOrdinalsAndAbbreviationsDoNotEndASentence() {
        #expect(chunks(["Pencere 2. monitörde. Dr. Ayşe aradı."]) == ["Pencere 2. monitörde.", "Dr. Ayşe aradı."])
        #expect(chunks(["Bugün 12.5 derece."]) == ["Bugün 12.5 derece."])
    }

    @Test func startsALongFirstSentenceAtAComma() {
        let long = "Ekranında üç pencere açık görünüyor ve soldaki, yani Safari, şu an arkada kalmış."
        #expect(chunks([long]).count == 2)
        #expect(chunks(["Tamam, açtım."]) == ["Tamam, açtım."])
    }

    @Test func dropsWhatAVoiceShouldNotRead() {
        #expect(SpokenText.clean("**Tamam** 👍 [şuraya](https://a.b/c) bak: https://www.example.com/x?y=1") == "Tamam  şuraya bak: example.com")
        #expect(chunks(["- bir\n- iki\n", "🙂"]) == ["bir", "iki"])
        // The answer for something that wasn't meant for it.
        #expect(chunks(["-"]).isEmpty)
        #expect(chunks(["This part of the response was interrupted before it finished."]).isEmpty)
    }

    @Test func journalKeepsTheLatestWords() {
        var journal = Journal()
        journal.add(.user, "eski")
        for index in 0..<50 { journal.add(.action, "adım \(index)") }
        journal.add(.assistant, "Açtım.")
        journal.add(.assistant, "Başka?", continues: true)
        let summary = journal.summary(limit: 200)
        #expect(summary.hasSuffix("action: adım 49\nassistant: Açtım. Başka?"))
        #expect(!summary.contains("eski") && summary.count <= 200)
        let asked = journal.add(.user, "Saat kaç?")
        #expect(journal.summary().hasSuffix("user: Saat kaç?") && journal.summary(without: [asked]).hasSuffix("Açtım. Başka?"))
    }
}
