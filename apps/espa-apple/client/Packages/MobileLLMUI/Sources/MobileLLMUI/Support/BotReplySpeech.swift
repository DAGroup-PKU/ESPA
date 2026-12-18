// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0

import AVFoundation
import Foundation
import NaturalLanguage
import Observation

@MainActor @Observable
final class BotReplySpeech: NSObject, AVSpeechSynthesizerDelegate {
    private(set) var messageID: UUID?
    @ObservationIgnored private var synthesizer: AVSpeechSynthesizer?
    @ObservationIgnored private var currentUtterance: ObjectIdentifier?

    static let voices: [AVSpeechSynthesisVoice] =
        AVSpeechSynthesisVoice.speechVoices().filter { !$0.voiceTraits.contains(.isPersonalVoice) }.sorted {
            if $0.language != $1.language { return $0.language < $1.language }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }

    @discardableResult
    func speak(_ answer: String, messageID: UUID, voiceID: String?) -> Bool {
        let text = Self.speechText(answer)
        guard !text.isEmpty else { return false }
        stop()
        if synthesizer == nil {
            let speaker = AVSpeechSynthesizer()
            speaker.delegate = self
            #if os(iOS)
            speaker.usesApplicationAudioSession = false
            #endif
            synthesizer = speaker
        }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voiceID.flatMap { id in Self.voices.first { $0.identifier == id } }
            ?? Self.automaticVoice(for: text)
        currentUtterance = ObjectIdentifier(utterance)
        self.messageID = messageID
        synthesizer?.speak(utterance)
        return true
    }

    func stop() {
        messageID = nil
        currentUtterance = nil
        synthesizer?.stopSpeaking(at: .immediate)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        speechEnded(ObjectIdentifier(utterance))
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        speechEnded(ObjectIdentifier(utterance))
    }

    private nonisolated func speechEnded(_ id: ObjectIdentifier) {
        Task { @MainActor [weak self] in
            guard let self, self.currentUtterance == id else { return }
            self.messageID = nil
            self.currentUtterance = nil
        }
    }

    private static func automaticVoice(for text: String) -> AVSpeechSynthesisVoice? {
        guard let detected = NLLanguageRecognizer.dominantLanguage(for: String(text.prefix(800))) else { return nil }
        switch detected {
        case .simplifiedChinese: return AVSpeechSynthesisVoice(language: "zh-CN")
        case .traditionalChinese: return AVSpeechSynthesisVoice(language: "zh-TW")
        default:
            return AVSpeechSynthesisVoice(language: detected.rawValue)
        }
    }

    nonisolated static func speechText(_ answer: String) -> String {
        MarkdownBlock.parse(answer).compactMap { block in
            let text: String
            switch block.kind {
            case .code: return nil
            case .prose(let prose), .heading(_, let prose): text = prose
            case .quote(let lines): text = lines.joined(separator: "\n")
            case .list(let rows): text = rows.map(\.text).joined(separator: "\n")
            case .table(let header, let rows):
                text = ([header] + rows).map { $0.joined(separator: ", ") }.joined(separator: "\n")
            }
            let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
            if let formatted = try? AttributedString(markdown: text, options: options) {
                return String(formatted.characters).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        .filter { !$0.isEmpty }
        .joined(separator: "\n\n")
    }
}
