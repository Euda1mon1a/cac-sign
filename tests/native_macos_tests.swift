import AppKit
import Foundation
import UniformTypeIdentifiers

// Deterministic native test suite for Worker B modules:
// Models, FileIntake, PatientClipboard, TokenMonitor, AdvisoryFillController, DesktopBridge, ServicesProvider, MakeIcon.

private func check(_ condition: @autoclosure () -> Bool, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
    if !condition() {
        fputs("FAIL [\(file):\(line)]: \(message)\n", stderr)
        exit(1)
    }
}

private func makeField(
    name: String,
    label: String? = nil,
    kind: String = "text",
    value: FormValue = .text(""),
    readonly: Bool = false,
    locked: Bool = false,
    multiline: Bool = false,
    maxlen: Int? = nil,
    editable: Bool = true
) -> FormFieldModel {
    FormFieldModel(
        name: name,
        label: label,
        kind: kind,
        value: value,
        widgets: [WidgetPlacement(page: 0, box: [0.1, 0.1, 0.4, 0.14])],
        readonly: readonly,
        locked: locked,
        required: false,
        multiline: multiline,
        maxlen: maxlen,
        editable: editable
    )
}

// MARK: - Synthetic DER X.509 Certificate Builder for TokenMonitor Tests

private enum SyntheticDER {
    static func tlv(_ tag: UInt8, _ bytes: [UInt8]) -> [UInt8] {
        var out: [UInt8] = [tag]
        let len = bytes.count
        if len < 0x80 {
            out.append(UInt8(len))
        } else if len <= 0xFF {
            out.append(0x81)
            out.append(UInt8(len))
        } else {
            out.append(0x82)
            out.append(UInt8((len >> 8) & 0xFF))
            out.append(UInt8(len & 0xFF))
        }
        out.append(contentsOf: bytes)
        return out
    }

    static func nameSequence(cn: String) -> [UInt8] {
        let oid = tlv(0x06, [0x55, 0x04, 0x03]) // 2.5.4.3 CommonName
        let val = tlv(0x0C, Array(cn.utf8))     // UTF8String
        let atv = tlv(0x30, oid + val)
        let rdn = tlv(0x31, atv)
        return tlv(0x30, rdn)
    }

    static func generalizedTime(_ date: Date) -> [UInt8] {
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyyyMMddHHmmss'Z'"
        return tlv(0x18, Array(fmt.string(from: date).utf8))
    }

    static func buildCertificate(
        serial: UInt8,
        subjectCN: String,
        issuerCN: String,
        notBefore: Date,
        notAfter: Date,
        keyUsageByte0: UInt8
    ) -> Data {
        let version = tlv(0xA0, tlv(0x02, [0x02])) // v3
        let serialTLV = tlv(0x02, [serial])
        let sigAlg = tlv(0x30, tlv(0x06, [0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B])) // sha256WithRSAEncryption
        let issuer = nameSequence(cn: issuerCN)
        let validity = tlv(0x30, generalizedTime(notBefore) + generalizedTime(notAfter))
        let subject = nameSequence(cn: subjectCN)
        let spki = tlv(0x30, sigAlg + tlv(0x03, [0x00, 0x01, 0x02, 0x03, 0x04]))

        // KeyUsage extension (2.5.29.15)
        let kuOID = tlv(0x06, [0x55, 0x1D, 0x0F])
        let critical = tlv(0x01, [0xFF])
        let kuBits = tlv(0x03, [0x01, keyUsageByte0])
        let kuOctet = tlv(0x04, kuBits)
        let kuExt = tlv(0x30, kuOID + critical + kuOctet)
        let exts = tlv(0xA3, tlv(0x30, kuExt))

        let tbs = tlv(0x30, version + serialTLV + sigAlg + issuer + validity + subject + spki + exts)
        let sigVal = tlv(0x03, [0x00, 0xAA, 0xBB, 0xCC, 0xDD])
        return Data(tlv(0x30, tbs + sigAlg + sigVal))
    }
}

// MARK: - Test Suites

private func testFileIntake() async throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("cacsign-intake-test-" + UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    let sub = root.appendingPathComponent("Packet Forms/Sub")
    try fm.createDirectory(at: sub, withIntermediateDirectories: true)

    let pdfA = root.appendingPathComponent("alpha.pdf")
    let docxB = sub.appendingPathComponent("bravo.DOCX")
    let ignoredTxt = sub.appendingPathComponent("notes.txt")
    try "%PDF-1.4\n".write(to: pdfA, atomically: true, encoding: .utf8)
    try "PK\u{03}\u{04}".write(to: docxB, atomically: true, encoding: .utf8)
    try "ignore me".write(to: ignoredTxt, atomically: true, encoding: .utf8)

    let collected = try FileIntake.collectSupportedFiles(from: [root, pdfA])
    check(collected.count == 2, "Expected 2 deduplicated supported documents, got \(collected.count)")
    check(collected.map { $0.lastPathComponent } == ["alpha.pdf", "bravo.DOCX"], "Unexpected order: \(collected)")

    var rejectedUnsupported = false
    do {
        _ = try FileIntake.collectSupportedFiles(from: [ignoredTxt])
    } catch is FileIntake.IntakeError {
        rejectedUnsupported = true
    }
    check(rejectedUnsupported, "Direct unsupported .txt file must throw IntakeError")

    var rejectedRemote = false
    do {
        _ = try FileIntake.collectSupportedFiles(from: [URL(string: "https://example.invalid/form.pdf")!])
    } catch is FileIntake.IntakeError {
        rejectedRemote = true
    }
    check(rejectedRemote, "Remote URL must throw IntakeError")

    // Verify Finder file-url Data/file-reference URL decoding via FileIntake.fileURL(from:)
    let dataPayload = pdfA.absoluteString.data(using: .utf8)!
    let decodedFromData = FileIntake.fileURL(from: dataPayload)
    check(decodedFromData?.standardizedFileURL.path == pdfA.standardizedFileURL.path, "Expected Data file URL to decode to alpha.pdf")
    let dataWithNewline = (pdfA.absoluteString + "\n").data(using: .utf8)!
    let decodedWithNewline = FileIntake.fileURL(from: dataWithNewline)
    check(decodedWithNewline?.standardizedFileURL.path == pdfA.standardizedFileURL.path, "Expected whitespace-padded Data file URL to decode")
    if let fileRefURL = (pdfA as NSURL).fileReferenceURL() {
        let decodedRef = FileIntake.fileURL(from: fileRefURL)
        check(decodedRef?.standardizedFileURL.path == pdfA.standardizedFileURL.path, "Expected file reference URL to resolve to POSIX path")
    }
    let dropProvider = NSItemProvider()
    dropProvider.registerDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier, visibility: .all) { completion in
        completion(dataPayload, nil)
        return nil
    }
    let resolvedDrops = await FileIntake.resolveDroppedURLs(from: [dropProvider])
    check(resolvedDrops.map { $0.standardizedFileURL.path } == [pdfA.standardizedFileURL.path], "Expected resolveDroppedURLs to decode public.file-url Data provider")
}

private func testPatientClipboardAndSuggestions() {
    // 1. Multi-line GENERAL INFORMATION block
    let block = """
    GENERAL INFORMATION
    Full Name:
    Sample, Jordan K
    Date of Birth:
    04/09/1991
    Age:
    35 yrs
    Sex:
    F
    MRN:
    SYN-90421
    DoD ID:
    1000000042
    SSN:
    900-00-4321
    Home Address:
    100 Maple Street
    Apt: 4B
    Springfield, IL 62704-1234
    Home Phone:
    (555) 555-0144
    Email:
    jordan.sample@example.invalid
    Sponsor Name:
    Taylor R. Sample
    Sponsor Rank:
    CPT / O-3
    Relationship:
    Spouse
    """

    guard let pt = PatientClipboard.parse(block) else {
        check(false, "Failed to parse multi-line GENERAL INFORMATION block")
        return
    }
    check(pt.fields["last_name"] == "Sample", "last_name mismatch: \(String(describing: pt.fields["last_name"]))")
    check(pt.fields["first_name"] == "Jordan", "first_name mismatch: \(String(describing: pt.fields["first_name"]))")
    check(pt.fields["middle_name"] == "K", "middle_name mismatch")
    check(pt.fields["middle_initial"] == "K", "middle_initial mismatch")
    check(pt.fields["full_name"] == "Jordan K Sample", "full_name mismatch: \(String(describing: pt.fields["full_name"]))")
    check(pt.fields["full_name_comma"] == "Sample, Jordan K", "full_name_comma mismatch")
    check(pt.fields["dob"] == "04/09/1991", "dob mismatch")
    check(pt.fields["dob_yyyymmdd"] == "19910409", "dob_yyyymmdd mismatch")
    check(pt.fields["age"] == "35", "age mismatch")
    check(pt.fields["sex"] == "F", "sex mismatch")
    check(pt.fields["mrn"] == "SYN-90421", "mrn mismatch")
    check(pt.fields["dod_id"] == "1000000042", "dod_id mismatch")
    check(pt.fields["ssn_last4"] == "4321", "ssn_last4 must store only last 4 digits")
    check(pt.fields["ssn"] == nil, "Full SSN must never be stored in PatientContext")
    check(pt.fields["street"] == "100 Maple Street, Apt: 4B", "Apt: 4B must stay attached to street: \(String(describing: pt.fields["street"]))")
    check(pt.fields["city"] == "Springfield" && pt.fields["state"] == "IL" && pt.fields["zip"] == "62704-1234", "CSZ mismatch")
    check(pt.fields["phone"] == "555-555-0144", "phone formatting mismatch: \(String(describing: pt.fields["phone"]))")
    check(pt.fields["email"] == "jordan.sample@example.invalid", "email mismatch")
    check(pt.fields["sponsor_name"] == "Taylor R. Sample", "sponsor_name mismatch")
    check(pt.fields["sponsor_rank"] == "CPT / O-3", "sponsor_rank mismatch")
    check(pt.fields["relationship"] == "Spouse", "relationship mismatch")

    // 2. Inline clinical header banner
    let inlineHeader = "Patient: Rivera, Alex M | DOB: 1988-11-03 | Sex: M | MRN: MRN771 | DoD ID: 1000000099 | Phone: 1-555-555-0188"
    let pt2 = PatientClipboard.parse(inlineHeader)
    check(pt2?.fields["last_name"] == "Rivera", "Inline last_name mismatch")
    check(pt2?.fields["middle_initial"] == "M", "Inline middle_initial mismatch")
    check(pt2?.fields["dob"] == "11/03/1988", "Inline ISO DOB normalization mismatch")
    check(pt2?.fields["phone"] == "555-555-0188", "Inline 11-digit phone normalization mismatch")

    // 3. Party classification & strict party isolation
    let ptNameField = makeField(name: "PtName", label: "Patient Name (Last, First)")
    let ptDobCompact = makeField(name: "PtDOB", label: "Date of Birth (YYYYMMDD)")
    let ptCheckbox = makeField(name: "ConsentBox", label: "Patient Name Consent", kind: "checkbox", value: .bool(false))
    let signerNameField = makeField(name: "ProvName", label: "Physician Printed Name")
    let signerPhoneField = makeField(name: "ProvPhone", label: "Provider Duty Phone")
    let signerNPIField = makeField(name: "ProvNPI", label: "Provider NPI")
    let signerUnitField = makeField(name: "ProvUnit", label: "Command / Organization")
    let sponsorNameField = makeField(name: "SponName", label: "Sponsor's Name")
    let sponsorRankField = makeField(name: "SponRank", label: "Sponsor Rank")
    let sponsorPhoneField = makeField(name: "SponPhone", label: "Sponsor Phone")
    let guardianField = makeField(name: "GuardName", label: "Parent/Guardian — Name")

    check(PatientClipboard.classifyParty(for: ptNameField) == .patient, "Expected .patient")
    check(PatientClipboard.classifyParty(for: signerNameField) == .signer, "Expected .signer")
    check(PatientClipboard.classifyParty(for: sponsorNameField) == .sponsor, "Expected .sponsor")
    check(PatientClipboard.classifyParty(for: guardianField) == .other, "Expected .other")

    let persona: [String: String] = [
        "full_name": "CASEY P. CLINICIAN, MD",
        "title": "Staff Physician",
        "duty_phone": "555-555-0100",
        "npi": "1234567890",
        "clinic": "Synthetic Family Medicine Clinic",
        "unit": "Synthetic Medical Center"
    ]
    let ac: [AutocompleteItem] = [
        AutocompleteItem(key: "today", value: "25 NOV 2026"),
        AutocompleteItem(key: "today_us", value: "11/25/2026")
    ]

    check(PatientClipboard.fieldSuggestions(for: ptNameField, personaFields: persona, autocomplete: ac, patient: pt).first == "Sample, Jordan K", "Comma patient name suggestion mismatch")
    check(PatientClipboard.fieldSuggestions(for: ptDobCompact, personaFields: persona, autocomplete: ac, patient: pt).first == "19910409", "Compact DOB suggestion mismatch")
    check(PatientClipboard.fieldSuggestions(for: ptCheckbox, personaFields: persona, autocomplete: ac, patient: pt).isEmpty, "Checkboxes must NEVER receive suggestions")
    check(PatientClipboard.fieldSuggestions(for: ptNameField, personaFields: persona, autocomplete: ac, patient: nil).isEmpty, "Patient field must NEVER receive signer persona when patient is nil")
    check(PatientClipboard.fieldSuggestions(for: signerNameField, personaFields: persona, autocomplete: ac, patient: pt) == ["CASEY P. CLINICIAN, MD"], "Signer name suggestion mismatch")
    check(PatientClipboard.fieldSuggestions(for: signerPhoneField, personaFields: persona, autocomplete: ac, patient: pt) == ["555-555-0100"], "Signer phone must not leak patient phone")
    check(PatientClipboard.fieldSuggestions(for: sponsorNameField, personaFields: persona, autocomplete: ac, patient: pt).isEmpty, "Sponsor name must NOT be populated from patient clipboard")
    check(PatientClipboard.fieldSuggestions(for: sponsorRankField, personaFields: persona, autocomplete: ac, patient: pt).isEmpty, "Sponsor rank must NOT leak patient clipboard or signer title/rank")
    check(PatientClipboard.fieldSuggestions(for: sponsorPhoneField, personaFields: persona, autocomplete: ac, patient: pt).isEmpty, "Sponsor phone must not leak patient or signer phone")
    check(PatientClipboard.fieldSuggestions(for: guardianField, personaFields: persona, autocomplete: ac, patient: pt).isEmpty, "Third-party guardian field must stay empty")

    // 4. Signer autosave extraction (strictly signer party, 10-digit NPI validation)
    let badNPIField = makeField(name: "BadNPI", label: "Provider NPI")
    let updates = PatientClipboard.extractSaveableSignerUpdates(
        fields: [ptNameField, signerNameField, signerNPIField, signerUnitField, sponsorNameField],
        values: [
            "PtName": .text("Sample, Jordan K"),
            "ProvName": .text("CASEY P. CLINICIAN, MD"),
            "ProvNPI": .text("1234567890"),
            "ProvUnit": .text("Synthetic Medical Readiness Command"),
            "SponName": .text("Taylor R. Sample")
        ]
    )
    check(updates["full_name"] == "CASEY P. CLINICIAN, MD", "Autosave full_name missing")
    check(updates["npi"] == "1234567890", "Autosave 10-digit NPI missing")
    check(updates["unit"] == "Synthetic Medical Readiness Command", "Autosave unit missing: \(updates)")
    check(updates.count == 3, "Patient/sponsor fields must never autosave: \(updates)")

    let invalidNPIUpdates = PatientClipboard.extractSaveableSignerUpdates(
        fields: [badNPIField],
        values: ["BadNPI": .text("12345")]
    )
    check(invalidNPIUpdates.isEmpty, "Non-10-digit NPI must be rejected by autosave")

    // Bare "Phone" / "Email" fields must never autosave patient clipboard values or patientApplied fields
    let barePhone = makeField(name: "Phone", label: "Phone")
    let bareEmail = makeField(name: "Email", label: "Email")
    let blockedPtAutosave = PatientClipboard.extractSaveableSignerUpdates(
        fields: [barePhone, bareEmail],
        values: [
            "Phone": .text("555-555-0144"),
            "Email": .text("other@example.invalid")
        ],
        patientApplied: ["Email": .text("other@example.invalid")],
        patient: pt
    )
    check(blockedPtAutosave.isEmpty, "Patient phone/email must NEVER autosave into signer personas: \(blockedPtAutosave)")
}

@MainActor
private func testTokenMonitorAndCertRanking() {
    let now = Date(timeIntervalSince1970: 1_795_000_000)
    let before = now.addingTimeInterval(-86_400 * 30)
    let afterValid = now.addingTimeInterval(86_400 * 180)
    let afterSoon = now.addingTimeInterval(86_400 * 12 + 3600)

    // KeyUsage byte0 bits (RFC 5280): 0x80 = digitalSignature, 0x40 = nonRepudiation, 0x20 = keyEncipherment
    let pivAuthDER = SyntheticDER.buildCertificate(
        serial: 0x01,
        subjectCN: "DOE.CASEY.SYNTHETIC.1000000001",
        issuerCN: "DOD ID CA-73",
        notBefore: before,
        notAfter: afterValid,
        keyUsageByte0: 0x80 // Digital Signature only
    )
    let emailEncDER = SyntheticDER.buildCertificate(
        serial: 0x02,
        subjectCN: "DOE.CASEY.SYNTHETIC.1000000001",
        issuerCN: "DOD EMAIL CA-73",
        notBefore: before,
        notAfter: afterValid,
        keyUsageByte0: 0x20 // Key Encipherment only
    )
    let nonRepudDER = SyntheticDER.buildCertificate(
        serial: 0x03,
        subjectCN: "DOE.CASEY.SIGNING.1000000001",
        issuerCN: "DOD EMAIL CA-73",
        notBefore: before,
        notAfter: afterValid,
        keyUsageByte0: 0x40 // Non-Repudiation
    )

    let records = [
        TokenMonitor.RawCertificateRecord(der: pivAuthDER, label: "PIV Auth"),
        TokenMonitor.RawCertificateRecord(der: emailEncDER, label: "Key Management"),
        TokenMonitor.RawCertificateRecord(der: nonRepudDER, label: "Certificate For Digital Signature")
    ]

    let readyState = TokenMonitor.evaluateStatus(
        records: records,
        dodRootsTrusted: true,
        foundationModelsAvailable: false,
        now: now
    )
    check(readyState.readiness == .ready, "Expected .ready, got \(readyState.readiness)")
    check(readyState.preferredCert?.commonName == "DOE.CASEY.SIGNING.1000000001", "Non-Repudiation cert must rank ahead of Digital Signature")
    check(readyState.preferredCert?.keyUsage.contains("Non-Repudiation") == true, "Expected Non-Repudiation keyUsage")
    check(readyState.certificates.count == 3, "Expected all 3 certs listed")

    let untrustedState = TokenMonitor.evaluateStatus(
        records: records,
        dodRootsTrusted: false,
        foundationModelsAvailable: false,
        now: now
    )
    check(untrustedState.readiness == .untrustedRoots, "Expected .untrustedRoots when DoD Root CA missing")

    let soonDER = SyntheticDER.buildCertificate(
        serial: 0x04,
        subjectCN: "DOE.CASEY.EXPIRING.1000000001",
        issuerCN: "DOD EMAIL CA-73",
        notBefore: before,
        notAfter: afterSoon,
        keyUsageByte0: 0xC0 // Digital Signature + Non-Repudiation
    )
    let soonState = TokenMonitor.evaluateStatus(
        records: [TokenMonitor.RawCertificateRecord(der: soonDER)],
        dodRootsTrusted: true,
        foundationModelsAvailable: true,
        now: now
    )
    check(soonState.readiness == .expiringSoon(days: 12), "Expected .expiringSoon(days: 12), got \(soonState.readiness)")
    check(soonState.foundationModelsAvailable == true, "foundationModelsAvailable flag must propagate")

    let emptyState = TokenMonitor.evaluateStatus(records: [], dodRootsTrusted: true, foundationModelsAvailable: false, now: now)
    check(emptyState.readiness == .noCard, "Empty token list must report .noCard")

    // Live smoke check on TokenMonitor singleton (must not crash whether a card is inserted or not).
    TokenMonitor.shared.refreshNow()
    _ = TokenMonitor.shared.status
}

private func testAdvisoryFillController() async throws {
    let textField = makeField(name: "Diagnosis", label: "Primary Diagnosis", kind: "text", maxlen: 24)
    let checkField = makeField(name: "Consent", label: "Patient Consent", kind: "checkbox", value: .bool(false))
    let sigField = makeField(name: "ProviderSig", label: "Provider Signature", kind: "signature")
    let readonlyField = makeField(name: "LockedID", label: "Form ID", kind: "text", readonly: true)

    let eligible = AdvisoryFillController.eligibleTextFields(from: [textField, checkField, sigField, readonlyField])
    check(eligible.map(\.name) == ["Diagnosis"], "AdvisoryFillController must ONLY accept interactive text fields")

    let sanitized = AdvisoryFillController.sanitizeCandidates(
        [
            (fieldName: "Diagnosis", suggestedText: "Acute ankle sprain, right lateral ligament", source: "Assessment: Acute ankle sprain"),
            (fieldName: "Consent", suggestedText: "yes", source: "never allowed"),
            (fieldName: "Hallucinated", suggestedText: "foo", source: "bar")
        ],
        eligibleFields: eligible
    )
    check(sanitized.count == 1, "Only valid eligible text field should survive sanitization")
    check(sanitized[0].suggestedText == "Acute ankle sprain, right lateral ligament", "a long suggestion must not be cut")
    check(textField.overLimitNote(for: .text(sanitized[0].suggestedText)) == "42 characters, but this box holds 24. Shorten it.",
          "a suggestion longer than its box must be flagged")
    check(textField.overLimitNote(for: .text(String(repeating: "x", count: 24))) == nil, "an answer that just fits is fine")
    let five = makeField(name: "Five", label: "Five", kind: "text", maxlen: 5)
    check(five.overLimitNote(for: .text("ab\r\ncd")) != nil && five.overLimitNote(for: .text("ab\ncd")) == nil,
          "line breaks count as they are stored, like the worker")
    check(makeField(name: "Free", label: "Free", kind: "text").overLimitNote(for: .text("any length")) == nil, "no limit, no note")

    let placeholdersFiltered = AdvisoryFillController.sanitizeCandidates(
        [
            (fieldName: "Diagnosis", suggestedText: "N/A", source: ""),
            (fieldName: "Diagnosis", suggestedText: "none", source: "")
        ],
        eligibleFields: eligible
    )
    check(placeholdersFiltered.isEmpty, "N/A and none placeholders must be filtered out")

    let emptyNoteRes = try await AdvisoryFillController.suggestFromClinicalNote(noteText: "   ", unfilledFields: [textField])
    check(emptyNoteRes.isEmpty, "Blank clinical note must short-circuit to empty candidates")
    _ = AdvisoryFillController.isFoundationModelsAvailable
}

@MainActor
private func testServicesProvider() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("cacsign-services-test-" + UUID().uuidString)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }

    let pdf = dir.appendingPathComponent("referral.pdf")
    try "%PDF-1.4\n".write(to: pdf, atomically: true, encoding: .utf8)

    let pboard = NSPasteboard.withUniqueName()
    pboard.clearContents()
    _ = pboard.writeObjects([pdf as NSURL])

    let provider = ServicesProvider()
    var reviewed: [URL] = []
    var quickSigned: [URL] = []
    provider.onReviewFiles = { reviewed = $0 }
    provider.onQuickSignFiles = { quickSigned = $0 }

    var serviceErr: NSString? = nil
    provider.reviewWithCACSign(pboard, userData: nil, error: &serviceErr)
    check(serviceErr == nil, "Unexpected service error: \(String(describing: serviceErr))")
    check(reviewed.map(\.lastPathComponent) == ["referral.pdf"], "onReviewFiles did not receive referral.pdf")

    provider.quickSignWithCAC(pboard, userData: nil, error: &serviceErr)
    check(serviceErr == nil, "Unexpected quickSign error")
    check(quickSigned.map(\.lastPathComponent) == ["referral.pdf"], "onQuickSignFiles did not receive referral.pdf")

    let emptyBoard = NSPasteboard.withUniqueName()
    emptyBoard.clearContents()
    var emptyErr: NSString? = nil
    provider.reviewWithCACSign(emptyBoard, userData: nil, error: &emptyErr)
    check(emptyErr != nil, "Empty service pasteboard should populate NSServices error message")
}

private func testDesktopBridge() async throws {
    let fm = FileManager.default
    let workDir = fm.temporaryDirectory.appendingPathComponent("cacsign-bridge-test-" + UUID().uuidString)
    try fm.createDirectory(at: workDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: workDir) }

    let supportDir = workDir.appendingPathComponent("app_support")
    try fm.createDirectory(at: supportDir, withIntermediateDirectories: true)

    let mockScript = workDir.appendingPathComponent("mock_cac_sign_desktop.py")
    let pythonSource = #"""
import json, os, sys, tempfile

assert "--serve" in sys.argv, "Expected --serve flag"
for forbidden in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "SSL_CERT_FILE"):
    assert forbidden not in os.environ, f"Forbidden env leaked: {forbidden}"

stage_dir = tempfile.mkdtemp(prefix="cac-sign-mock-stage-")
jobs = {}

while True:
    raw = sys.stdin.readline()
    if not raw:
        break
    raw = raw.strip()
    if not raw:
        continue
    req = json.loads(raw)
    rid = req.get("id")
    op = req.get("op")
    if op == "inspect":
        data = {"documents": [{
            "source_path": req["paths"][0],
            "pdf_path": req["paths"][0],
            "file": os.path.basename(req["paths"][0]),
            "conversion_note": None,
            "sha256": "deadbeef",
            "pages": [{"w": 612.0, "h": 792.0}],
            "profile": None,
            "reason": "Supervisor approval",
            "next_step": None,
            "fields": [],
            "sign_target": "Signature1",
            "suggested_signature": None,
            "blocked": None,
            "notes": [f"pid={os.getpid()}"],
            "warnings": [],
            "profile_fields": None,
            "autocomplete": [],
            "signed_before": []
        }]}
    elif op == "fill_copy":
        data = {"saved": True, "output": req["pdf_path"] + ".filled.pdf", "name": "filled.pdf", "text": "Saved"}
    elif op == "prepare":
        jid = "job1234567890abcd"
        jobs[jid] = os.path.join(stage_dir, "staged.pdf")
        data = {
            "ready": True, "job_id": jid, "stage_path": jobs[jid], "pages": 1,
            "where": {"page": 0, "box": [0.1, 0.8, 0.4, 0.86]},
            "changes": [], "warnings": [], "signed_before": [], "needs_ack": False, "text": None
        }
    elif op == "commit":
        jid = req["job_id"]
        assert jid in jobs, "commit did not share persistent worker jobs dict"
        data = {
            "signed": True, "cancelled": False, "card_error": False, "needs_ack": False,
            "text": "DONE", "output": "/tmp/out_signed.pdf", "name": "out_signed.pdf",
            "sha256": "cafe1234", "signatures": [], "next_step": None
        }
    elif op == "discard":
        jobs.clear()
        data = {"discarded": True}
    elif op == "sign_quick":
        data = {"items": [{"path": req["paths"][0], "file": "a.pdf", "can_sign": True, "summary": "Ready", "warnings": [], "signed": not req["dry_run"], "output": None, "error": None}], "stopped_early": False}
    elif op == "verify":
        data = {"file": os.path.basename(req["path"]), "reader_problems": [], "warnings": [], "signatures": []}
    elif op in ("personas_get", "personas_save", "identity_autosave"):
        data = {"active_id": req.get("active_id", "default"), "personas": [{"id": "default", "name": "Primary", "fields": req.get("updates", {"npi": "1234567890"})}], "autocomplete": []}
    elif op in ("profiles_list", "profile_save", "profile_delete"):
        data = {"profiles": [{"id": "p1", "description": "Demo", "source": "user", "match_fields": ["F1"], "require_signed": [], "sign_field": "Sig", "reason": nil if False else None, "fill": {}, "next_step": None}]}
    elif op == "ledger_list":
        data = {"entries": []}
    elif op == "render_page":
        data = {"png_base64": "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+X2ZkAAAAASUVORK5CYII="}
    elif op == "diagnostics":
        data = {
            "python_version": "3.12", "pyhanko_version": "0.25", "pikepdf_version": "9.0",
            "libreoffice_path": None, "opensc_path": None, "dod_roots_trusted": True,
            "dod_ca_count": 4,
            "app_support_path": os.environ.get("CAC_SIGN_APP_SUPPORT", "")
        }
    else:
        sys.stdout.write(json.dumps({"id": rid, "ok": False, "error": f"Unknown op: {op}"}) + "\n")
        sys.stdout.flush()
        continue
    sys.stdout.write(json.dumps({"id": rid, "ok": True, "data": data}) + "\n")
    sys.stdout.flush()
"""#
    try pythonSource.write(to: mockScript, atomically: true, encoding: .utf8)

    // Inject proxy vars into parent env to prove DesktopBridge strips them completely.
    setenv("HTTP_PROXY", "http://127.0.0.1:8899", 1)
    setenv("HTTPS_PROXY", "http://127.0.0.1:8899", 1)
    setenv("ALL_PROXY", "socks5://127.0.0.1:8899", 1)
    setenv("SSL_CERT_FILE", "/tmp/fake-proxy-ca.pem", 1)

    let venvPy = fm.homeDirectoryForCurrentUser.appendingPathComponent("workspace/cac-sign/.venv/bin/python").path
    let pyBin = fm.isExecutableFile(atPath: venvPy) ? venvPy
        : (fm.isExecutableFile(atPath: "/opt/homebrew/bin/python3") ? "/opt/homebrew/bin/python3" : "/usr/bin/python3")
    let bridge = DesktopBridge(pythonPath: pyBin, scriptPath: mockScript.path, appSupportPath: supportDir.path)

    // Concurrent calls to verify actor reentrancy + serial ioQueue safety.
    async let diagTask = bridge.diagnostics()
    async let inspectTask = bridge.inspect(paths: ["/tmp/synthetic.pdf"])
    let (diag, docs) = try await (diagTask, inspectTask)
    check(diag.app_support_path == supportDir.path, "CAC_SIGN_APP_SUPPORT must be forwarded cleanly")
    check(docs.count == 1 && docs[0].sign_target == "Signature1", "inspect response mismatch")
    let firstPIDNote = docs[0].notes.first ?? ""

    // Verify persistent session shares job_id across prepare -> commit.
    let prep = try await bridge.prepare(
        pdfPath: "/tmp/synthetic.pdf",
        values: ["FieldA": .text("Val"), "CheckB": .bool(true)],
        additions: [FieldAddition(name: "AddedText1", kind: "text", label: "Label", page: 0, box: [0.1, 0.2, 0.3, 0.24])],
        mode: "field",
        field: "Signature1",
        page: nil,
        box: nil,
        opensc: false
    )
    check(prep.ready && prep.job_id == "job1234567890abcd", "prepare failed")
    let commitRes = try await bridge.commit(jobID: prep.job_id!, ack: true, reason: "Test", opensc: false, pin: nil)
    check(commitRes.signed && commitRes.sha256 == "cafe1234", "commit failed over persistent stage_dir")

    let docs2 = try await bridge.inspect(paths: ["/tmp/synthetic.pdf"])
    check(docs2[0].notes.first == firstPIDNote, "Worker PID changed mid-session; expected persistent subprocess")

    // Remaining RPC endpoints + respawn after shutdown.
    _ = try await bridge.fillCopy(pdfPath: "/tmp/synthetic.pdf", values: [:], additions: [])
    _ = try await bridge.signQuick(paths: ["/tmp/synthetic.pdf"], dryRun: true, opensc: false, pin: nil)
    _ = try await bridge.verify(path: "/tmp/out_signed.pdf")
    _ = try await bridge.getPersonas()
    _ = try await bridge.savePersonas(activeID: "default", personas: [SignerPersona(id: "default", name: "Primary", fields: [:])])
    let updatedPersonas = try await bridge.autosaveIdentity(updates: ["npi": "1234567890"])
    check(updatedPersonas.activePersona?.fields["npi"] == "1234567890", "autosaveIdentity mismatch")
    let profiles = try await bridge.listProfiles()
    check(profiles.count == 1, "listProfiles mismatch")
    _ = try await bridge.saveProfile(profiles[0])
    _ = try await bridge.deleteProfile(id: "p1")
    _ = try await bridge.listLedger(limit: 25)
    let renderedPNG = try await bridge.renderPagePNG(pdfPath: "/tmp/synthetic.pdf", page: 0, scale: 2.0)
    check(renderedPNG.count > 16, "renderPagePNG must decode base64 PNG bytes")
    await bridge.discard(jobID: prep.job_id)

    await bridge.shutdown()
    // Verify automatic respawn after worker exit/shutdown.
    let docsAfterRespawn = try await bridge.inspect(paths: ["/tmp/synthetic.pdf"])
    check(docsAfterRespawn.count == 1 && docsAfterRespawn[0].notes.first != firstPIDNote, "Expected clean worker respawn with new PID")
    await bridge.shutdown()
}

private func testMakeIcon(worktreeRoot: URL) throws {
    let iconOut = URL(fileURLWithPath: "/tmp/test_cac_icon.png")
    try? FileManager.default.removeItem(at: iconOut)

    let makeIconScript = worktreeRoot.appendingPathComponent("macos/MakeIcon.swift")
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/usr/bin/swift")
    proc.arguments = [makeIconScript.path, iconOut.path]
    try proc.run()
    proc.waitUntilExit()
    check(proc.terminationStatus == 0, "MakeIcon.swift exited with \(proc.terminationStatus)")

    let pngBytes = try Data(contentsOf: iconOut)
    check(pngBytes.count > 4096, "Generated icon PNG unexpectedly small: \(pngBytes.count) bytes")
    check(Array(pngBytes.prefix(8)) == [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A], "Invalid PNG header")

    guard let rep = NSBitmapImageRep(data: pngBytes) else {
        check(false, "Failed to decode /tmp/test_cac_icon.png via NSBitmapImageRep")
        return
    }
    check(rep.pixelsWide == 1024 && rep.pixelsHigh == 1024, "Expected 1024x1024 icon, got \(rep.pixelsWide)x\(rep.pixelsHigh)")
}

private func testSignatureSlotSanitization() {
    let fields: [FormFieldModel] = [
        FormFieldModel(
            name: "Signature1", label: "Hold Harmless", kind: "signature", value: .text(""),
            widgets: [WidgetPlacement(page: 0, box: [0.1, 0.2, 0.4, 0.23])],
            sig_role: "signer_required", sig_polarity: "none"
        ),
        FormFieldModel(
            name: "Signature2", label: "Media Release — Permission", kind: "signature", value: .text(""),
            widgets: [WidgetPlacement(page: 0, box: [0.1, 0.3, 0.4, 0.33])],
            sig_role: "signer_choice", exclusive_group: "media_release", sig_polarity: "grant"
        ),
        FormFieldModel(
            name: "Signature3", label: "Media Release — Denied", kind: "signature", value: .text(""),
            widgets: [WidgetPlacement(page: 0, box: [0.1, 0.35, 0.4, 0.38])],
            sig_role: "signer_choice", exclusive_group: "media_release", sig_polarity: "deny"
        ),
        FormFieldModel(
            name: "Signature4", label: "Staff Representative", kind: "signature", value: .text(""),
            widgets: [WidgetPlacement(page: 0, box: [0.1, 0.5, 0.4, 0.53])],
            sig_role: "other_party", sig_polarity: "none"
        ),
    ]

    // Model attempts to downgrade an exclusive pair to signer_required and promote other_party to signer_required:
    // sanitizer must preserve deterministic safety boundaries and reject unknown field names.
    let raw: [SignatureSlotSuggestion] = [
        SignatureSlotSuggestion(fieldName: "Signature2", label: "Media Release (Grant)", role: "signer_required", exclusiveGroup: nil, polarity: "none"),
        SignatureSlotSuggestion(fieldName: "Signature4", label: "Staff Rep Witness", role: "signer_required", exclusiveGroup: nil, polarity: "none"),
        SignatureSlotSuggestion(fieldName: "HallucinatedSig99", label: "Bogus", role: "signer_required", exclusiveGroup: nil, polarity: "none"),
    ]
    let sanitized = AdvisoryFillController.sanitizeSignatureSlots(raw, signatureFields: fields)
    check(sanitized.count == 2, "Must drop unknown field names")
    check(sanitized[0].fieldName == "Signature2" && sanitized[0].role == "signer_choice" && sanitized[0].exclusiveGroup == "media_release" && sanitized[0].polarity == "grant",
          "Must preserve deterministic exclusive_group pair and grant polarity")
    check(sanitized[0].label == "Media Release (Grant)", "Should accept clean refined label")
    check(sanitized[1].fieldName == "Signature4" && sanitized[1].role == "other_party",
          "Must preserve deterministic other_party boundary")
}

private func testBlankFieldsInReadingOrder() {
    func field(_ name: String, page: Int = 0, x: Double, y: Double, kind: String = "text",
               required: Bool = false, readonly: Bool = false) -> FormFieldModel {
        FormFieldModel(name: name, kind: kind, value: kind == "checkbox" ? .bool(false) : .text(""),
                       widgets: [WidgetPlacement(page: page, box: [x, y, x + 0.2, y + 0.03])],
                       readonly: readonly, required: required)
    }
    // Listed out of order; "Right" sits a hair higher than "Left" on the same printed row.
    let fields = [
        field("Page2", page: 1, x: 0.1, y: 0.1),
        field("Right", x: 0.6, y: 0.300, required: true),
        field("Left", x: 0.1, y: 0.302),
        field("Optional box", x: 0.1, y: 0.5, kind: "checkbox"),
        field("Required box", x: 0.1, y: 0.6, kind: "checkbox", required: true),
        field("Office use", x: 0.1, y: 0.7, readonly: true)
    ]
    check(BlankFields.list(in: fields, values: [:]).map(\.name) == ["Left", "Right", "Required box", "Page2"],
          "Blanks must be in reading order, without optional boxes or read-only fields")
    let filled: [String: FormValue] = ["Left": .text("x"), "Page2": .text("x")]
    check(BlankFields.next(after: "Left", in: fields, values: filled)?.name == "Right", "Next blank follows the current field")
    check(BlankFields.next(after: "Page2", in: fields, values: filled)?.name == "Right", "Next blank must wrap to the top")
    check(BlankFields.next(after: nil, in: [fields[2]], values: filled) == nil, "Nothing blank means no next field")

    // A damaged PDF can put a field anywhere. That must neither crash the app nor lose a field.
    let wild = [1e30, -1e30, .infinity, -.infinity, .nan].enumerated().map { field("Wild\($0.offset)", x: $0.element, y: $0.element) }
    check(Set(BlankFields.list(in: wild + fields, values: [:]).map(\.name))
          == Set(wild.map(\.name) + ["Left", "Right", "Required box", "Page2"]), "Off-page fields must still be listed")
}

private func testFileFailureSummaryNamesEachFile() {
    let text = FileFailure.summary("signed", done: 2, of: 4, failures: [
        FileFailure(file: "a.pdf", error: "FAIL  a.pdf  -- changed\n      kept for inspection: a.FAILED.pdf"),
        FileFailure(file: "b.pdf", error: "")
    ])
    check(text == "Signed 2 of 4. Not signed: a.pdf (FAIL a.pdf -- changed kept for inspection: a.FAILED.pdf); b.pdf (no reason given).",
          "Failure summary must name every file, got \(text)")
}

private func testSignedOutcomeSaysWhatWasDone() {
    func sig(_ field: String, _ signer: String, ok: Bool = true) -> SignatureSummary {
        SignatureSummary(field: field, signer: signer, when: "14 Oct 2026 09:30", ok: ok, detail: "")
    }
    let applicant = sig("Applicant", "DOE.JANE.Q.1234567890")
    let advisor = sig("Advisor", "ROE.RICHARD.A.1000000002")

    // Counter-signing: name the signature added now, not the applicant's earlier one.
    let countersigned = SignedOutcome(mode: .cac, signatures: [applicant, advisor], signedBefore: ["Applicant"])
    check(countersigned.kind == .verified && countersigned.signer == advisor.signer,
          "Counter-signed form must name the new signer, got \(String(describing: countersigned.signer))")
    check(countersigned.emailBody(fileName: "a.pdf").contains("CAC-signed PDF"), "CAC email draft must say CAC-signed")

    // Ink is a picture: never verified, never CAC-signed, even over a form the applicant CAC-signed.
    for existing in [[], [applicant]] {
        let ink = SignedOutcome(mode: .ink, signatures: existing, signedBefore: ["Applicant"])
        check(ink.kind == .ink && ink.signer == nil, "Ink must not borrow a digital signer's name")
        check(!ink.headline.contains("Verified"), "Ink must not be called verified")
        check(!ink.emailBody(fileName: "a.pdf").contains("CAC-signed"), "Ink email draft must not say CAC-signed")
    }

    let broken = SignedOutcome(mode: .cac, signatures: [applicant, sig("Advisor", "ROE", ok: false)], signedBefore: ["Applicant"])
    check(broken.kind == .needsCheck, "A signature that does not check out must not read as verified")
    check(SignedOutcome(mode: .cac, signatures: [], signedBefore: []).kind == .needsCheck, "No signatures found is not verified")
    check(broken.emailBody(fileName: "a.pdf").contains("Not every digital signature in it verified"), "The email draft must carry the caveat")
}

private func testInkOverFailedSignatureSaysSo() {
    let failed = SignatureSummary(field: "Applicant", signer: "DOE.JANE.Q.1234567890", when: "14 Oct 2026 09:30", ok: false, detail: "")
    let ink = SignedOutcome(mode: .ink, signatures: [failed], signedBefore: ["Applicant"])
    check(ink.needsCheck && ink.showsSeal && ink.signer == nil, "Ink over a failed signature needs a check and shows the seal")
    check(ink.headline.contains("Ink") && ink.headline.contains("Existing Digital Signature Did Not Verify"), "Headline must say both, got \(ink.headline)")
    let body = ink.emailBody(fileName: "a.pdf")
    check(body.contains("existing digital signature in it did not verify") && !body.contains("CAC-signed"), "Email draft must say both, got \(body)")

    // Over a good earlier signature, or none, the wording stays plain and never claims a check.
    for earlier in [[], [SignatureSummary(field: "Applicant", signer: "DOE", when: "", ok: true, detail: "")]] {
        let plain = SignedOutcome(mode: .ink, signatures: earlier, signedBefore: ["Applicant"])
        check(!plain.needsCheck && !plain.showsSeal && plain.headline == "Signed with Ink (Not a Digital Signature)", "Plain ink wording changed")
        check(!plain.bannerText(fileName: "a.pdf").lowercased().contains("verified"), "Ink banner must not say verified")
    }
}

private func testNoNewSignatureIsNotVerified() {
    func sig(_ field: String?) -> SignatureSummary {
        SignatureSummary(field: field, signer: "DOE.JANE.Q.1234567890", when: "14 Oct 2026 09:30", ok: true, detail: "")
    }
    // Only the applicant's earlier signature is in the file, or one that can't be told from it.
    for only in [sig("Applicant"), sig(nil)] {
        let outcome = SignedOutcome(mode: .cac, signatures: [only], signedBefore: ["Applicant"])
        check(!outcome.showsSeal, "A seal over the earlier signature would read as verified")
        check(outcome.kind == .needsCheck && outcome.signer == nil, "No new signature must not read as verified or borrow a name")
        check(!outcome.emailBody(fileName: "a.pdf").contains("CAC-signed"), "Email draft must not claim a CAC signature")
        check(!outcome.bannerText(fileName: "a.pdf").contains("& verified"), "Banner must not say verified")
    }
    check(FileFailure.unverified(["a.pdf", "b.pdf"]).hasPrefix("Signed, not verified: a.pdf, b.pdf."), "A batch must name unverified files")
}

private func testBatchBarCoversEveryFile() {
    func file(_ name: String, ok: Bool = true, mode: SignMode = .cac, next: String? = "Email it to RTS.") -> SignedBatch.File {
        let sig = SignatureSummary(field: "Advisor", signer: "ROE.RICHARD.A.1000000002", when: "14 Oct 2026 09:30", ok: ok, detail: "")
        return SignedBatch.File(
            url: URL(fileURLWithPath: "/tmp/\(name)"),
            outcome: SignedOutcome(mode: mode, signatures: mode == .cac ? [sig] : [], signedBefore: []),
            nextStep: next
        )
    }
    check(SignedBatch(files: []) == nil && SignedBatch(files: [file("a.pdf")]) == nil, "One file keeps its own bar")
    guard let good = SignedBatch(files: [file("a.pdf"), file("b.pdf"), file("c.pdf", next: " ")]) else {
        return check(false, "Three signed files are a batch")
    }
    check(good.headline == "3 Files Signed & Verified" && !good.needsCheck, "Batch headline must count every file, got \(good.headline)")
    check(good.urls.map(\.lastPathComponent) == ["a.pdf", "b.pdf", "c.pdf"], "Reveal, drag and email must cover every file")
    check(good.nextSteps == ["Email it to RTS."], "A shared next step is said once")
    check(["a.pdf", "b.pdf", "c.pdf"].allSatisfy(good.emailBody.contains) && good.emailBody.contains("3 CAC-signed PDFs"),
          "Batch email must name every file")

    guard let mixed = SignedBatch(files: [file("a.pdf"), file("b.pdf", ok: false)]) else {
        return check(false, "Two signed files are a batch")
    }
    check(mixed.needsCheck && mixed.headline == "2 Files Signed, 1 Not Verified", "The headline must count the bad file, got \(mixed.headline)")
    check(!mixed.emailBody.contains("CAC-signed PDFs") && mixed.emailBody.contains("b.pdf (Signed, Not Verified)"),
          "Batch email must carry the caveat on the right file")

    let many = SignedBatch(files: (1...9).map { file("\($0).pdf", ok: $0 != 9) })
    check(many?.listed().map(\.name) == ["9.pdf", "1.pdf", "2.pdf", "3.pdf", "4.pdf", "5.pdf"],
          "A long list must still show the file to check")
    check(good.listed().count == 3, "A short list shows every file")

    let ink = SignedBatch(files: [file("a.pdf"), file("b.pdf", mode: .ink)])
    check(ink?.headline == "2 Files Signed" && ink?.emailBody.contains("CAC-signed") == false, "Ink must not be called verified or CAC-signed")
}

private func testBatchSignsOnlyWhatWasShown() throws {
    func covered(_ warnings: [String], flags: [String]? = nil, needsAck: Bool, seen: [String]) throws -> Bool {
        var obj: [String: Any] = ["ready": true, "warnings": warnings, "needs_ack": needsAck]
        if let flags { obj["changes"] = [["name": "Title", "from": "A", "to": "B", "flags": flags]] }
        return try JSONDecoder().decode(PrepareResult.self, from: JSONSerialization.data(withJSONObject: obj))
            .isCovered(bySeenWarnings: seen)
    }
    let clean = try covered([], needsAck: false, seen: [])
    let filled = try covered([], flags: [], needsAck: false, seen: [])
    let shown = try covered(["w1"], needsAck: true, seen: ["w1", "w2"])
    check(clean && filled && shown, "Clean files, ordinary fills and shown warnings can be batch signed")
    let unseen = try covered(["w1"], needsAck: true, seen: [])
    let new = try covered(["w1", "new"], needsAck: true, seen: ["w1"])
    check(!unseen && !new, "A warning the signer was not shown must not be signed")
    let flagged = try covered(["w1"], flags: ["replaces a value"], needsAck: true, seen: ["w1"])
    let unexplained = try covered([], needsAck: true, seen: [])
    check(!flagged && !unexplained, "A flagged edit needs its own review")
}

private func testDisplayBoxRubberBandAndResize() {
    let page = CGSize(width: 612, height: 792)

    // 1. Live preview during drag must follow the exact dragged bounds with zero 160x44 snapping.
    let liveSmall = DisplayBoxGeometry.rubberBandRect(
        from: CGPoint(x: 340, y: 240),
        to: CGPoint(x: 410, y: 266),
        in: page,
        tool: .drawSignature,
        zoomScale: 1.0,
        isFinal: false
    )
    check(abs(liveSmall.origin.x - 340) < 0.01 && abs(liveSmall.width - 70) < 0.01 && abs(liveSmall.height - 26) < 0.01,
          "Live rubber-band must track exact dragged rect, got \(liveSmall)")

    // 2. Finalizing a custom-sized drag (smaller than 160x44) must preserve the user's drawn box.
    let drawnCustom = DisplayBoxGeometry.rubberBandRect(
        from: CGPoint(x: 340, y: 240),
        to: CGPoint(x: 455, y: 270),
        in: page,
        tool: .drawSignature,
        zoomScale: 1.0,
        isFinal: true
    )
    check(abs(drawnCustom.origin.x - 340) < 0.01 && abs(drawnCustom.width - 115) < 0.01 && abs(drawnCustom.height - 30) < 0.01,
          "Dragged signature box must respect user width/height (not snap to 160x44), got \(drawnCustom)")

    // 3. Finalizing a larger custom drag must preserve exact large size.
    let drawnLarge = DisplayBoxGeometry.rubberBandRect(
        from: CGPoint(x: 500, y: 310),
        to: CGPoint(x: 260, y: 250),
        in: page,
        tool: .drawSignature,
        zoomScale: 1.0,
        isFinal: true
    )
    check(abs(drawnLarge.origin.x - 260) < 0.01 && abs(drawnLarge.origin.y - 250) < 0.01 &&
          abs(drawnLarge.width - 240) < 0.01 && abs(drawnLarge.height - 60) < 0.01,
          "Reverse-direction drag must normalize cleanly, got \(drawnLarge)")

    // 4. Single click without drag (< 8 pt) places centered default signature box.
    let clickedDefault = DisplayBoxGeometry.rubberBandRect(
        from: CGPoint(x: 400, y: 300),
        to: CGPoint(x: 402, y: 301),
        in: page,
        tool: .drawSignature,
        zoomScale: 1.0,
        isFinal: true
    )
    check(abs(clickedDefault.width - 160) < 0.01 && abs(clickedDefault.height - 44) < 0.01 &&
          abs(clickedDefault.midX - 400) < 0.01 && abs(clickedDefault.midY - 300) < 0.01,
          "Click fallback should center 160x44 box at click point, got \(clickedDefault)")

    // 5. Corner resize keeps opposite corner pinned and respects min size.
    let base = CGRect(x: 340, y: 240, width: 160, height: 44)
    let resizedTL = DisplayBoxGeometry.resizedRect(
        from: base,
        corner: .topLeft,
        delta: CGSize(width: 40, height: 10),
        minSize: CGSize(width: 48, height: 18),
        in: page
    )
    check(abs(resizedTL.maxX - base.maxX) < 0.01 && abs(resizedTL.maxY - base.maxY) < 0.01 &&
          abs(resizedTL.width - 120) < 0.01 && abs(resizedTL.height - 34) < 0.01,
          "Top-left resize must keep bottom-right corner pinned, got \(resizedTL)")

    let resizedBR = DisplayBoxGeometry.resizedRect(
        from: base,
        corner: .bottomRight,
        delta: CGSize(width: -500, height: -500),
        minSize: CGSize(width: 48, height: 18),
        in: page
    )
    check(abs(resizedBR.minX - base.minX) < 0.01 && abs(resizedBR.minY - base.minY) < 0.01 &&
          abs(resizedBR.width - 48) < 0.01 && abs(resizedBR.height - 18) < 0.01,
          "Bottom-right resize must clamp to minSize while keeping top-left pinned, got \(resizedBR)")
}

@main
struct NativeMacOSTests {
    static func main() async throws {
        let worktreeRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        try await testFileIntake()
        testPatientClipboardAndSuggestions()
        testTokenMonitorAndCertRanking()
        try await testAdvisoryFillController()
        testSignatureSlotSanitization()
        testDisplayBoxRubberBandAndResize()
        testSignedOutcomeSaysWhatWasDone()
        testInkOverFailedSignatureSaysSo()
        testNoNewSignatureIsNotVerified()
        try testBatchSignsOnlyWhatWasShown()
        testBatchBarCoversEveryFile()
        testFileFailureSummaryNamesEachFile()
        testBlankFieldsInReadingOrder()
        try testServicesProvider()
        try await testDesktopBridge()
        try testMakeIcon(worktreeRoot: worktreeRoot)

        print("ALL NATIVE MACOS SWIFT TESTS PASSED (FileIntake, PatientClipboard, TokenMonitor, AdvisoryFillController, ServicesProvider, DesktopBridge, MakeIcon).")
        fflush(stdout)
        Darwin.exit(0)
    }
}
