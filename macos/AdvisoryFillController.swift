import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

public struct AdvisoryFillError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

#if canImport(FoundationModels)
@available(macOS 26.0, *)
@Generable
struct ClinicalAdvisoryBatch {
    @Guide(description: "Concise text values explicitly stated in the clinical note for matching unfilled text fields; omit unknown fields")
    var items: [ClinicalAdvisoryEntry]
}

@available(macOS 26.0, *)
@Generable
struct ClinicalAdvisoryEntry {
    @Guide(description: "Exact fieldName from the supplied unfilled text fields list")
    var fieldName: String
    @Guide(description: "Concise text value directly stated in the note; never guess and leave empty if absent")
    var suggestedText: String
    @Guide(description: "Short supporting phrase from the clinical note")
    var evidence: String
}

@available(macOS 26.0, *)
@Generable
struct SignatureSlotAdvisoryBatch {
    @Guide(description: "Classified signature slots derived strictly from the supplied spatial text context")
    var slots: [SignatureSlotAdvisoryEntry]
}

@available(macOS 26.0, *)
@Generable
struct SignatureSlotAdvisoryEntry {
    @Guide(description: "Exact fieldName from the supplied signature fields list")
    var fieldName: String
    @Guide(description: "Concise human label (<= 60 chars) naming the clause or signer role")
    var label: String
    @Guide(description: "One of: signer_required, signer_choice, other_party")
    var role: String
    @Guide(description: "Shared short slug ONLY for mutually exclusive Grant vs Denied pairs on the same clause; else empty string")
    var exclusiveGroup: String
    @Guide(description: "One of: grant, deny, none")
    var polarity: String
}
#endif

public enum AdvisoryFillController {
    private static let disallowedPlaceholders: Set<String> = [
        "", "n/a", "na", "none", "nil", "null", "unknown",
        "not stated", "not specified", "not applicable", "unspecified", "tbd", "-", "--"
    ]

    public static var isFoundationModelsAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability {
                return true
            }
        }
        #endif
        return false
    }

    /// Strictly restricts advisory extraction to interactive text inputs (never checkboxes, radios, choices, or signatures).
    public static func eligibleTextFields(from unfilledFields: [FormFieldModel]) -> [FormFieldModel] {
        unfilledFields.filter { field in
            field.isInteractiveInput && field.kind == "text"
        }
    }

    /// Sanitizes raw model proposals against eligible text fields, discarding placeholders and unknown field names.
    public static func sanitizeCandidates(
        _ rawItems: [(fieldName: String, suggestedText: String, source: String)],
        eligibleFields: [FormFieldModel]
    ) -> [AdvisoryCandidate] {
        var byName: [String: FormFieldModel] = [:]
        for field in eligibleFields {
            byName[field.name] = field
        }

        var seen = Set<String>()
        var results: [AdvisoryCandidate] = []
        for item in rawItems {
            let key = item.fieldName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let target = byName[key], seen.insert(key).inserted else { continue }

            var text = item.suggestedText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !target.multiline {
                text = text.replacingOccurrences(of: "\r", with: " ")
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let lowered = text.lowercased()
            guard !disallowedPlaceholders.contains(lowered) else { continue }

            if let maxLen = target.maxlen, maxLen > 0, text.count > maxLen {
                text = String(text.prefix(maxLen)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !text.isEmpty else { continue }

            let cleanSource = item.source.trimmingCharacters(in: .whitespacesAndNewlines)
            results.append(
                AdvisoryCandidate(
                    fieldName: target.name,
                    label: target.displayLabel,
                    suggestedText: text,
                    source: cleanSource.isEmpty ? "Apple Intelligence (on-device)" : cleanSource
                )
            )
        }
        return results
    }

    public static func suggestFromClinicalNote(
        noteText: String,
        unfilledFields: [FormFieldModel]
    ) async throws -> [AdvisoryCandidate] {
        let trimmedNote = noteText.trimmingCharacters(in: .whitespacesAndNewlines)
        let eligible = eligibleTextFields(from: unfilledFields)
        guard !trimmedNote.isEmpty, !eligible.isEmpty else {
            return []
        }

        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard case .available = SystemLanguageModel.default.availability else {
                throw AdvisoryFillError("On-device Apple Intelligence is not currently available on this Mac.")
            }

            let fieldLines = eligible.prefix(40).map { field -> String in
                let maxHint = field.maxlen.map { " (max \($0) chars)" } ?? ""
                return "- fieldName: \"\(field.name)\" | label: \"\(field.displayLabel)\"\(maxHint)"
            }.joined(separator: "\n")

            let instructions = """
            You extract concise, factual form text values strictly from a clinician's pasted note.
            Rules:
            1. Only propose values explicitly stated in the note. Never invent, infer, or guess.
            2. Omit any field not directly answered in the note. Never output "N/A", "none", or "unknown".
            3. Use the exact fieldName provided in the field list.
            """

            let prompt = """
            Unfilled text fields:
            \(fieldLines)

            Clinical note:
            \(String(trimmedNote.prefix(8000)))
            """

            let session = LanguageModelSession(instructions: instructions)
            // Note: Explicitly pass sampling: nil so macOS 27 SDK binds to macOS 26.0's
            // init(sampling:temperature:maximumResponseTokens:) instead of 27-only init(samplingMode:...).
            let response = try await session.respond(
                to: prompt,
                generating: ClinicalAdvisoryBatch.self,
                options: GenerationOptions(sampling: nil, temperature: 0.1, maximumResponseTokens: 700)
            )
            let raw = response.content.items.map {
                (fieldName: $0.fieldName, suggestedText: $0.suggestedText, source: $0.evidence)
            }
            return sanitizeCandidates(raw, eligibleFields: eligible)
        }
        #endif

        throw AdvisoryFillError("On-device FoundationModels requires macOS 26 or newer with Apple Intelligence enabled.")
    }

    private static let allowedSignatureRoles: Set<String> = ["signer_required", "signer_choice", "other_party"]
    private static let allowedSignaturePolarities: Set<String> = ["grant", "deny", "none"]

    /// Sanitizes raw signature-slot classifications against actual signature fields.
    /// Deterministic exclusive groups and explicit other-party roles from spatial parsing are preserved
    /// so an on-device model never weakens a verified staff/witness or Grant/Deny boundary.
    public static func sanitizeSignatureSlots(
        _ rawItems: [SignatureSlotSuggestion],
        signatureFields: [FormFieldModel]
    ) -> [SignatureSlotSuggestion] {
        var byName: [String: FormFieldModel] = [:]
        for field in signatureFields where field.kind == "signature" {
            byName[field.name] = field
        }
        var seen = Set<String>()
        var out: [SignatureSlotSuggestion] = []
        for item in rawItems {
            let key = item.fieldName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let target = byName[key], seen.insert(key).inserted else { continue }

            let cleanLabel = item.label
                .replacingOccurrences(of: "\r", with: " ")
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let finalLabel = (!cleanLabel.isEmpty && !disallowedPlaceholders.contains(cleanLabel.lowercased()))
                ? String(cleanLabel.prefix(90))
                : target.displayLabel

            let rawRole = item.role.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let proposedRole = allowedSignatureRoles.contains(rawRole) ? rawRole : (target.sig_role ?? "signer_required")
            let rawPol = item.polarity.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let proposedPol = allowedSignaturePolarities.contains(rawPol) ? rawPol : (target.sig_polarity ?? "none")
            let rawGrp = (item.exclusiveGroup ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

            let finalRole: String
            let finalGroup: String?
            let finalPolarity: String
            if let detGroup = target.exclusive_group, !detGroup.isEmpty {
                finalRole = "signer_choice"
                finalGroup = detGroup
                finalPolarity = target.sig_polarity ?? proposedPol
            } else if target.sig_role == "other_party" {
                finalRole = "other_party"
                finalGroup = nil
                finalPolarity = "none"
            } else {
                finalRole = proposedRole
                finalGroup = (proposedRole == "signer_choice" && !rawGrp.isEmpty) ? String(rawGrp.prefix(40)) : nil
                finalPolarity = (proposedRole == "signer_choice") ? proposedPol : "none"
            }

            out.append(SignatureSlotSuggestion(
                fieldName: target.name,
                label: finalLabel,
                role: finalRole,
                exclusiveGroup: finalGroup,
                polarity: finalPolarity
            ))
        }
        return out
    }

    /// Refines signature-slot labels and roles using macOS 26+ on-device Apple FoundationModels
    /// grounded strictly on spatial text extracted around each widget. Never auto-selects consent.
    public static func classifySignatureSlots(
        formTitle: String,
        signatureFields: [FormFieldModel]
    ) async -> [SignatureSlotSuggestion] {
        let candidates = signatureFields.filter { field in
            field.kind == "signature" && field.signature == nil && !field.locked
        }
        guard candidates.count >= 2 else { return [] }

        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            guard case .available = SystemLanguageModel.default.availability else {
                return []
            }
            let lines = candidates.prefix(16).map { field -> String in
                let ctx = field.sig_context ?? field.displayLabel
                let detRole = field.sig_role ?? "unknown"
                let detGrp = field.exclusive_group ?? ""
                return "- fieldName: \"\(field.name)\" | context: \"\(ctx)\" | hint_role: \"\(detRole)\" | hint_group: \"\(detGrp)\""
            }.joined(separator: "\n")

            let instructions = """
            Classify each unsigned PDF signature field using ONLY the provided spatial text context.
            Never invent words or clauses not present in the context.
            The user is the primary applicant/sponsor/signer (NOT a staff representative, clerk, witness, or reviewer).
            - label: concise readable label (<= 60 chars) describing what the line signs (e.g. "Media Release — Grant").
            - role: "other_party" for staff/witness/representative/clerk/reviewer lines; "signer_choice" ONLY for mutually exclusive Grant vs Denied pairs on the same clause; "signer_required" for all other primary signer lines.
            - exclusiveGroup: shared short slug for a Grant/Denied pair, else empty string.
            - polarity: "grant", "deny", or "none".
            """
            let prompt = "Form: \(formTitle)\nSignature fields:\n\(lines)"
            do {
                let session = LanguageModelSession(instructions: instructions)
                let options = GenerationOptions(sampling: nil, temperature: 0.1, maximumResponseTokens: 700)
                let response = try await session.respond(
                    to: prompt,
                    generating: SignatureSlotAdvisoryBatch.self,
                    options: options
                )
                let raw = response.content.slots.map {
                    SignatureSlotSuggestion(
                        fieldName: $0.fieldName,
                        label: $0.label,
                        role: $0.role,
                        exclusiveGroup: $0.exclusiveGroup.isEmpty ? nil : $0.exclusiveGroup,
                        polarity: $0.polarity
                    )
                }
                return sanitizeSignatureSlots(raw, signatureFields: candidates)
            } catch {
                return []
            }
        }
        #endif
        return []
    }
}
