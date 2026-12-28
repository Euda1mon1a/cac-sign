import CoreGraphics
import Foundation

// MARK: - Core Value & Party Primitives

public enum FieldParty: String, Codable, CaseIterable, Sendable {
    case patient
    case signer
    case sponsor
    case other
}

public enum FormValue: Codable, Equatable, Hashable, Sendable {
    case text(String)
    case bool(Bool)

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let b = try? container.decode(Bool.self) {
            self = .bool(b)
        } else if let s = try? container.decode(String.self) {
            self = .text(s)
        } else if container.decodeNil() {
            self = .text("")
        } else {
            self = .text("")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .text(let s): try container.encode(s)
        case .bool(let b): try container.encode(b)
        }
    }

    public var stringValue: String {
        switch self {
        case .text(let s): return s
        case .bool(let b): return b ? "yes" : ""
        }
    }

    public var boolValue: Bool {
        switch self {
        case .bool(let b): return b
        case .text(let s):
            let norm = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return ["x", "yes", "y", "true", "on", "1", "checked"].contains(norm)
        }
    }

    public func isBlank(forKind kind: String) -> Bool {
        if kind == "checkbox" { return !boolValue }
        return stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var jsonObject: Any {
        switch self {
        case .text(let s): return s
        case .bool(let b): return b
        }
    }
}

// MARK: - Document & Form Inspection Models

public struct PageSizeModel: Codable, Equatable, Hashable, Sendable {
    public let w: Double
    public let h: Double
    public init(w: Double, h: Double) { self.w = w; self.h = h }
}

public struct ChoiceOption: Codable, Equatable, Hashable, Sendable {
    public let value: String
    public let label: String
    public init(value: String, label: String) { self.value = value; self.label = label }
}

public struct WidgetPlacement: Codable, Equatable, Hashable, Sendable {
    public var page: Int
    /// Normalized display fractions: [left, top, right, bottom] in 0...1
    public var box: [Double]
    public var option: String?

    public init(page: Int, box: [Double], option: String? = nil) {
        self.page = page
        self.box = box
        self.option = option
    }
}

public struct SignatureSummary: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { "\(field ?? "sig")|\(signer)|\(when)" }
    public let field: String?
    public let signer: String
    public let when: String
    public let ok: Bool
    public let detail: String

    public init(field: String? = nil, signer: String, when: String, ok: Bool, detail: String) {
        self.field = field
        self.signer = signer
        self.when = when
        self.ok = ok
        self.detail = detail
    }
}

public struct FormFieldModel: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { name }
    public var name: String
    public var label: String?
    public var kind: String
    public var value: FormValue
    public var widgets: [WidgetPlacement]
    public var readonly: Bool
    public var locked: Bool
    public var required: Bool
    public var multiline: Bool
    public var maxlen: Int?
    public var editable: Bool
    public var options: [String]?
    public var choice_options: [ChoiceOption]?
    public var custom: Bool?
    public var signature: SignatureSummary?
    public var proposed: FormValue?
    public var added: Bool?
    public var detected: Bool?
    public var sig_role: String?
    public var exclusive_group: String?
    public var sig_polarity: String?
    public var sig_context: String?

    public init(
        name: String,
        label: String? = nil,
        kind: String,
        value: FormValue,
        widgets: [WidgetPlacement],
        readonly: Bool = false,
        locked: Bool = false,
        required: Bool = false,
        multiline: Bool = false,
        maxlen: Int? = nil,
        editable: Bool = true,
        options: [String]? = nil,
        choice_options: [ChoiceOption]? = nil,
        custom: Bool? = nil,
        signature: SignatureSummary? = nil,
        proposed: FormValue? = nil,
        added: Bool? = nil,
        detected: Bool? = nil,
        sig_role: String? = nil,
        exclusive_group: String? = nil,
        sig_polarity: String? = nil,
        sig_context: String? = nil
    ) {
        self.name = name
        self.label = label
        self.kind = kind
        self.value = value
        self.widgets = widgets
        self.readonly = readonly
        self.locked = locked
        self.required = required
        self.multiline = multiline
        self.maxlen = maxlen
        self.editable = editable
        self.options = options
        self.choice_options = choice_options
        self.custom = custom
        self.signature = signature
        self.proposed = proposed
        self.added = added
        self.detected = detected
        self.sig_role = sig_role
        self.exclusive_group = exclusive_group
        self.sig_polarity = sig_polarity
        self.sig_context = sig_context
    }

    public var displayLabel: String {
        if let label, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return label
        }
        return name
    }

    public var isInteractiveInput: Bool {
        kind != "signature" && !readonly && !locked && editable
    }
}

/// Fields still to fill in, in reading order. An unticked box is usually a real answer, so it
/// counts as blank only when the form marks it required.
extension FormFieldModel {
    /// Why `value` won't go in this text box, or nil. Typing past the limit is allowed and flagged, never cut:
    /// the worker refuses the same values (`over_limit`), and counts characters the same way.
    public func overLimitNote(for value: FormValue) -> String? {
        guard kind == "text", let maxlen, maxlen > 0 else { return nil }
        let count = value.stringValue.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars.count
        return count > maxlen ? "\(count) characters, but this box holds \(maxlen). Shorten it." : nil
    }
}

public enum BlankFields {
    public static func list(in fields: [FormFieldModel], values: [String: FormValue]) -> [FormFieldModel] {
        inReadingOrder(fields).filter { isBlank($0, values) }
    }

    /// The first blank after `name`, wrapping to the top; nil when nothing is blank.
    public static func next(after name: String?, in fields: [FormFieldModel], values: [String: FormValue]) -> FormFieldModel? {
        let ordered = inReadingOrder(fields)
        let start = ordered.firstIndex { $0.name == name }.map { $0 + 1 } ?? 0
        return (ordered[start...] + ordered[..<start]).first { isBlank($0, values) }
    }

    private static func isBlank(_ field: FormFieldModel, _ values: [String: FormValue]) -> Bool {
        field.isInteractiveInput && (field.kind != "checkbox" || field.required)
            && (values[field.name] ?? field.value).isBlank(forKind: field.kind)
    }

    /// A damaged or hostile PDF can place a field anywhere, and Int() traps on a number it cannot hold.
    private static func onPage(_ fraction: Double) -> Double {
        fraction.isFinite ? min(max(fraction, 0), 1) : 0
    }

    private static func inReadingOrder(_ fields: [FormFieldModel]) -> [FormFieldModel] {
        func position(_ field: FormFieldModel) -> (Int, Int, Double) {
            guard let widget = field.widgets.first, widget.box.count == 4 else { return (.max, 0, 0) }
            return (widget.page, Int((onPage(widget.box[1]) * 100).rounded()), onPage(widget.box[0])) // 1% of a page: one printed row
        }
        return fields.sorted { position($0) < position($1) }
    }
}

/// Asks the page to scroll to a field, and to put the cursor in it when `focus` is set.
public struct FieldReveal: Equatable, Sendable {
    public let id = UUID()
    public let name: String
    public let focus: Bool
}

public struct MatchedProfileSummary: Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let description: String
    public init(id: String, description: String) { self.id = id; self.description = description }
}

public struct AutocompleteItem: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { "\(key)|\(value)" }
    public let key: String
    public let value: String
    public init(key: String, value: String) { self.key = key; self.value = value }
}

public struct PriorSignNote: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { "\(when)|\(name)" }
    public let when: String
    public let name: String
    public init(when: String, name: String) { self.when = when; self.name = name }
}

public struct SuggestedSignatureBox: Codable, Equatable, Hashable, Sendable {
    public var page: Int
    public var box: [Double]
    public var label: String?
    public init(page: Int, box: [Double], label: String? = nil) {
        self.page = page
        self.box = box
        self.label = label
    }
}

public struct InspectedDocument: Codable, Equatable, Sendable {
    public let source_path: String
    public let pdf_path: String
    public let file: String
    public let conversion_note: String?
    public let sha256: String
    public let pages: [PageSizeModel]
    public let profile: MatchedProfileSummary?
    public let reason: String?
    public let next_step: String?
    public var fields: [FormFieldModel]
    public var sign_target: String?
    public var suggested_signature: SuggestedSignatureBox?
    public let blocked: String?
    public var notes: [String]
    public let warnings: [String]
    public let profile_fields: [String]?
    public var autocomplete: [AutocompleteItem]
    public let signed_before: [PriorSignNote]
}

/// One file a multi-file open or batch signing could not finish, and why.
public struct FileFailure: Codable, Equatable, Sendable {
    public let file: String
    public let error: String
    public init(file: String, error: String) { self.file = file; self.error = error }

    /// "Opened 2 of 4. Not opened: a.pdf (it needs a password to open); b.pdf (…)."
    public static func summary(_ verb: String, done: Int, of total: Int, failures: [FileFailure]) -> String {
        let named = failures.map { f -> String in
            let reason = f.error.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            return "\(f.file) (\(reason.isEmpty ? "no reason given" : reason))"
        }
        return "\(verb.capitalized) \(done) of \(total). Not \(verb): \(named.joined(separator: "; "))."
    }

    /// Files a batch did sign, but where not every digital signature verified afterward.
    public static func unverified(_ files: [String]) -> String {
        "Signed, not verified: \(files.joined(separator: ", ")). Check each before sending."
    }
}

public struct InspectBatchResponse: Codable, Equatable, Sendable {
    public let documents: [InspectedDocument]
    public let failed: [FileFailure]?
}

// MARK: - Execution & Signing RPC Payloads

public struct FieldAddition: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let kind: String
    public let label: String
    public let page: Int
    public let box: [Double]

    public init(name: String, kind: String, label: String, page: Int, box: [Double]) {
        self.name = name
        self.kind = kind
        self.label = label
        self.page = page
        self.box = box
    }

    public var dictionaryObject: [String: Any] {
        ["name": name, "kind": kind, "label": label, "page": page, "box": box]
    }
}

public struct PreparedChange: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { "\(name)|\(from)|\(to)" }
    public let name: String
    public let from: String
    public let to: String
    public let flags: [String]
}

public struct FillCopyResult: Codable, Equatable, Sendable {
    public let saved: Bool
    public let output: String?
    public let name: String?
    public let text: String
}

public struct PrepareResult: Codable, Equatable, Sendable {
    public let ready: Bool
    public let job_id: String?
    public let stage_path: String?
    public let pages: Int?
    public let `where`: SuggestedSignatureBox?
    public let where_boxes: [SuggestedSignatureBox]?
    public let changes: [PreparedChange]?
    public let warnings: [String]?
    public let signed_before: [PriorSignNote]?
    public let needs_ack: Bool?
    public let text: String?

    /// True when the warnings already shown to the signer are all this file needs acknowledged. A new
    /// warning, or an edit flagged for its own review, is not covered.
    public func isCovered(bySeenWarnings seen: [String]) -> Bool {
        guard (changes ?? []).allSatisfy({ $0.flags.isEmpty }) else { return false }
        let own = warnings ?? []
        return own.isEmpty ? needs_ack != true : Set(own).isSubset(of: Set(seen))
    }
}

public struct SignatureSlotSuggestion: Equatable, Hashable, Sendable {
    public let fieldName: String
    public let label: String
    public let role: String
    public let exclusiveGroup: String?
    public let polarity: String

    public init(
        fieldName: String,
        label: String,
        role: String,
        exclusiveGroup: String? = nil,
        polarity: String = "none"
    ) {
        self.fieldName = fieldName
        self.label = label
        self.role = role
        self.exclusiveGroup = exclusiveGroup
        self.polarity = polarity
    }
}

public struct CommitResult: Codable, Equatable, Sendable {
    public let signed: Bool
    public let cancelled: Bool
    public let card_error: Bool
    public let needs_ack: Bool?
    public let text: String
    public let output: String?
    public let name: String?
    public let sha256: String?
    public let signatures: [SignatureSummary]?
    public let next_step: String?
}

public struct QuickSignItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String { path }
    public let path: String
    public let file: String
    public let can_sign: Bool
    public let summary: String
    public let warnings: [String]
    public let signed: Bool
    public let output: String?
    public let error: String?
}

public struct QuickSignResult: Codable, Equatable, Sendable {
    public let items: [QuickSignItem]
    public let stopped_early: Bool
}

public struct VerifyResult: Codable, Equatable, Sendable {
    public let file: String
    public let reader_problems: [String]
    public let warnings: [String]
    public let signatures: [SignatureSummary]
}

// MARK: - Settings, Personas, Profiles, Ledger & Diagnostics

public struct SignerPersona: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var fields: [String: String]

    public init(id: String, name: String, fields: [String: String]) {
        self.id = id
        self.name = name
        self.fields = fields
    }

    public static let supportedKeys: [(key: String, label: String, placeholder: String)] = [
        ("full_name", "Full Name", "JANE Q. DOE, MD"),
        ("title", "Title / Role", "Staff Physician"),
        ("duty_phone", "Duty Phone", "(555) 555-0100"),
        ("fax", "Fax Number", "(555) 555-0199"),
        ("npi", "NPI (10-digit)", "1234567890"),
        ("dea", "DEA Number", "BD1234567"),
        ("license", "State License", "MD-12345"),
        ("clinic", "Clinic / Department", "Family Medicine Clinic"),
        ("unit", "Command / MTF", "Medical Treatment Facility"),
        ("email", "Duty Email", "jane.q.doe.mil@health.mil")
    ]
}

public struct PersonasState: Codable, Equatable, Sendable {
    public var active_id: String
    public var personas: [SignerPersona]
    public var autocomplete: [AutocompleteItem]?

    public init(active_id: String, personas: [SignerPersona], autocomplete: [AutocompleteItem]? = nil) {
        self.active_id = active_id
        self.personas = personas
        self.autocomplete = autocomplete
    }

    public var activePersona: SignerPersona? {
        personas.first(where: { $0.id == active_id }) ?? personas.first
    }
}

public struct ProfileFillSpec: Codable, Equatable, Hashable, Sendable {
    public var value: String
    public var if_empty: Bool
    public init(value: String, if_empty: Bool = true) {
        self.value = value
        self.if_empty = if_empty
    }
}

public struct FormProfileSpec: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var description: String
    public var source: String? // "bundled" or "user"
    public var match_fields: [String]
    public var require_signed: [String]
    public var sign_field: String?
    public var reason: String?
    public var fill: [String: ProfileFillSpec]
    public var next_step: String?

    public init(
        id: String,
        description: String,
        source: String? = "user",
        match_fields: [String],
        require_signed: [String] = [],
        sign_field: String? = nil,
        reason: String? = nil,
        fill: [String: ProfileFillSpec] = [:],
        next_step: String? = nil
    ) {
        self.id = id
        self.description = description
        self.source = source
        self.match_fields = match_fields
        self.require_signed = require_signed
        self.sign_field = sign_field
        self.reason = reason
        self.fill = fill
        self.next_step = next_step
    }
}

public struct ProfilesListResponse: Codable, Equatable, Sendable {
    public let profiles: [FormProfileSpec]
}

public struct LedgerRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: String { "\(when)|\(output_sha256)|\(output)" }
    public let when: String
    public let when_display: String
    public let input_sha256: String
    public let output: String
    public let output_sha256: String
    public let field: String
    public let signer: String
    public let exists: Bool
}

public struct LedgerListResponse: Codable, Equatable, Sendable {
    public let entries: [LedgerRecord]
}

public struct RenderPageResponse: Codable, Equatable, Sendable {
    public let png_base64: String
}

public struct SystemDiagnostics: Codable, Equatable, Sendable {
    public let python_version: String
    public let pyhanko_version: String
    public let pikepdf_version: String
    public let libreoffice_path: String?
    public let opensc_path: String?
    public let dod_roots_trusted: Bool
    public let dod_ca_count: Int
    public let app_support_path: String
}

/// How the reviewed document is signed: a CAC digital signature, or the saved
/// signature picture ("ink") for when there is no card or the form wants ink.
public enum SignMode: String, Codable, Sendable {
    case cac
    case ink
}

/// What the app may say about a file it just finished. Ink is a picture of a signature, so it is
/// never called CAC-signed or verified, and a CAC result names the signature added now rather than
/// an earlier signer's (the applicant's, on a form you counter-sign). One signature that fails, new
/// or old, is enough to say so.
public struct SignedOutcome: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case verified, needsCheck, ink, inkNeedsCheck }

    public let kind: Kind
    /// The signer added in this step. Nil for ink, and when no new signature was found.
    public let signer: String?
    /// The three-reader seal is a verdict on the digital signatures in the file. It would read as a
    /// verdict on ink, or on a signature that isn't there, so then it shows only a failure.
    public let showsSeal: Bool

    public init(mode: SignMode, signatures: [SignatureSummary], signedBefore: Set<String>) {
        let failed = signatures.contains { !$0.ok }
        guard mode == .cac else {
            kind = failed ? .inkNeedsCheck : .ink
            signer = nil
            showsSeal = failed
            return
        }
        // Without a field name a signature can't be told from an earlier one, so it doesn't count as new.
        let added = signatures.filter { sig in sig.field.map { !signedBefore.contains($0) } ?? false }
        kind = added.isEmpty || failed ? .needsCheck : .verified
        signer = added.last?.signer
        showsSeal = !added.isEmpty || failed
    }

    public var needsCheck: Bool { kind == .needsCheck || kind == .inkNeedsCheck }

    public var headline: String {
        switch kind {
        case .verified: return "Signed & Verified"
        case .needsCheck: return "Signed, Not Verified"
        case .ink: return "Signed with Ink (Not a Digital Signature)"
        case .inkNeedsCheck: return "Signed with Ink. An Existing Digital Signature Did Not Verify"
        }
    }

    /// For the message banner when the worker sends no text of its own.
    public func bannerText(fileName: String) -> String {
        kind == .verified ? "Signed & verified \(fileName)." : "\(headline): \(fileName)."
    }

    public func emailBody(fileName: String) -> String {
        let what: String
        var caveat = ""
        switch kind {
        case .verified:
            what = "CAC-signed PDF"
        case .needsCheck where signer == nil:
            what = "PDF"
            caveat = " No new digital signature was found in it."
        case .needsCheck:
            what = "CAC-signed PDF"
            caveat = " Not every digital signature in it verified."
        case .ink, .inkNeedsCheck:
            what = "PDF, signed with ink rather than a digital signature"
            if kind == .inkNeedsCheck { caveat = " An existing digital signature in it did not verify." }
        }
        return "Attached is the \(what) (\(fileName)).\(caveat) Please review before sending."
    }
}

/// Everything one batch signed, so the bar afterwards speaks for all of it and not just the file on screen.
public struct SignedBatch: Equatable, Sendable {
    public struct File: Equatable, Sendable {
        public let url: URL
        public let outcome: SignedOutcome
        public let nextStep: String?

        public init(url: URL, outcome: SignedOutcome, nextStep: String? = nil) {
            self.url = url
            self.outcome = outcome
            self.nextStep = nextStep
        }

        public var name: String { url.lastPathComponent }
    }

    public let files: [File]

    /// Nil for fewer than two files: a single file has its own bar.
    public init?(files: [File]) {
        guard files.count >= 2 else { return nil }
        self.files = files
    }

    public var urls: [URL] { files.map(\.url) }

    /// The names the bar lists. A long batch is cut short, but never at the cost of a file to check.
    public func listed(limit: Int = 6) -> [File] {
        guard files.count > limit else { return files }
        let check = files.filter(\.outcome.needsCheck)
        return check + files.filter { !$0.outcome.needsCheck }.prefix(max(0, limit - check.count))
    }

    public var needsCheck: Bool { files.contains { $0.outcome.needsCheck } }

    public var headline: String {
        let unverified = files.filter(\.outcome.needsCheck).count
        if unverified > 0 { return "\(files.count) Files Signed, \(unverified) Not Verified" }
        let all = files.allSatisfy { $0.outcome.kind == .verified }
        return "\(files.count) Files Signed\(all ? " & Verified" : "")"
    }

    /// Forms of one kind share a next step, so each is said once.
    public var nextSteps: [String] {
        var seen = Set<String>()
        return files.compactMap { $0.nextStep?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    public var emailSubject: String { "Signed Forms: \(files.count) files" }

    public var emailBody: String {
        let all = files.allSatisfy { $0.outcome.kind == .verified }
        let list = files.map { "- \($0.name)" + ($0.outcome.kind == .verified ? "" : " (\($0.outcome.headline))") }
        return "Attached are \(files.count) \(all ? "CAC-signed PDFs" : "PDFs"):\n"
            + list.joined(separator: "\n") + "\nPlease review before sending."
    }
}

/// The saved signature lifted from a PDF signed in Preview (`ink_status` / `ink_save`).
public struct InkStatus: Codable, Equatable, Sendable {
    public let saved: Bool
    public let width: Double?
    public let height: Double?
    public let png_base64: String?
    public let text: String?

    public var pngData: Data? { png_base64.flatMap { Data(base64Encoded: $0) } }
}

// MARK: - Native Runtime & UI Domain Models

public struct CACCertificateInfo: Equatable, Identifiable, Sendable {
    public let id: String
    public let commonName: String
    public let issuer: String
    public let keyUsage: String
    public let expires: Date?
    public let expiresDisplay: String
    public let daysRemaining: Int?
    public let isPreferredSigningCert: Bool

    public init(
        id: String,
        commonName: String,
        issuer: String,
        keyUsage: String,
        expires: Date?,
        expiresDisplay: String,
        daysRemaining: Int?,
        isPreferredSigningCert: Bool
    ) {
        self.id = id
        self.commonName = commonName
        self.issuer = issuer
        self.keyUsage = keyUsage
        self.expires = expires
        self.expiresDisplay = expiresDisplay
        self.daysRemaining = daysRemaining
        self.isPreferredSigningCert = isPreferredSigningCert
    }
}

public struct CACCardStatus: Equatable, Sendable {
    public enum Readiness: Equatable, Sendable {
        case noCard
        case ready
        case expiringSoon(days: Int)
        case untrustedRoots
        case error(String)
    }

    public let readiness: Readiness
    public let preferredCert: CACCertificateInfo?
    public let certificates: [CACCertificateInfo]
    public let dodRootsTrusted: Bool
    public let foundationModelsAvailable: Bool

    public init(
        readiness: Readiness,
        preferredCert: CACCertificateInfo? = nil,
        certificates: [CACCertificateInfo] = [],
        dodRootsTrusted: Bool = false,
        foundationModelsAvailable: Bool = false
    ) {
        self.readiness = readiness
        self.preferredCert = preferredCert
        self.certificates = certificates
        self.dodRootsTrusted = dodRootsTrusted
        self.foundationModelsAvailable = foundationModelsAvailable
    }

    public static let initial = CACCardStatus(readiness: .noCard)
}

public struct PatientContext: Equatable, Sendable {
    public let displayName: String
    public let fields: [String: String]

    public init(displayName: String, fields: [String: String]) {
        self.displayName = displayName
        self.fields = fields
    }
}

public enum CanvasTool: String, CaseIterable, Equatable, Sendable {
    case select
    case addText
    case addCheck
    case drawSignature

    public var label: String {
        switch self {
        case .select: return "Select"
        case .addText: return "Add Text"
        case .addCheck: return "Add Check"
        case .drawSignature: return "Draw Signature"
        }
    }

    public var systemImage: String {
        switch self {
        case .select: return "cursorarrow"
        case .addText: return "character.textbox"
        case .addCheck: return "checkmark.square"
        case .drawSignature: return "signature"
        }
    }
}

public struct AdvisoryCandidate: Equatable, Identifiable, Sendable {
    public var id: String { fieldName }
    public let fieldName: String
    public let label: String
    public let suggestedText: String
    public let source: String

    public init(fieldName: String, label: String, suggestedText: String, source: String) {
        self.fieldName = fieldName
        self.label = label
        self.suggestedText = suggestedText
        self.source = source
    }
}

public enum DisplayBoxGeometry {
    /// Convert normalized [left, top, right, bottom] (0...1) into a CGRect inside a top-left-origin flipped view of `pageSize`.
    public static func viewRect(for box: [Double], in pageSize: CGSize) -> CGRect {
        guard box.count == 4 else { return .zero }
        let x0 = min(box[0], box[2]) * pageSize.width
        let y0 = min(box[1], box[3]) * pageSize.height
        let x1 = max(box[0], box[2]) * pageSize.width
        let y1 = max(box[1], box[3]) * pageSize.height
        return CGRect(x: x0, y: y0, width: max(2, x1 - x0), height: max(2, y1 - y0))
    }

    /// Convert a CGRect in a top-left-origin flipped view of `pageSize` back into clamped [left, top, right, bottom] in 0...1.
    public static func normalizedBox(for rect: CGRect, in pageSize: CGSize) -> [Double] {
        guard pageSize.width > 0, pageSize.height > 0 else { return [0.1, 0.1, 0.3, 0.14] }
        let l = max(0.0, min(0.99, Double(rect.minX / pageSize.width)))
        let t = max(0.0, min(0.99, Double(rect.minY / pageSize.height)))
        let r = max(l + 0.01, min(1.0, Double(rect.maxX / pageSize.width)))
        let b = max(t + 0.01, min(1.0, Double(rect.maxY / pageSize.height)))
        return [
            (l * 100000).rounded() / 100000,
            (t * 100000).rounded() / 100000,
            (r * 100000).rounded() / 100000,
            (b * 100000).rounded() / 100000
        ]
    }

    public enum ResizeCorner: String, CaseIterable, Sendable {
        case topLeft
        case topRight
        case bottomLeft
        case bottomRight
    }

    /// Resolve a rubber-band drag into a page-space CGRect.
    /// - During drag (`isFinal == false`): returns the exact raw dragged rectangle with zero forced expansion.
    /// - On release (`isFinal == true`): respects the user's drawn dimensions down to a compact sanity floor,
    ///   and falls back to a default-sized box centered on the click only for a tiny click without dragging (< 8 pt).
    public static func rubberBandRect(
        from p1: CGPoint,
        to p2: CGPoint,
        in pageSize: CGSize,
        tool: CanvasTool,
        zoomScale: CGFloat,
        isFinal: Bool
    ) -> CGRect {
        let z = max(0.25, zoomScale)
        let c1 = CGPoint(
            x: max(0, min(pageSize.width, p1.x)),
            y: max(0, min(pageSize.height, p1.y))
        )
        let c2 = CGPoint(
            x: max(0, min(pageSize.width, p2.x)),
            y: max(0, min(pageSize.height, p2.y))
        )
        let rawMinX = min(c1.x, c2.x)
        let rawMinY = min(c1.y, c2.y)
        let rawW = abs(c2.x - c1.x)
        let rawH = abs(c2.y - c1.y)

        if !isFinal {
            return CGRect(x: rawMinX, y: rawMinY, width: rawW, height: rawH)
        }

        let clickThreshold: CGFloat = 8
        if rawW < clickThreshold && rawH < clickThreshold {
            let defaultW: CGFloat
            let defaultH: CGFloat
            switch tool {
            case .addCheck:
                defaultW = 18 * z
                defaultH = 18 * z
            case .drawSignature:
                defaultW = 160 * z
                defaultH = 44 * z
            default:
                defaultW = 120 * z
                defaultH = 22 * z
            }
            let w = min(pageSize.width, defaultW)
            let h = min(pageSize.height, defaultH)
            let x = max(0, min(pageSize.width - w, c1.x - w * 0.5))
            let y = max(0, min(pageSize.height - h, c1.y - h * 0.5))
            return CGRect(x: x, y: y, width: w, height: h)
        }

        let minW: CGFloat
        let minH: CGFloat
        switch tool {
        case .addCheck:
            minW = 12 * z
            minH = 12 * z
        case .drawSignature:
            minW = 48 * z
            minH = 18 * z
        default:
            minW = 24 * z
            minH = 14 * z
        }

        let w = min(pageSize.width, max(rawW, minW))
        let h = min(pageSize.height, max(rawH, minH))
        let startX = (c2.x < c1.x && rawW < minW) ? (c1.x - w) : rawMinX
        let startY = (c2.y < c1.y && rawH < minH) ? (c1.y - h) : rawMinY
        let clampedX = max(0, min(pageSize.width - w, startX))
        let clampedY = max(0, min(pageSize.height - h, startY))
        return CGRect(x: clampedX, y: clampedY, width: w, height: h)
    }

    public static func movedRect(from base: CGRect, delta: CGSize, in pageSize: CGSize) -> CGRect {
        let w = min(pageSize.width, base.width)
        let h = min(pageSize.height, base.height)
        let x = max(0, min(pageSize.width - w, base.minX + delta.width))
        let y = max(0, min(pageSize.height - h, base.minY + delta.height))
        return CGRect(x: x, y: y, width: w, height: h)
    }

    public static func resizedRect(
        from base: CGRect,
        corner: ResizeCorner,
        delta: CGSize,
        minSize: CGSize,
        in pageSize: CGSize
    ) -> CGRect {
        var minX = base.minX
        var maxX = base.maxX
        var minY = base.minY
        var maxY = base.maxY

        switch corner {
        case .topLeft:
            minX = max(0, min(maxX - minSize.width, base.minX + delta.width))
            minY = max(0, min(maxY - minSize.height, base.minY + delta.height))
        case .topRight:
            maxX = min(pageSize.width, max(minX + minSize.width, base.maxX + delta.width))
            minY = max(0, min(maxY - minSize.height, base.minY + delta.height))
        case .bottomLeft:
            minX = max(0, min(maxX - minSize.width, base.minX + delta.width))
            maxY = min(pageSize.height, max(minY + minSize.height, base.maxY + delta.height))
        case .bottomRight:
            maxX = min(pageSize.width, max(minX + minSize.width, base.maxX + delta.width))
            maxY = min(pageSize.height, max(minY + minSize.height, base.maxY + delta.height))
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
