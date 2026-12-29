import SwiftUI

/// A single weighted slice for `VaultSegmentedBar`.
public struct VaultSegment: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let value: Double
    public let color: Color

    public init(id: String, label: String, value: Double, color: Color) {
        self.id = id
        self.label = label
        self.value = max(0, value)
        self.color = color
    }
}

/// Capsule segmented bar for compact status breakdowns.
public struct VaultSegmentedBar: View {
    public let segments: [VaultSegment]
    public var total: Double?
    public var dividerColor: Color = Color.black.opacity(0.45)

    public init(segments: [VaultSegment], total: Double? = nil, dividerColor: Color = Color.black.opacity(0.45)) {
        self.segments = segments
        self.total = total
        self.dividerColor = dividerColor
    }

    private var denom: Double {
        let sum = segments.reduce(0) { $0 + $1.value }
        return max(total ?? sum, 0.0001)
    }

    public var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.primary.opacity(0.08)))
            var x = CGFloat.zero
            let d = denom
            for seg in segments where seg.value > 0 {
                let w = max(0, min(size.width - x, size.width * CGFloat(seg.value / d)))
                let rect = CGRect(x: x, y: 0, width: w, height: size.height)
                ctx.fill(
                    Path(rect),
                    with: .linearGradient(
                        Gradient(colors: [seg.color, seg.color.opacity(0.76)]),
                        startPoint: .zero,
                        endPoint: CGPoint(x: 0, y: size.height)
                    )
                )
                if x > 0 && w > 2 {
                    ctx.fill(Path(CGRect(x: x, y: 0, width: 1.25, height: size.height)), with: .color(dividerColor))
                }
                x += w
            }
        }
        .clipShape(Capsule())
        .accessibilityElement()
        .accessibilityLabel(segments.filter { $0.value > 0 }.map { "\($0.label) \(Int($0.value.rounded()))" }.joined(separator: ", "))
    }
}

/// Compact tabular-digit capsule pill with a live indicator dot or icon.
public struct VaultStatusPill: View {
    public let text: String
    public var tint: Color = .secondary
    public var systemImage: String?
    public var pulse: Bool = false

    public init(_ text: String, tint: Color = .secondary, systemImage: String? = nil, pulse: Bool = false) {
        self.text = text
        self.tint = tint
        self.systemImage = systemImage
        self.pulse = pulse
    }

    public var body: some View {
        HStack(spacing: 5) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(tint)
            } else {
                Circle()
                    .fill(tint)
                    .frame(width: 6, height: 6)
                    .shadow(color: pulse ? tint.opacity(0.85) : .clear, radius: pulse ? 4 : 0)
            }
            Text(text)
                .font(.system(size: 11, weight: .medium))
                .monospacedDigit()
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(tint.opacity(0.13), in: Capsule())
        .overlay(Capsule().stroke(tint.opacity(0.28), lineWidth: 0.75))
    }
}

// MARK: - 3-Ring Consensus Seal (qpdf • pyHanko • CoreGraphics)

public enum VaultReaderVerdict: String, Equatable, Sendable {
    case pending
    case agreed
    case warning
    case verified
    case faulted

    public var color: Color {
        switch self {
        case .pending:  return Color.secondary.opacity(0.65)
        case .agreed:   return Color(vaultHex: 0x3ec47d)
        case .warning:  return Color(vaultHex: 0xd98a2b)
        case .verified: return Color(vaultHex: 0x45d98e)
        case .faulted:  return Color(vaultHex: 0xd93644)
        }
    }

    public var shortWord: String {
        switch self {
        case .pending:  return "Pending"
        case .agreed:   return "Agreed"
        case .warning:  return "Review"
        case .verified: return "Verified"
        case .faulted:  return "Fault"
        }
    }
}

public struct VaultConsensusState: Equatable, Sendable {
    public let qpdf: VaultReaderVerdict
    public let pyHanko: VaultReaderVerdict
    public let coreGraphics: VaultReaderVerdict
    public let headline: String
    public let detail: String

    public init(
        qpdf: VaultReaderVerdict,
        pyHanko: VaultReaderVerdict,
        coreGraphics: VaultReaderVerdict,
        headline: String,
        detail: String
    ) {
        self.qpdf = qpdf
        self.pyHanko = pyHanko
        self.coreGraphics = coreGraphics
        self.headline = headline
        self.detail = detail
    }

    public var isLockedEmerald: Bool {
        qpdf == .verified && pyHanko == .verified && coreGraphics == .verified
    }

    public var isAgreed: Bool {
        (qpdf == .agreed || qpdf == .verified) &&
        (pyHanko == .agreed || pyHanko == .verified) &&
        (coreGraphics == .agreed || coreGraphics == .verified)
    }

    public var isFractured: Bool {
        qpdf == .faulted || pyHanko == .faulted || coreGraphics == .faulted
    }

    public var primaryColor: Color {
        if isFractured { return Color(vaultHex: 0xd93644) }
        if qpdf == .warning || pyHanko == .warning || coreGraphics == .warning { return Color(vaultHex: 0xd98a2b) }
        if isLockedEmerald { return Color(vaultHex: 0x45d98e) }
        if isAgreed { return Color(vaultHex: 0xc98a2c) }
        return Color.secondary
    }

    public static func from(verifyResult res: VerifyResult) -> VaultConsensusState {
        if !res.reader_problems.isEmpty {
            let joined = res.reader_problems.joined(separator: " ").lowercased()
            let hitQ = joined.contains("qpdf")
            let hitP = joined.contains("pyhanko")
            let hitC = joined.contains("apple") || joined.contains("coregraphics")
            let anyNamed = hitQ || hitP || hitC
            return VaultConsensusState(
                qpdf: (!anyNamed || hitQ) ? .faulted : .agreed,
                pyHanko: (!anyNamed || hitP) ? .faulted : .agreed,
                coreGraphics: (!anyNamed || hitC) ? .faulted : .agreed,
                headline: "Reader Disagreement",
                detail: "\(res.reader_problems.count) problem(s) reported across PDF readers."
            )
        }
        if !res.signatures.isEmpty && res.signatures.contains(where: { !$0.ok }) {
            return VaultConsensusState(
                qpdf: .agreed,
                pyHanko: .faulted,
                coreGraphics: .agreed,
                headline: "Signature Verification Failed",
                detail: "One or more signatures failed cryptographic or trust checks."
            )
        }
        if !res.signatures.isEmpty && res.signatures.allSatisfy(\.ok) {
            let warnNote = res.warnings.isEmpty ? "All signatures intact and trusted." : "\(res.warnings.count) viewer warning(s) noted."
            return VaultConsensusState(
                qpdf: .verified,
                pyHanko: .verified,
                coreGraphics: .verified,
                headline: "3/3 Readers Verified",
                detail: warnNote
            )
        }
        let v: VaultReaderVerdict = res.warnings.isEmpty ? .agreed : .warning
        return VaultConsensusState(
            qpdf: v, pyHanko: v, coreGraphics: v,
            headline: res.warnings.isEmpty ? "Structure Agreed (Unsigned)" : "Unsigned • Viewer Warnings",
            detail: res.warnings.isEmpty ? "No digital signatures present yet." : "\(res.warnings.count) viewer warning(s) flagged."
        )
    }

    public static func from(
        blocked: String?,
        warnings: [String],
        signed: Bool,
        signatures: [SignatureSummary],
        preFlightReady: Bool = false
    ) -> VaultConsensusState {
        if let blocked, !blocked.isEmpty {
            let lower = blocked.lowercased()
            let hitQ = lower.contains("qpdf")
            let hitP = lower.contains("pyhanko")
            let hitC = lower.contains("apple") || lower.contains("coregraphics")
            let anyNamed = hitQ || hitP || hitC
            return VaultConsensusState(
                qpdf: (!anyNamed || hitQ) ? .faulted : .pending,
                pyHanko: (!anyNamed || hitP) ? .faulted : .pending,
                coreGraphics: (!anyNamed || hitC) ? .faulted : .pending,
                headline: "Pre-Flight Refused",
                detail: "3-reader gate blocked signing on this file."
            )
        }
        if signed {
            if !signatures.isEmpty && signatures.allSatisfy(\.ok) {
                return VaultConsensusState(
                    qpdf: .verified,
                    pyHanko: .verified,
                    coreGraphics: .verified,
                    headline: "3/3 Readers Verified",
                    detail: "\(signatures.count) signature(s) passed post-sign checks."
                )
            }
            if signatures.contains(where: { !$0.ok }) {
                return VaultConsensusState(
                    qpdf: .agreed,
                    pyHanko: .faulted,
                    coreGraphics: .agreed,
                    headline: "Signature Check Failed",
                    detail: "Review signature details before sharing."
                )
            }
            return VaultConsensusState(
                qpdf: .pending,
                pyHanko: .pending,
                coreGraphics: .pending,
                headline: "Signed Copy Saved",
                detail: "Run Verify to confirm 3-reader signature status."
            )
        }
        if preFlightReady {
            let v: VaultReaderVerdict = warnings.isEmpty ? .agreed : .warning
            return VaultConsensusState(
                qpdf: v, pyHanko: v, coreGraphics: v,
                headline: warnings.isEmpty ? "Pre-Flight 3/3 Agreed" : "Pre-Flight • Warnings",
                detail: warnings.isEmpty ? "Awaiting signature confirmation." : "\(warnings.count) warning(s) require review."
            )
        }
        if !warnings.isEmpty {
            return VaultConsensusState(
                qpdf: .warning, pyHanko: .warning, coreGraphics: .warning,
                headline: "Awaiting Signature",
                detail: "\(warnings.count) warning(s) flagged during inspection."
            )
        }
        return VaultConsensusState(
            qpdf: .pending, pyHanko: .pending, coreGraphics: .pending,
            headline: "Awaiting Signature",
            detail: "qpdf, pyHanko, and CoreGraphics verify after signing."
        )
    }
}

/// Animated 3-Ring Consensus Seal representing `qpdf`, `pyHanko`, and `CoreGraphics` reader verdicts.
public struct VaultConsensusSeal: View {
    public let state: VaultConsensusState
    public var compact: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var settled: Bool = false

    public init(state: VaultConsensusState, compact: Bool = false) {
        self.state = state
        self.compact = compact
    }

    public var body: some View {
        HStack(spacing: compact ? 8 : 12) {
            ZStack {
                ring(verdict: state.qpdf, diameter: compact ? 30 : 48, width: compact ? 2.2 : 3.0, baseDeg: -14)
                ring(verdict: state.pyHanko, diameter: compact ? 22 : 36, width: compact ? 2.0 : 2.6, baseDeg: 38)
                ring(verdict: state.coreGraphics, diameter: compact ? 14 : 24, width: compact ? 1.8 : 2.2, baseDeg: 92)
                Image(systemName: centerIcon)
                    .font(.system(size: compact ? 8 : 11, weight: .bold))
                    .foregroundStyle(state.isLockedEmerald ? Color(vaultHex: 0xf7e1a0) : state.primaryColor)
            }
            .frame(width: compact ? 34 : 54, height: compact ? 34 : 54)
            .shadow(color: state.isLockedEmerald || state.isFractured ? state.primaryColor.opacity(0.45) : .clear, radius: compact ? 4 : 7)

            VStack(alignment: .leading, spacing: compact ? 2 : 4) {
                Text(state.headline)
                    .font(compact ? .caption.weight(.semibold) : .subheadline.weight(.semibold))
                    .foregroundStyle(state.isFractured ? state.primaryColor : .primary)
                    .lineLimit(1)
                if !compact {
                    Text(state.detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                HStack(spacing: 4) {
                    readerChip("qpdf", verdict: state.qpdf)
                    readerChip("pyHanko", verdict: state.pyHanko)
                    readerChip("CG", verdict: state.coreGraphics)
                }
            }
            if !compact { Spacer(minLength: 0) }
        }
        .padding(.horizontal, compact ? 8 : 11)
        .padding(.vertical, compact ? 5 : 9)
        .background(
            RoundedRectangle(cornerRadius: compact ? 8 : 10, style: .continuous)
                .fill(state.primaryColor.opacity(state.isLockedEmerald || state.isFractured ? 0.12 : 0.07))
        )
        .overlay(
            RoundedRectangle(cornerRadius: compact ? 8 : 10, style: .continuous)
                .strokeBorder(state.primaryColor.opacity(state.isLockedEmerald ? 0.48 : 0.28), lineWidth: 0.9)
        )
        .onAppear {
            if reduceMotion { settled = true }
            else { withAnimation(.spring(response: 0.62, dampingFraction: 0.72)) { settled = true } }
        }
        .onChange(of: state) { _, _ in
            guard !reduceMotion else { settled = true; return }
            settled = false
            withAnimation(.spring(response: 0.58, dampingFraction: 0.70)) { settled = true }
        }
        .accessibilityElement(children: .combine)
    }

    private var centerIcon: String {
        if state.isFractured { return "xmark" }
        if state.isLockedEmerald { return "lock.fill" }
        if state.isAgreed { return "checkmark" }
        return "shield"
    }

    private func ring(verdict: VaultReaderVerdict, diameter: CGFloat, width: CGFloat, baseDeg: Double) -> some View {
        let trimEnd: CGFloat = {
            switch verdict {
            case .verified: return 1.0
            case .agreed:   return 0.92
            case .warning:  return 0.78
            case .pending:  return 0.62
            case .faulted:  return 0.56
            }
        }()
        let angle = settled ? (verdict == .verified ? 0.0 : baseDeg * 0.4) : baseDeg
        let style = verdict == .faulted
            ? StrokeStyle(lineWidth: width, lineCap: .round, dash: [4, 3])
            : StrokeStyle(lineWidth: width, lineCap: .round)
        return Circle()
            .trim(from: 0, to: trimEnd)
            .stroke(verdict.color, style: style)
            .frame(width: diameter, height: diameter)
            .rotationEffect(.degrees(angle - 90))
    }

    private func readerChip(_ name: String, verdict: VaultReaderVerdict) -> some View {
        HStack(spacing: 3) {
            Circle().fill(verdict.color).frame(width: 5, height: 5)
            Text(name)
                .font(.system(size: compact ? 8.5 : 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 4.5)
        .padding(.vertical, 1.5)
        .background(Capsule().fill(verdict.color.opacity(0.11)))
    }
}
