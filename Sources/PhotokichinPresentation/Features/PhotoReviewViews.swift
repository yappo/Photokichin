import AppKit
import SwiftUI
import PhotokichinApplication
import PhotokichinDomain

struct PhotoReviewSheet: View {
    @Bindable var model: AppModel
    let tool: ReviewTool
    @Environment(\.dismiss) private var dismiss
    @State private var alignAll = true
    @State private var snapEyes = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(tool.rawValue).font(.title2.bold())
                Spacer()
                Button("閉じる") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            switch tool {
            case .focus: focusPanel
            case .labels: labelPanel
            case .search: searchPanel
            }
            Spacer(minLength: 0)
            if model.review.busy {
                HStack {
                    ProgressView().controlSize(.small)
                    if model.review.total > 0 { Text("\(model.review.completed) / \(model.review.total)枚") }
                    Button("中止") {
                        model.review.cancel()
                        model.review.status = "処理を中止しました。"
                    }
                }
            }
            if !model.review.status.isEmpty { Text(model.review.status).font(.callout).foregroundStyle(.secondary) }
        }
        .padding(20)
        .frame(minWidth: 740, idealWidth: 880, minHeight: 500, idealHeight: 590)
    }

    private var focusPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Toggle("全コマの位置を合わせる", isOn: $alignAll)
                Toggle("近くの目に合わせる", isOn: $snapEyes)
                Spacer()
                if model.review.compared.count < min(4, model.review.focusPool.count) {
                    Button("コマを追加") {
                        if let other = model.review.focusPool.first(where: { p in !model.review.compared.contains { $0.id == p.id } }) {
                            model.review.compared.append(other)
                            model.updateFocusComparison()
                        }
                    }
                }
            }
            Text("全体画像をクリックして比較位置を指定します。下段は画像の1画素を画面の1画素で表示します。")
                .font(.callout).foregroundStyle(.secondary)
            HStack(alignment: .top, spacing: 10) {
                ForEach(model.review.compared) { photo in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Menu(photo.basename) {
                                ForEach(model.review.focusPool) { other in
                                    Button(other.basename) {
                                        if let slot = model.review.compared.firstIndex(where: { $0.id == photo.id }) {
                                            model.review.compared[slot] = other
                                            model.updateFocusComparison()
                                        }
                                    }.disabled(model.review.compared.contains { $0.id == other.id })
                                }
                            }
                            if model.review.compared.count > 2 {
                                Button {
                                    model.review.compared.removeAll { $0.id == photo.id }
                                    model.updateFocusComparison()
                                } label: { Image(systemName: "minus.circle") }.help("比較から外す")
                            }
                        }
                        if let sample = model.review.samples[photo.id] {
                            FocusImages(sample: sample) { point in
                                let target: FocusTarget = snapEyes ? .eye(near: point) : .manual(point)
                                for item in (alignAll ? model.review.compared : [photo]) {
                                    model.review.targets[item.id] = target
                                }
                                model.updateFocusComparison()
                            }
                            if sample.location == .unconfirmed {
                                Text("位置未確認").foregroundStyle(.secondary)
                            } else if !model.review.busy, model.review.samples.values.filter({ $0.location != .unconfirmed }).count > 1 {
                                let ranked = model.review.samples.values.filter { $0.location != .unconfirmed && $0.sharpness > sample.sharpness }.count + 1
                                Text("鮮明さ \(ranked)位 · \(sample.location == .eye ? "目元" : "指定位置")")
                            }
                        } else if model.review.busy {
                            ProgressView().frame(maxWidth: .infinity, minHeight: 150)
                        } else {
                            Text("等倍比較には読み取れる元画像が必要です。").foregroundStyle(.secondary)
                        }
                        selectButton(photo.id)
                    }.frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }
        }
    }

    private var labelPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.review.choices.isEmpty {
                Text("ライブラリの見本写真にラベルを付けると、似た写真を探せます。")
            } else {
                Picker("見本のラベル", selection: Binding(get: { model.review.labelID }, set: { id in
                    model.review.labelID = id
                    model.findLabelMatches()
                })) {
                    ForEach(model.review.choices) { label in Text(label.name).tag(Optional(label.id)) }
                }.frame(maxWidth: 340)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 16) {
                        ForEach(model.review.clusters) { cluster in
                            VStack(alignment: .leading) {
                                Text("見本 · \(cluster.examples.count)枚").font(.headline)
                                ScrollView(.horizontal) {
                                    HStack {
                                        ForEach(cluster.examples) { photo in ReviewThumbnail(photo: photo) }
                                    }
                                }
                                if cluster.matches.isEmpty { Text("近い候補はありません").foregroundStyle(.secondary) }
                                ForEach(cluster.matches) { match in
                                    HStack {
                                        ReviewThumbnail(photo: match.photo)
                                        if let example = cluster.examples.first(where: { $0.id == match.exampleID }) {
                                            Text("見本「\(example.name)」に類似").foregroundStyle(.secondary)
                                        }
                                        Spacer()
                                        approveButton(match.id)
                                    }
                                }
                            }
                            Divider()
                        }
                    }
                }
            }
        }
    }

    private func approveButton(_ id: String) -> some View {
        let label = model.review.labelID ?? ""
        let applied = model.groupByID[id]?.labels.contains { $0.id == label } == true
        let pending = model.catalogRootURL.map { model.pendingImportLabels[$0.standardizedFileURL]?[id]?.contains(label) == true } ?? false
        return Button {
            model.approveLabel(for: id)
        } label: {
            if model.isLibraryView { Text(applied ? "設定済み" : "ラベルを付ける") }
            else { Text(pending ? "ラベルの予約を解除" : "選択して取り込み時に付ける") }
        }.disabled(applied)
    }

    private var searchPanel: some View {
        @Bindable var review = model.review
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                TextField("例：昨日の写真、鳥が写っている写真、このレンズ", text: $review.query)
                    .textFieldStyle(.roundedBorder).onSubmit { model.runPhotoSearch() }
                Button("検索") { model.runPhotoSearch() }.disabled(model.review.query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if model.sceneAnalysis != nil {
                Toggle("束の全コマを調べる", isOn: $review.searchAll)
            }
            if !model.review.hits.isEmpty { Text("候補 \(model.review.hits.count)枚").font(.headline) }
            ScrollView {
                LazyVStack(alignment: .leading) {
                    ForEach(model.review.hits) { hit in
                        HStack {
                            ReviewThumbnail(photo: hit.photo)
                            Text(hit.evidence).foregroundStyle(.secondary)
                            Spacer()
                            selectButton(hit.id)
                        }
                        Divider()
                    }
                }
            }
        }
    }

    private func selectButton(_ id: String) -> some View {
        Button(model.selectedIDs.contains(id) ? "選択を解除" : "選択") {
            guard let group = model.groupByID[id] else { return }
            if model.selectedIDs.contains(id) { model.clearSelection(in: [group]) }
            else { model.selectAll(in: [group]) }
        }
    }
}

private struct ReviewThumbnail: View {
    let photo: ReviewPhoto
    var body: some View {
        VStack {
            if let data = photo.preview, let image = NSImage(data: data) {
                Image(nsImage: image).resizable().scaledToFit().frame(width: 96, height: 64)
            }
            Text(photo.name).lineLimit(1).font(.caption)
        }.frame(width: 112)
    }
}

private struct FocusImages: View {
    let sample: FocusSample
    let choose: (CGPoint) -> Void
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        VStack(spacing: 10) {
            GeometryReader { proxy in
                let scale = min(proxy.size.width / sample.imageSize.width, proxy.size.height / sample.imageSize.height)
                let size = CGSize(width: sample.imageSize.width * scale, height: sample.imageSize.height * scale)
                if let overview = NSImage(data: sample.overview) {
                    ZStack(alignment: .topLeading) {
                        Image(nsImage: overview).resizable().frame(width: size.width, height: size.height)
                        Circle().stroke(.yellow, lineWidth: 2).frame(width: 14, height: 14)
                            .position(x: sample.center.x * size.width, y: sample.center.y * size.height)
                    }
                    .frame(width: size.width, height: size.height)
                    .contentShape(Rectangle())
                    .onTapGesture { p in choose(CGPoint(x: min(1, max(0, p.x / size.width)), y: min(1, max(0, p.y / size.height)))) }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.frame(height: 150)
            if let crop = NSImage(data: sample.crop) {
                Image(nsImage: crop).resizable().interpolation(.none)
                    .frame(width: sample.cropSize.width / displayScale, height: sample.cropSize.height / displayScale)
                    .accessibilityLabel("比較位置の等倍画像")
            }
        }
    }
}
