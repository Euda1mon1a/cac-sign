# Changelog

## [Unreleased]

## [0.3.0] - 2026-12-29

This release updates the command line, Finder actions and Python package.
The native app changes below apply to builds from this tag. Users can check
the command with `cac-sign --version`.

- Review batch warnings before signing. Each file retains its own result.
- Keep hidden form text out of agent output and flag it for review. Check
  long answers before writing them into fields.
- The macOS privacy cover extends to panels, Settings and Quick Look.
- The compatibility check reports certain harmless deletion marks as warnings.
  The signature and reader agreement checks still apply.

### Added

- **Smart multi-signature slot classification & single-pass signing:** Spatial
  text extraction around unlabeled `/Sig` fields (with optional on-device
  `FoundationModels` label refinement under strict deterministic guardrails) labels
  each slot, marks other-party/staff lines unchecked by default, and pairs adjacent
  Grant/Deny consent lines into mutually exclusive radio groups. Added CLI `--fields`
  and `CACSign.app` multi-slot checklist + multi-box review highlighting + post-sign
  **Sign Another Field…** continuation.
- **Zero-network local agent tools (`--mcp` and `--tool`):** Added `cac_sign_mcp.py`
  exposing `inspect_form`, `fill_form`, `render_preview`, `verify_signatures`, and
  `open_in_app` with zero signing/smart-card/PIN access, `<= 2 KB` lazy-loaded
  `tools/list` schema, compact `inspect` output (stripping default flags, boxes, and
  identity autocomplete; supporting `--page` and `--only-blank`), file-path-first
  preview rendering, and a matching zero-standing-tax `cac-sign --tool` CLI mode.
- **Simplified `CACSign.app` workspace & native box drawing:** Collapsed the 2-row
  toolbar into a single row with a consolidated `Fill ▾` menu and progressive-disclosure
  Queue (`⌘\`) and Inspector (`⌘I`) sidebars. Replaced SwiftUI drag overlays with a
  native AppKit `NSView` rubber-band tracker (`NSCursor.crosshair`, exact drawn size
  with live point dimensions, `Esc` cancel) and jitter-free 4-corner resize handles.
- **Form compatibility fixes:** Tolerated 0.02 pt sub-pixel `.xx5` rounding
  differences between `pikepdf` and `CoreGraphics` annotation rects in `_views_agree`;
  added under-line caption detection and shared-underline column splitting in
  `field_detection.py`; trimmed macOS 27 Vision OCR trailing-underscore bleed on
  scanned labels.
- **Changes after an earlier signature are named:** the review and the CLI plan now
  say which values were replaced after someone signed, with the old and new value
  (a warning to acknowledge), and which blank boxes were filled in since (a note).
- **Batch signing includes files with warnings:** `CACSign.app` lists every file's
  warnings in one review, then signs them all. Before, such files were left out
  without a word. The queue now says which files are left out, and why.
- **Old versions can no longer be opened by mistake:** the installer kept two copies of each replaced app,
  and macOS offered them in Spotlight and Open With. It now keeps one, named `CACSign.app.previous`, and
  says when the open app is still the old version.
- **After a batch, the app speaks for every file it signed:** the bar lists each signed file and
  drags, reveals or emails all of them at once. Before, it named and offered only the file on
  screen, so a batch of four looked like one.
- **The page on screen is the signed copy:** after signing, the original was still drawn, without the
  signature or the filled boxes. A page that can't be drawn now says so.
- **Words hidden under something are a warning:** a black or white box, a picture or a stamp can cover
  words that stay in the file. The review and the CLI plan now quote them, with SSN- and DoD-ID-length
  numbers cut to the last four.
- **Answers longer than their box are refused, never cut:** in a box drawn one cell per character, a
  nine-digit answer in five cells showed five digits while the file kept all nine. The app now turns the
  box red and says how many characters it holds; the CLI and agent tools refuse, even with `--force`.
- **The privacy lock covers everything:** a review, patient paste box or other panel left open stayed
  readable over the locked window, and Esc or Return still worked on it. Panels, the Settings window and
  Quick Look are now covered and keep their contents; alerts and the card list hide until you unlock.
  The cover is solid, not frosted.
- **No flag where nothing changes:** a profile filling "x" over an applicant's "X" no longer
  counts as replacing their answer. That asked for a review and kept the form out of batch
  signing. The box is still filled and redrawn.
- **Fewer false refusals:** a leftover mark deleting an object the file never had,
  which Acrobat can write when it saves, is now a warning instead of "PDF readers do
  not agree". Marks for objects that existed, are reused or are referred to are
  still refused.
- Sign with ink or CAC. `--save-ink` keeps the drawn signature from a PDF signed in
  Preview (0600, Application Support); `--ink` stamps it in the signature box in one
  incremental update, with the usual reader, revision and visual checks and a ledger
  line. CACSign.app: **Sign with Ink** and **Sign with CAC** on the review sheet, each
  greyed out with a hover reason ("Insert your CAC to digitally sign"), and a
  Settings › Signature tab to import or remove the saved signature.
- `--wet-to-cac`: CAC-sign a PDF signed in Preview (Markup > Sign) at the drawn
  signature, with the drawing as the signature's picture. A private clean copy
  replaces Preview's save (which the reader gate refuses); Preview text boxes are
  drawn into the page; files with digital signatures, form fields, rotated pages or
  screen/print-different annotations are refused, and the copy must match PDFKit's
  view of the original outside the signature box.
- Vector-drawn horizontal fill line and hollow checkbox square detection on
  selectable-text flat PDFs (`pikepdf` content-stream geometry paired with PDFKit
  labels, ignoring full-width dividers, already-filled lines, and X-marked boxes).
- Scanned and image-only PDF field detection using macOS `Vision.framework`
  (`VNRecognizeTextRequest` loaded via existing `pyobjc-core`) paired with
  skew-tolerant raster blank-line and hollow-checkbox detection — zero new package
  or model weight dependencies.
- Review-page autocomplete from `identity.json` (including custom keys) and today's
  date (`DD MON YYYY` and `MM/DD/YYYY`, skipping DOB/birth/expiration labels):
  `<datalist>` type-ahead, one-click suggestion chips, **Fill matched · ⌘K**
  (`⌘K` or `f` outside a field), `n` (next blank field), and `Esc` (blur / cancel
  drawing), without silently pre-filling detected fields or touching consent boxes.

## [0.2.0] - 2026-10-27

### Added

- Local DOCX-to-PDF conversion through LibreOffice, available from Terminal and
  both Finder Quick Actions. The Word original and existing PDF copies are preserved.
- Automatic suggestions for text fields, empty checkbox characters and signature
  lines on selectable-text PDFs. Suggestions use nearby labels, remain reviewable
  and removable, and start without personal values or consent selections.
- Manual text placement and **Save filled copy** for forms with printed blanks.
- Packaging and install checks for DOCX intake and field detection.

### Changed

- Installer scenario failures and packaged smoke-test failures now return a failing
  exit code so release validation cannot report success after a failed check.

### Security

- Word documents carrying digital signatures are refused because conversion cannot
  preserve them. The converter uses an isolated profile with macros and active
  embedded content disabled.
- Suggested and manual fields are instantiated only in an unsigned private
  snapshot and go through the existing review, integrity and signing checks.

### Limits

- Detection uses selectable text, not OCR, a language model or a form-specific
  template. Scans, vector-only blanks and rotated pages may need manual handling.
- LibreOffice conversion can change layout. Review the PDF before signing.

## [0.1.0] - 2026-10-18

- Initial packaged release with local CAC signing, PDF form filling, verification,
  a browser review page, Finder Quick Actions and installation through PyPI,
  Homebrew or the release-pinned installer.
