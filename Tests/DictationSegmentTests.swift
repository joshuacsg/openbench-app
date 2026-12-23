import Foundation

/// A recognizer whose results the test decides. No microphone, no speech.
@MainActor
private final class Script: DictationSource {
    var available: Set<String> = ["en", "es", "ja"]
    var allowed = true
    var beginFails = false
    var calls: [String] = []
    /// Every phrase that was ever begun, so late results can be sent.
    var phrases: [(locale: String, flowing: @MainActor () -> Void, result: @MainActor (DictationResult) -> Void)] = []

    func canRecognize(_ locale: String) -> Bool { available.contains(locale) }
    func requestPermission() async -> Bool { allowed }
    func begin(_ locale: String, flowing: @escaping @MainActor () -> Void,
               result: @escaping @MainActor (DictationResult) -> Void) throws {
        if beginFails { throw CocoaError(.featureUnsupported) }
        guard available.contains(locale) else { throw DictationError.unavailable }
        calls.append("begin \(locale)")
        phrases.append((locale, flowing, result))
    }
    func finishPhrase() { calls.append("finish") }
    func stop() { calls.append("stop") }
}

@main
@MainActor
enum DictationSegmentTests {
    typealias Event = DictationSegments.Event

    /// Same generator every run.
    struct Generator: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state ^ (state >> 29)
        }
    }

    static func joins() {
        for (first, second, whole) in [("", "Hi", "Hi"), ("Hi", "", "Hi"), ("Hi.", "Hola.", "Hi. Hola."), ("Hi ", "there", "Hi there"),
                                       ("Line\n", "next", "Line\nnext"), ("こんにちは。", "Hello", "こんにちは。Hello"),
                                       ("Hello", "こんにちは", "Helloこんにちは"), ("你好", "世界", "你好世界"),
                                       ("안녕", "하세요", "안녕 하세요"), ("¿Qué", "tal?", "¿Qué tal?")] {
            precondition(DictationSegments.join(first, second) == whole, whole)
        }
    }

    /// 40 scripted sequences in two languages, checked against a plain list of
    /// what a careful person would expect to see.
    static func sequences() {
        var settled = 0, late = 0
        for seed in 0..<40 {
            var random = Generator(state: UInt64(seed) &* 0x9E3779B97F4A7C15 &+ 7)
            let pair = seed % 2 == 0 ? ["en", "es"] : ["en", "ja"]
            let words = ["en": ["Hello.", "Run the tests", "Ship it."], "es": ["Hola.", "¿Qué tal?", "Vamos."],
                         "ja": ["こんにちは。", "テストを実行", "はい"]]
            let typed = ["", "Draft:", "Note "][seed % 3]
            var model = DictationSegments()
            var expected: [DictationSegments.Phrase] = []
            var old: [Int] = []
            precondition(model.apply(.start(locale: pair[0], draft: typed)))
            var active = 0
            for step in 0..<6 {
                let locale = pair[active], id = model.generation
                let text = words[locale]!.randomElement(using: &random)!
                precondition(!model.apply(.switchLocale(pair[1 - active])), "Not before sound flows")
                precondition(model.apply(.flowing(id)) && !model.apply(.flowing(id)) && !model.switching)
                precondition(model.apply(.partial(id, String(text.prefix(2)))))
                let before = model
                for id in old {
                    late += 1
                    precondition(!model.apply(.partial(id, "LATE")) && !model.apply(.final(id, "LATE"))
                                 && !model.apply(.failed(id)) && !model.apply(.timeout(id)) && !model.apply(.flowing(id)))
                }
                precondition(model == before, "A late event changed something")
                old.append(id)
                if step == 5 {
                    precondition(model.apply(.partial(id, text)) && model.apply(.stop))
                    expected.append(.init(locale: locale, text: text))
                    break
                }
                precondition(model.apply(.switchLocale(pair[1 - active])) && model.switching)
                precondition(!model.apply(.switchLocale(pair[active])) && !model.apply(.switchLocale("fr")), "A second tap")
                switch Int.random(in: 0..<4, using: &random) {
                case 0: // Too slow: the last partial text stays.
                    precondition(model.apply(.partial(id, text)) && model.apply(.timeout(id)))
                    expected.append(.init(locale: locale, text: text))
                case 1: // An empty final keeps the partial too.
                    precondition(model.apply(.partial(id, text)) && model.apply(.final(id, "")))
                    expected.append(.init(locale: locale, text: text))
                case 2: // Nothing recognized after all.
                    precondition(model.apply(.partial(id, text)) && model.apply(.failed(id)))
                    expected.append(.init(locale: locale, text: text))
                default:
                    precondition(model.apply(.final(id, text)))
                    expected.append(.init(locale: locale, text: text))
                }
                active = 1 - active
                precondition(model.phase == .starting && model.locale == pair[active] && model.generation == id + 1)
            }
            precondition(model.phrases == expected, "Sequence \(seed)")
            precondition(model.draft == expected.map(\.text).reduce(typed, DictationSegments.join))
            precondition(model.phase == .idle && !model.switching && !model.apply(.stop))
            settled += expected.count
        }
        print("40 sequences: \(settled) phrases settled once each, \(late) rounds of late events ignored")
    }

    static func exactDrafts() {
        func run(_ typed: String, _ phrases: [(String, String)]) -> String {
            var model = DictationSegments()
            model.apply(.start(locale: phrases[0].0, draft: typed))
            for (index, phrase) in phrases.enumerated() {
                model.apply(.flowing(model.generation))
                if index + 1 < phrases.count {
                    model.apply(.switchLocale(phrases[index + 1].0))
                    model.apply(.final(model.generation, phrase.1))
                } else { model.apply(.final(model.generation, phrase.1)) }
            }
            return model.draft
        }
        precondition(run("", [("en", "Tell Ana"), ("es", "que llego tarde."), ("en", "Thanks.")]) == "Tell Ana que llego tarde. Thanks.")
        precondition(run("To Ken:", [("ja", "明日の会議は"), ("en", "Zoom"), ("ja", "です。")]) == "To Ken:明日の会議はZoomです。")
    }

    static func controller() async {
        func ready(_ source: Script, patience: Duration = .seconds(30)) async -> ReviewDictation {
            let voice = ReviewDictation(source: source, patience: patience)
            voice.draft = "Plan:"
            await voice.start(locale: "en")
            return voice
        }
        var source = Script()
        var voice = await ready(source)
        precondition(voice.listening && !voice.hearing && !voice.switching && !voice.usedVoice)
        source.phrases[0].flowing()
        precondition(voice.hearing && voice.locale == "en")
        source.phrases[0].result(.partial("one"))
        precondition(voice.draft == "Plan: one" && voice.usedVoice)
        voice.switchLanguage(to: "es")
        voice.switchLanguage(to: "es")
        precondition(source.calls == ["begin en", "finish"] && voice.switching && !voice.hearing && voice.listening)
        source.phrases[0].result(.final("one two"))
        precondition(source.calls == ["begin en", "finish", "begin es"] && voice.switching && !voice.hearing, "No sound yet")
        source.phrases[1].flowing()
        precondition(voice.hearing && !voice.switching && voice.locale == "es")
        source.phrases[0].result(.final("LATE"))
        source.phrases[0].result(.failed)
        source.phrases[1].result(.partial("tres"))
        precondition(voice.draft == "Plan: one two tres" && voice.warning == nil && voice.listening)
        voice.stop()
        source.phrases[1].result(.final("LATE"))
        precondition(voice.draft == "Plan: one two tres" && !voice.listening && source.calls.last == "stop")

        // Silence until the switch ends in an error, which is not a problem.
        source = Script()
        voice = await ready(source)
        source.phrases[0].flowing()
        voice.switchLanguage(to: "ja")
        source.phrases[0].result(.failed)
        precondition(voice.warning == nil && voice.locale == "ja" && source.calls.last == "begin ja")
        // In the new language, before any sound, it is one.
        source.phrases[1].result(.failed)
        precondition(voice.warning != nil && !voice.listening && voice.draft == "Plan:" && source.calls.last == "stop")

        // The final words never come.
        source = Script()
        voice = await ready(source, patience: .milliseconds(30))
        source.phrases[0].flowing()
        source.phrases[0].result(.partial("half"))
        voice.switchLanguage(to: "es")
        for _ in 0..<100 where source.phrases.count < 2 { try? await Task.sleep(for: .milliseconds(20)) }
        precondition(source.phrases.count == 2 && voice.draft == "Plan: half" && voice.locale == "es")
        // Stopping in the gap leaves no timer that starts the microphone again.
        source.phrases[1].flowing()
        voice.switchLanguage(to: "en")
        voice.stop()
        try? await Task.sleep(for: .milliseconds(120))
        precondition(source.phrases.count == 2 && !voice.listening && !voice.switching && voice.draft == "Plan: half")

        // The second language is gone by the time of the switch.
        source = Script()
        voice = await ready(source)
        source.phrases[0].flowing()
        source.available = ["en"]
        voice.switchLanguage(to: "es")
        source.phrases[0].result(.final("kept"))
        precondition(!voice.listening && voice.warning != nil && voice.draft == "Plan: kept" && source.calls.last == "stop")
        voice.check("es")
        precondition(voice.unavailable == ["es"])
        source.available.insert("es")
        voice.check("es")
        precondition(voice.unavailable.isEmpty)

        // Refusals start nothing.
        source = Script()
        source.allowed = false
        voice = await ready(source)
        precondition(source.calls.isEmpty && !voice.listening && !voice.requesting && voice.warning != nil)
        await voice.start(locale: "de")
        precondition(source.calls.isEmpty && voice.warning != nil)
        source.allowed = true
        source.beginFails = true
        await voice.start(locale: "en")
        precondition(source.calls == ["stop"] && !voice.listening && voice.warning != nil && voice.draft == "Plan:")
    }

    static func languages() {
        precondition(DictationLanguages(first: "en_US", second: "en-US").other == nil, "The same language twice")
        precondition(DictationLanguages(first: "en-US", second: "").other == nil)
        let pair = DictationLanguages(first: "en-US", second: "es-MX")
        precondition(pair.other == "es-MX" && pair.resuming("es-MX") == "es-MX" && pair.resuming("") == "en-US" && pair.resuming("ja") == "en-US")
        let regions = DictationLanguages(first: "en-US", second: "en-GB")
        precondition(regions.name("en-US") != regions.name("en-GB"))
    }

    static func main() async {
        joins()
        sequences()
        exactDrafts()
        await controller()
        languages()
        print("Joins, exact drafts, switching, late results and refusals passed")
    }
}
