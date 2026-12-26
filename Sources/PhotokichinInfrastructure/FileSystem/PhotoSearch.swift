import Foundation
import FoundationModels
import ImageIO
import PhotokichinApplication
import PhotokichinDomain
import Vision

@Generable
private struct PhotoQueryTerms {
    @Guide(description: "被写体を表す英語の単語を最大4個。例: bird, microphone。日付、レンズ、写真という語は除く。被写体がなければ空。")
    var subjects: [String]
    @Guide(description: "検索文に明記されたレンズ型名や焦点距離の文字列。指定がなければ空文字。")
    var lens: String
    @Guide(description: "検索文に撮影日の指定があれば、その範囲の開始日をyyyy-MM-ddで返す。指定がなければ空文字。")
    var firstDay: String
    @Guide(description: "指定した範囲の最終日をyyyy-MM-ddで返す。指定がなければ空文字。")
    var lastDay: String
    @Guide(description: "被写体の関係、動作、色、構図など、画像の確認が必要か。")
    var inspectImage: Bool
}

#if compiler(>=6.4)
@available(macOS 27, *)
@Generable
private struct VisualMatch {
    @Guide(description: "Briefly describe the relevant objects and actions actually visible in this image.")
    var observation: String
    @Guide(description: "True only if the observation provides direct visual evidence for all requested subjects and relationships. False when absent or uncertain.")
    var matches: Bool
}
#endif

private struct SearchConditions {
    var subjectText: String
    var identifiers = Set<String>()
    var lens = ""
    var days: DateInterval?
    var inspectImage = false
    var modelAvailable = false
    var usesKnownSubject = false

    static let vocabulary = ["鳥": "bird", "フクロウ": "owl", "猫": "cat", "犬": "dog", "花": "flower", "ギター": "guitar", "楽器": "musical_instrument", "マイク": "microphone", "人物": "person", "電車": "train", "車": "car"]
    static func prepare(_ text: String, referenceLens: String?) async throws -> Self {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        var conditions = Self(subjectText: text)
        let dateWords = [("一昨日", -2), ("昨日", -1), ("今日", 0)]
        for (word, offset) in dateWords where text.contains(word) {
            if let date = calendar.date(byAdding: .day, value: offset, to: today) {
                conditions.days = calendar.dateInterval(of: .day, for: date)
            }
            conditions.subjectText = conditions.subjectText.replacingOccurrences(of: word, with: "")
            break
        }
        if text.contains("このレンズ") || text.contains("同じレンズ") {
            guard let referenceLens, !referenceLens.isEmpty else {
                throw ReviewSearchError.missingLens
            }
            conditions.lens = referenceLens
            for phrase in ["このレンズ", "同じレンズ"] {
                conditions.subjectText = conditions.subjectText.replacingOccurrences(of: phrase, with: "")
            }
        }
        // Lens names as written in EXIF are also searchable when the language model is unavailable.
        if conditions.lens.isEmpty,
           let range = text.range(of: #"(?i)(?:(?:RF-S|EF-S|RF|EF|FE|AF-S|NIKKOR Z)\s*)?\d+(?:\.\d+)?(?:-\d+(?:\.\d+)?)?\s*mm(?:\s*F/?\d+(?:\.\d+)?)?"#, options: .regularExpression) {
            conditions.lens = String(text[range])
            conditions.subjectText = conditions.subjectText.replacingOccurrences(of: conditions.lens, with: "")
        }
        for phrase in ["が写っている", "で撮影した", "で撮った", "の写真", "写真を探して", "写真", "のカット"] {
            conditions.subjectText = conditions.subjectText.replacingOccurrences(of: phrase, with: "")
        }
        conditions.subjectText = conditions.subjectText.trimmingCharacters(in: .whitespacesAndNewlines)
        for (word, identifier) in vocabulary where text.localizedCaseInsensitiveContains(word) {
            conditions.identifiers.insert(identifier)
        }
        if conditions.days != nil || !conditions.lens.isEmpty {
            conditions.subjectText = conditions.subjectText.trimmingCharacters(in: CharacterSet(charactersIn: "の、 ").union(.whitespacesAndNewlines))
        }
        guard !conditions.subjectText.isEmpty else { return conditions }
        if let identifier = vocabulary[conditions.subjectText] {
            conditions.identifiers = [identifier]
            conditions.usesKnownSubject = true
            return conditions
        }
        let model = SystemLanguageModel.default
        guard case .available = model.availability else { return conditions }
        #if compiler(>=6.4)
        if #available(macOS 27, *) { conditions.modelAvailable = model.capabilities.contains(.vision) }
        #endif
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy-MM-dd"
        let session = LanguageModelSession(model: model, instructions: "写真検索の条件だけを取り出す。入力で指定のない条件は空にする。")
        if let terms = try? await session.respond(to: "今日は " + formatter.string(from: today) + "。検索文「" + text + "」", generating: PhotoQueryTerms.self).content {
            conditions.identifiers.formUnion(terms.subjects.prefix(4).map { $0.lowercased().replacingOccurrences(of: " ", with: "_") }.filter { !$0.isEmpty })
            conditions.inspectImage = terms.inspectImage
            if conditions.lens.isEmpty, !terms.lens.isEmpty, text.localizedCaseInsensitiveContains(terms.lens) {
                conditions.lens = terms.lens
            }
            if conditions.days == nil, let start = formatter.date(from: terms.firstDay),
               let end = formatter.date(from: terms.lastDay), end >= start,
               let exclusive = calendar.date(byAdding: .day, value: 1, to: end) {
                conditions.days = DateInterval(start: start, end: exclusive)
            }
            if terms.subjects.isEmpty, !terms.inspectImage, conditions.days != nil || !conditions.lens.isEmpty {
                conditions.subjectText = ""
            }
        }
        try Task.checkCancellation()
        return conditions
    }
}

private enum ReviewSearchError: LocalizedError {
    case missingLens
    var errorDescription: String? { "レンズ情報がある写真を一覧で選んでから検索してください。" }
}

extension LocalPhotoReviewer {
    @concurrent
    func search(_ query: String, photos: [PhotoGroup], reference: PhotoGroup?, progress: @Sendable (Int, [PhotoSearchHit]) async -> Void) async throws -> String {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "検索語を入力してください。" }
        let referenceLens = (text.contains("このレンズ") || text.contains("同じレンズ"))
            ? reference.flatMap { metadata(for: $0).lensModel }
            : nil
        let conditions = try await SearchConditions.prepare(text, referenceLens: referenceLens)
        var pending: [PhotoSearchHit] = []
        var incomplete = 0
        for (index, photo) in photos.enumerated() {
            try Task.checkCancellation()
            if index.isMultiple(of: 8) || !pending.isEmpty {
                await progress(index, pending)
                pending.removeAll(keepingCapacity: true)
            }
            if conditions.days != nil || !conditions.lens.isEmpty {
                let info = metadata(for: photo)
                if let range = conditions.days {
                    guard let date = info.captureLocalDate ?? info.captureDate,
                          range.start <= date, date < range.end else { continue }
                }
                if !conditions.lens.isEmpty, info.lensModel?.localizedCaseInsensitiveContains(conditions.lens) != true { continue }
            }
            let subject = conditions.subjectText
            if subject.isEmpty {
                pending.append(hit(photo, evidence: "撮影情報"))
                continue
            }
            let label = photo.labels.first { label in
                subject.localizedCaseInsensitiveContains(label.name) || label.name.localizedCaseInsensitiveContains(subject)
            }
            let nameMatches = photo.basename.localizedCaseInsensitiveContains(subject)
            var evidence = label.map { "ラベル「" + $0.name + "」" } ?? (nameMatches ? "ファイル名" : nil)
            if evidence == nil || conditions.inspectImage {
                if let bytes = preview(photo, maxPixel: 512) {
                    if !conditions.identifiers.isEmpty,
                       let classes = try? await ClassifyImageRequest().perform(on: bytes),
                       let matching = classes.first(where: { $0.confidence >= 0.35 && conditions.identifiers.contains($0.identifier.lowercased()) }) {
                        if evidence == nil {
                            evidence = (conditions.inspectImage ? "被写体候補 · " : "Vision · ") + matching.identifier
                        }
                    }
                    try Task.checkCancellation()
                    #if compiler(>=6.4)
                    if #available(macOS 27, *), conditions.modelAvailable, evidence == nil || conditions.inspectImage {
                        let match = await imageMatches(bytes, query: text)
                        if match == nil { incomplete += 1 }
                        evidence = Self.resolvedEvidence(evidence, imageMatch: match)
                    }
                    #endif
                } else { incomplete += 1 }
            }
            if let evidence { pending.append(hit(photo, evidence: evidence)) }
        }
        try Task.checkCancellation()
        await progress(photos.count, pending)
        var status = "\(photos.count)枚を検索しました"
        if !conditions.modelAvailable && !conditions.usesKnownSubject && !conditions.subjectText.isEmpty {
            status += "（画像への日本語での質問は利用できません）"
        }
        if incomplete > 0 { status += "。画像の確認ができなかった写真は\(incomplete)枚です" }
        return status
    }

    // An explicit rejection overrides a subject-only hit. Keep that hit if inference failed.
    static func resolvedEvidence(_ candidate: String?, imageMatch: Bool?) -> String? {
        guard let imageMatch else { return candidate }
        return imageMatch ? "Apple Intelligence · 画像の内容" : nil
    }

    private func hit(_ photo: PhotoGroup, evidence: String) -> PhotoSearchHit {
        PhotoSearchHit(photo: ReviewPhoto(photo, preview: preview(photo, maxPixel: 144)), evidence: evidence)
    }

    private func metadata(for photo: PhotoGroup) -> PhotoMetadata {
        if photo.isMetadataLoaded { return photo.metadata }
        return (photo.renderedImageURL ?? photo.rawURL).flatMap(reader.readMetadata(url:)) ?? photo.metadata
    }

    #if compiler(>=6.4)
    @available(macOS 27, *)
    private func imageMatches(_ data: Data, query: String) async -> Bool? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let session = LanguageModelSession(model: SystemLanguageModel.default)
        let answer = try? await session.respond(generating: VisualMatch.self, options: GenerationOptions(samplingMode: .greedy)) {
            "この写真に検索条件で指定された被写体や場面が実際に写っていますか。撮影日とレンズは別途照合済みです。検索条件「" + query + "」"
            Attachment(image)
        }
        return answer?.content.matches
    }
    #endif
}
