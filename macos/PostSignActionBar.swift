import AppKit
import SwiftUI

public struct PostSignActionBar: View {
    public let session: DocumentSession
    /// Set after a batch: the bar then shows and shares every file it signed.
    public let batch: SignedBatch?
    @Binding private var locked: Bool
    public var onContinueSigning: (() -> Void)?
    @State private var showQuickLookSheet: Bool = false
    @State private var showNoMailAlert: Bool = false

    public init(session: DocumentSession, batch: SignedBatch? = nil, locked: Binding<Bool>,
                onContinueSigning: (() -> Void)? = nil) {
        self.session = session
        self.batch = batch
        self._locked = locked
        self.onContinueSigning = onContinueSigning
    }

    public var body: some View {
        if let signedURL = session.signedOutputURL {
            let tint: Color = (batch?.needsCheck ?? session.signedOutcome.needsCheck) ? .orange : .green
            VStack(alignment: .leading, spacing: 8) {
                if let batch {
                    batchContent(batch, onScreen: signedURL, tint: tint)
                } else {
                    singleContent(signedURL: signedURL, tint: tint)
                }

                ForEach(nextSteps, id: \.self) { nextStep in
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.turn.down.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.green)
                        Text("Next step: \(nextStep)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.leading, 44)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(tint.opacity(0.12))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(tint.opacity(0.45), lineWidth: 1)
                    )
            )
            .padding(.horizontal, 12)
            .padding(.top, 8)
            .coveredSheet(isPresented: $showQuickLookSheet, locked: $locked) {
                SignedPDFQuickLookSheet(
                    originalURL: URL(fileURLWithPath: session.inspected.pdf_path),
                    signedURL: signedURL,
                    pageModels: session.inspected.pages
                )
            }
            .alert("No Mail Client Configured", isPresented: $showNoMailAlert.hidden(while: $locked)) {
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(batch?.urls ?? [signedURL])
                }
                Button("OK", role: .cancel) {}
            } message: {
                Text("macOS could not open an email draft automatically. Reveal \(batch.map { "the \($0.files.count) signed files" } ?? signedURL.lastPathComponent) in Finder to attach manually.")
            }
        }
    }

    @ViewBuilder
    private func singleContent(signedURL: URL, tint: Color) -> some View {
        let outcome = session.signedOutcome
        // Too long to share the row with the buttons, where it would be cut off.
        let headlineOnTop = outcome.kind == .inkNeedsCheck
        if headlineOnTop {
            Text(outcome.headline)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
        }
        HStack(spacing: 12) {
            Image(systemName: icon(for: outcome.kind))
                .font(.title2)
                .foregroundStyle(.white)
                .padding(6)
                .background(Circle().fill(tint.gradient))

            VStack(alignment: .leading, spacing: 2) {
                if !headlineOnTop {
                    HStack(spacing: 6) {
                        Text(outcome.headline)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .layoutPriority(1)
                        if let signer = outcome.signer {
                            Text("• \(signer)")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .help(signer)
                        }
                    }
                }
                Text(signedURL.lastPathComponent)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if outcome.showsSeal { seal }

            Spacer(minLength: 8)

            draggablePill(for: signedURL)

            if session.remainingUnsignedSignatureCount > 0, let onContinueSigning {
                Button {
                    onContinueSigning()
                } label: {
                    Label("Sign Another Field…", systemImage: "signature")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }

            Button {
                showQuickLookSheet = true
            } label: {
                Label("Quick Look", systemImage: "eye")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                NSWorkspace.shared.activateFileViewerSelecting([signedURL])
            } label: {
                Label("Reveal in Finder", systemImage: "folder")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button {
                draftEmail(with: signedURL)
            } label: {
                Label("Draft Email…", systemImage: "envelope")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
    }

    /// Every file the batch signed, by name, with buttons for all of them and for the one on screen.
    /// In a narrow window the buttons go under the text.
    @ViewBuilder
    private func batchContent(_ batch: SignedBatch, onScreen signedURL: URL, tint: Color) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                batchHeadline(batch, tint: tint)
                Spacer(minLength: 8)
                batchButtons(batch)
            }
            VStack(alignment: .leading, spacing: 8) {
                batchHeadline(batch, tint: tint)
                HStack(spacing: 12) { batchButtons(batch) }
            }
        }
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .bottom, spacing: 10) {
                batchNames(batch, onScreen: signedURL)
                Spacer(minLength: 8)
                onScreenButtons(signedURL)
            }
            VStack(alignment: .leading, spacing: 8) {
                batchNames(batch, onScreen: signedURL)
                HStack(spacing: 10) { onScreenButtons(signedURL) }
            }
        }
        .padding(.leading, 44)
    }

    private func batchHeadline(_ batch: SignedBatch, tint: Color) -> some View {
        HStack(spacing: 12) {
            Image(systemName: batch.needsCheck ? "exclamationmark.triangle.fill" : "checkmark.seal.fill")
                .font(.title2)
                .foregroundStyle(.white)
                .padding(6)
                .background(Circle().fill(tint.gradient))
            Text(batch.headline)
                .font(.headline)
                .lineLimit(1)
        }
    }

    @ViewBuilder
    private func batchButtons(_ batch: SignedBatch) -> some View {
        dragPill(title: "Drag All \(batch.files.count) Signed PDFs", detail: "to a browser, EHR or email")
            .overlay(FileDragHandle(urls: batch.urls))
            .help("Drag all \(batch.files.count) signed files at once into a web page, your EHR or an email")
            .fixedSize()

        Button {
            NSWorkspace.shared.activateFileViewerSelecting(batch.urls)
        } label: {
            Label("Reveal All in Finder", systemImage: "folder")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()

        Button {
            draftEmail(subject: batch.emailSubject, body: batch.emailBody, urls: batch.urls)
        } label: {
            Label("Email All…", systemImage: "envelope")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
    }

    private func batchNames(_ batch: SignedBatch, onScreen signedURL: URL) -> some View {
        let listed = batch.listed()
        return VStack(alignment: .leading, spacing: 2) {
            ForEach(listed, id: \.url) { file in
                HStack(spacing: 5) {
                    Image(systemName: file.outcome.needsCheck ? "exclamationmark.triangle.fill" : "checkmark")
                        .foregroundStyle(file.outcome.needsCheck ? .orange : .green)
                        .frame(width: 14)
                    Text(file.name)
                        .fontWeight(file.url == signedURL ? .semibold : .regular)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(file.name)
                    if file.outcome.kind != .verified {
                        Text(file.outcome.needsCheck ? "not verified" : "ink")
                            .foregroundStyle(file.outcome.needsCheck ? .orange : .secondary)
                            .fixedSize()
                    }
                    if file.url == signedURL {
                        Text("on screen").foregroundStyle(.secondary).fixedSize()
                    }
                }
            }
            if listed.count < batch.files.count {
                Text("and \(batch.files.count - listed.count) more").foregroundStyle(.secondary)
            }
        }
        .font(.caption)
    }

    @ViewBuilder
    private func onScreenButtons(_ signedURL: URL) -> some View {
        if session.remainingUnsignedSignatureCount > 0, let onContinueSigning {
            Button(action: onContinueSigning) {
                Label("Sign Another Field…", systemImage: "signature")
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .fixedSize()
        }

        Button {
            showQuickLookSheet = true
        } label: {
            Label("Quick Look", systemImage: "eye")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .fixedSize()
        .help("Look at \(signedURL.lastPathComponent)")

        Label("Drag Only This One", systemImage: "doc")
            .font(.caption)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().strokeBorder(Color.secondary.opacity(0.5)))
            .contentShape(Capsule())
            .onDrag { NSItemProvider(contentsOf: signedURL) ?? NSItemProvider() }
            .fixedSize()
            .help("Drag only \(signedURL.lastPathComponent)")
    }

    private var nextSteps: [String] {
        if let batch { return batch.nextSteps }
        let step = session.inspected.next_step?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return step.isEmpty ? [] : [step]
    }

    private var seal: some View {
        VaultConsensusSeal(
            state: .from(
                blocked: session.inspected.blocked,
                warnings: session.inspected.warnings,
                signed: true,
                signatures: session.signedSummaries
            ),
            compact: true
        )
    }

    private func icon(for kind: SignedOutcome.Kind) -> String {
        switch kind {
        case .verified: return "checkmark.seal.fill"
        case .needsCheck, .inkNeedsCheck: return "exclamationmark.triangle.fill"
        case .ink: return "pencil.and.scribble"
        }
    }

    private func draggablePill(for url: URL) -> some View {
        dragPill(title: "Drag Signed PDF to Browser / EHR", detail: url.lastPathComponent)
            .onDrag {
                NSItemProvider(contentsOf: url) ?? NSItemProvider()
            }
            .help("Drag and drop \(url.lastPathComponent) directly into your EHR, web upload portals, or email")
    }

    private func dragPill(title: String, detail: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "doc.badge.arrow.up.fill")
                .foregroundStyle(.white)
            VStack(alignment: .leading, spacing: 0) {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                Text(detail)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            Capsule(style: .continuous)
                .fill(Color.green.gradient)
                .shadow(color: .black.opacity(0.12), radius: 2, y: 1)
        )
    }

    private func draftEmail(with url: URL) {
        let stem = url.deletingPathExtension().lastPathComponent
        draftEmail(
            subject: "Signed Form: \(stem)",
            body: session.signedOutcome.emailBody(fileName: url.lastPathComponent),
            urls: [url]
        )
    }

    private func draftEmail(subject: String, body: String, urls: [URL]) {
        guard let service = NSSharingService(named: .composeEmail),
              service.canPerform(withItems: urls) else {
            showNoMailAlert = true
            return
        }
        service.subject = subject
        service.perform(withItems: [body] + urls)
    }
}

/// Drags several files at once. SwiftUI's `onDrag` carries a single item.
struct FileDragHandle: NSViewRepresentable {
    let urls: [URL]

    func makeNSView(context: Context) -> FileDragNSView { FileDragNSView() }
    func updateNSView(_ nsView: FileDragNSView, context: Context) { nsView.urls = urls }
}

final class FileDragNSView: NSView, NSDraggingSource {
    var urls: [URL] = []
    private var dragStarted = false

    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { dragStarted = false }

    override func mouseDragged(with event: NSEvent) {
        guard !dragStarted, !urls.isEmpty else { return }
        dragStarted = true
        beginDraggingSession(with: draggingItems(at: convert(event.locationInWindow, from: nil)), event: event, source: self)
    }

    func draggingItems(at point: CGPoint) -> [NSDraggingItem] {
        urls.enumerated().map { index, url in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            let step = CGFloat(index) * 4
            item.setDraggingFrame(
                CGRect(x: point.x - 16 + step, y: point.y - 16 - step, width: 32, height: 32),
                contents: NSWorkspace.shared.icon(forFile: url.path)
            )
            return item
        }
    }

    // Copies only: a drop must never move the signed files out of their folder.
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }
}

private struct SignedPDFQuickLookSheet: View {
    enum CompareMode: String, CaseIterable, Identifiable {
        case signed = "Signed"
        case swipe = "Swipe Compare"
        case overlay = "Opacity Blend"
        var id: String { rawValue }
    }

    let originalURL: URL
    let signedURL: URL
    let pageModels: [PageSizeModel]
    @Environment(\.dismiss) private var dismiss
    @State private var compareMode: CompareMode = .signed
    @State private var splitFraction: Double = 0.5
    @State private var overlayOpacity: Double = 0.55
    @State private var zoom: Double = 0.9

    private var hasDistinctOriginal: Bool {
        originalURL.standardizedFileURL != signedURL.standardizedFileURL &&
        FileManager.default.fileExists(atPath: originalURL.path)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Label(signedURL.lastPathComponent, systemImage: "doc.text.magnifyingglass")
                    .font(.headline)
                    .lineLimit(1)
                Spacer()
                if hasDistinctOriginal {
                    Picker("Compare", selection: $compareMode) {
                        ForEach(CompareMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 286)
                }
                HStack(spacing: 4) {
                    Button { zoom = max(0.6, zoom - 0.15) } label: {
                        Image(systemName: "minus.magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Text("\(Int((zoom * 100).rounded()))%")
                        .font(.caption.monospacedDigit())
                        .frame(width: 40)
                    Button { zoom = min(2.0, zoom + 0.15) } label: {
                        Image(systemName: "plus.magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Button("Open in Preview") {
                    NSWorkspace.shared.open(signedURL)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
            }
            .padding(12)
            .background(.ultraThinMaterial)

            if hasDistinctOriginal && compareMode != .signed {
                Divider()
                HStack(spacing: 12) {
                    if compareMode == .swipe {
                        Text("Original")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Slider(value: $splitFraction, in: 0.05...0.95)
                            .frame(maxWidth: 260)
                        Text("Signed")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color(vaultHex: 0x3ec47d))
                        Text("Drag divider directly on any page to inspect changes.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Original 0%")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Slider(value: $overlayOpacity, in: 0.0...1.0)
                            .frame(maxWidth: 260)
                        Text("Signed \(Int((overlayOpacity * 100).rounded()))%")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(Color(vaultHex: 0x3ec47d))
                    }
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Color(nsColor: .controlBackgroundColor))
            }

            Divider()

            ScrollView([.vertical, .horizontal]) {
                LazyVStack(spacing: 16) {
                    let count = max(1, CGPDFDocumentCache.shared.pageCount(for: signedURL))
                    ForEach(0..<count, id: \.self) { idx in
                        let sizeModel = pageModels.indices.contains(idx) ? pageModels[idx] : PageSizeModel(w: 612, h: 792)
                        let w = sizeModel.w * zoom
                        let h = sizeModel.h * zoom
                        comparePage(index: idx, width: w, height: h)
                            .frame(width: w, height: h)
                            .background(Color.white)
                            .clipShape(RoundedRectangle(cornerRadius: 4))
                            .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity)
            }
            .background(Color(nsColor: .underPageBackgroundColor))
        }
        .frame(minWidth: 820, minHeight: 660)
    }

    @ViewBuilder
    private func comparePage(index idx: Int, width: CGFloat, height: CGFloat) -> some View {
        if !hasDistinctOriginal || compareMode == .signed {
            CGPDFPageView(pdfURL: signedURL, pageIndex: idx)
        } else if compareMode == .overlay {
            ZStack {
                CGPDFPageView(pdfURL: originalURL, pageIndex: idx)
                CGPDFPageView(pdfURL: signedURL, pageIndex: idx)
                    .opacity(overlayOpacity)
            }
        } else {
            let splitX = max(2, min(width - 2, width * splitFraction))
            let spaceName = "comparePage_\(idx)"
            ZStack(alignment: .topLeading) {
                CGPDFPageView(pdfURL: signedURL, pageIndex: idx)
                CGPDFPageView(pdfURL: originalURL, pageIndex: idx)
                    .mask(alignment: .leading) {
                        Rectangle().frame(width: splitX, height: height)
                    }
                // Bronze-gold interactive divider curtain
                ZStack {
                    Rectangle()
                        .fill(Color(vaultHex: 0xc98a2c))
                        .frame(width: 2, height: height)
                        .shadow(color: .black.opacity(0.45), radius: 2)
                    Circle()
                        .fill(Color(vaultHex: 0xc98a2c))
                        .frame(width: 22, height: 22)
                        .overlay(
                            Image(systemName: "chevron.left.chevron.right")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                        )
                        .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                }
                .frame(width: 28, height: height)
                .contentShape(Rectangle())
                .offset(x: splitX - 14)
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .named(spaceName))
                        .onChanged { value in
                            splitFraction = max(0.05, min(0.95, Double(value.location.x / max(1, width))))
                        }
                )
            }
            .coordinateSpace(name: spaceName)
        }
    }
}
