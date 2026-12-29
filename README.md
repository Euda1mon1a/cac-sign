# cac-sign

Sign PDF and Word forms with your CAC on a Mac, without Adobe and without AVHE. Fill the
form, sign it, and get a file whose signatures, including the ones already on it,
are checked before the tool calls it done.

Word forms work too: right-click a `.docx` and choose **Quick Actions > CAC Sign…**.
LibreOffice converts it locally to a new PDF next to the original. The review page
automatically suggests fields over printed underscores, dashed blanks and empty
checkbox characters, using nearby text as labels. A single detected signature line
is selected for signing. Check the layout and suggested positions, enter your
details in the fields on the right, then **Sign** and review the exact filled pages
before entering your CAC PIN. **Save filled copy** saves your entries without signing. The Word file
is unchanged; the signed result is a PDF. Conversion can change Word layout and
does not preserve Word digital signatures; already signed Word files are refused.
LibreOffice must be installed for DOCX intake; PDF-only use does not need it.

Detection runs locally using selectable text, PDF vector fill lines and hollow checkbox
squares, and—on scanned or image-only pages with no selectable text—macOS Vision OCR
paired with raster blank lines and hollow checkboxes. It is a heuristic; complex
layouts, heavy skew, or rotated pages may still need manual adjustments.
Suggestions start empty, consent checkboxes start unchecked, and signed documents
receive no new suggestions. Remove an incorrect field, or use **Add text** and
**Draw a signature box** for anything missed. Existing PDF fields take precedence.

Both Finder actions accept DOCX; **CAC Sign** opens the review page for Word
files. In Terminal, `cac-sign "form.docx"` opens the same workflow, and
`cac-sign --review "form.pdf"` opens a PDF for text entry and signing. With
explicit CLI placement (`--place`), DOCX converts to PDF before the normal CLI
signing checks. `--verify` accepts PDFs only.

It exists because Acrobat inside AVHE, saving to the Mac through Citrix drive
mapping, produces signatures whose document hash does not match the file
("General failure"). The card was never the problem. cac-sign signs locally, with
macOS's own smart-card support, and appends every change as a new revision, so an
applicant's signature stays valid when you counter-sign.

This is a personal project. It is not an official DoD or Army tool.

## Native macOS App (`CACSign.app`)

From a checkout with `.venv` synced, build and install the self-contained native macOS Swift app (`/Applications/CACSign.app`, bundling its own standalone Python 3.12 verification and incremental-signing worker):

```
./scripts/install_macos_app.sh --rebuild
```

The version it replaces is kept at `~/Library/Application Support/CACSign/Previous/<id>/CACSign.app.previous`.
The name keeps Spotlight and Open With from offering an old version. To go back, quit CACSign and move the
new app aside, then run `ditto <that folder> /Applications/CACSign.app`. An app that is already open keeps
running the old version until you quit it; the installer says so.

`CACSign.app` replaces the local browser tab with a native macOS workspace:
- **Single-row toolbar & progressive disclosure:** One compact top bar with a live `CryptoTokenKit` CAC status pill (`CAC Ready` / `No CAC` + expiry and DoD Root CA trust check), drawing tools (`Select`, `Text`, `Check`, `Sig`), zoom, `Next Blank Field ⌘]` (Form menu), a `Fill ▾` menu (`Fill Matched ⇧⌘K`, ephemeral RAM patient paste `⇧⌘V`, on-device `Suggest from Note…`, `Remember Form Profile…`, persona switcher, `Save Filled Copy ⌘S`), and one primary **Review & Sign…** button. The Queue sidebar (`⌘\`) opens automatically at 2+ files, and the Inspector (`⌘I`) opens automatically for multi-signature forms or warnings.
- **Smart multi-signature checklist & single-pass signing:** Automatically reads text around unlabeled `/Sig` fields to label each slot, flag other-party/staff lines as unchecked by default, pair adjacent Grant/Deny consent lines as mutually exclusive radio choices, and sign all selected slots sequentially in one verified pass (`--fields` in CLI, multi-box preview in app).
- **Native rubber-band box drawing & 4-corner resize:** Drag with the `Sig`, `Text`, or `Check` tool (crosshair cursor, live point dimensions, `Esc` to cancel) to draw an exact box down to `48×18 pt` (or single-click for a default box), then drag to move or use any of the 4 corner handles to resize smoothly.
- **Multi-persona Settings (`⌘,`):** Manage multiple signer personas synced atomically (`0600`) to `~/Library/Application Support/cac-sign/identity.json`, browse and verify entries in your signing ledger (`ledger.jsonl`), manage reusable form profiles, save/remove an ink signature, and run LibreOffice / OpenSC / Keychain diagnostics.
- **Post-sign handoff:** Drag the verified `*_signed.pdf` pill directly into an upload box, preview with Quick Look, reveal in Finder, **Sign Another Field…** on the signed output, or open an unsent email draft (`NSSharingService`, never auto-sends). After a batch, the bar lists every signed file and drags, reveals or emails them all. The page on screen is the signed copy.
- **Finder Services, CLI & Local Agent Tools:** Registers native `CAC Sign…` and `CAC Sign` Finder Services, ships the full `cac-sign` CLI, and exposes zero-network, no-signing agent tools (`cac-sign --tool` for compact shell/local-model workflows and `cac-sign --mcp` for stdio MCP clients).

## Install (CLI & Web Fallback)

You need an Apple silicon Mac (M1 or later), a CAC reader, and the DoD
certificates in your keychain (see [Requirements](#requirements)). Then, in Terminal:

```
curl -fsSL https://raw.githubusercontent.com/Euda1mon1a/cac-sign/v0.3.0/install.sh | bash
```

That installs release v0.3.0 in `~/.cac-sign`, adds two Finder Quick Actions and a
`cac-sign` command, and asks for the name, title and duty phone you want pre-filled
on forms (press Enter to skip). To update, run the install line of a newer release.
To remove it:

```
curl -fsSL https://raw.githubusercontent.com/Euda1mon1a/cac-sign/v0.3.0/install.sh | bash -s -- --uninstall
```

Your details and signing log stay in `~/Library/Application Support/cac-sign`
through updates and uninstalls. Delete that folder if you want them gone.

**Other ways to install.** Each gives you the `cac-sign` command; then run
`cac-sign --setup` once to add the Finder Quick Actions and your details
(`cac-sign --setup --remove` takes the Quick Actions out again):

```
brew install euda1mon1a/tap/cac-sign      # Homebrew
uv tool install cac-sign                  # uv (or: pipx install cac-sign)
```

To update a uv tool installation, run `uv tool install cac-sign@latest`. For
Homebrew, use `brew update` and `brew upgrade euda1mon1a/tap/cac-sign`.
Check `cac-sign --version` in a new shell. After a package update, run
`cac-sign --setup` to refresh the Finder actions. The native application is
installed separately.

The curl installer and Homebrew install the exact package versions pinned in
`uv.lock`. uv and pip resolve current versions within the ranges in
`pyproject.toml`.

## Sign a form from Finder

Right-click a PDF or DOCX, then **Quick Actions > CAC Sign…** (with the dots). If it isn't
there, look under **Services**. The form opens in your browser with every field
outlined and listed:

| Color / badge | Means |
|---|---|
| Green, *Filled* | Already in the PDF. |
| Blue, *From your profile* | Suggested by the form's profile (your phone, today's date). Change or clear it. |
| Purple, *Edited* | You changed it. **Undo** puts back what the PDF had. |
| Grey, *Blank* | Empty. **N/A** fills it with "N/A". |
| Amber, *Marked required* | Empty, and the PDF flags it as required. Only a warning. |
| Grey, *Locked* | Read-only, or locked by an existing signature. |

Pick the signature box on the right or click it on the page. If the form has none,
use **Draw a signature box**. Editable text inputs offer type-ahead autocomplete from
your `identity.json` (including any extra keys you add, such as `email`, `fax`, `npi`,
or `clinic`), today’s date (`22 NOV 2026` and `11/22/2026`), and values typed earlier
in the session. Matching fields show one-click suggestion chips, and **Fill matched · ⌘K**
(or `f` outside a field) fills all matched blank text fields without touching already-filled
boxes or checkboxes (`n` jumps to the next blank field; `Esc` exits a field or cancels drawing).
**Sign** opens **Review exactly what you'll sign**:
the file with your edits written in, drawn the way any PDF viewer shows it, and a
list of every change. Changes that look unintended are flagged in amber (they
replace something already there, sit in an earlier signer's part of the form, or
aren't fields the profile normally fills), and **Sign this** stays disabled until
you tick **I meant to make the flagged changes**.

**Sign this** hands off to macOS, which asks for your PIN in its own smart-card
window. The signed file is then drawn again and compared with what you reviewed. If
anything visible differs outside the signature box, it is kept as
`..._signed.FAILED.pdf` and you are told not to send it. Nothing is ever
overwritten; the output is `..._signed.pdf` next to the original.

For PDFs, **Quick Actions > CAC Sign** (no dots) skips the review page: a dialog shows the
plan, **Sign** hands off to macOS for the PIN, and a last dialog shows the result.

The first time, macOS may ask whether the Quick Action may use your Downloads
folder. Choose Allow.

## Sign from Terminal

```
cac-sign ~/Downloads/"Doe_BLS Renewal.pdf"
```

It recognises the form, shows what it will fill and sign, asks macOS for the PIN,
and checks the result. This example uses fictional names and identifiers.

```
Doe_BLS Renewal.pdf  [RTS course request (BLS/ALS/PALS), supervisor block]
    already signed: Applicant Signature by DOE.JANE.Q.1234567890, 13 Oct 2026 15:29 (valid)
    kept Head Nurse or  OIC Print Full Name = "Alex Example"
    will fill:  Yes = x;  Yes_2 = x;  Supervisor Duty Phone = ...;  Date = 14 OCT 2026
    will sign:  Signature
DONE  Doe_BLS Renewal_signed.pdf  -- signed by EXAMPLE.ALEX.A.0987654321, all 2 signature(s) verified intact
```

| Command | Does |
|---------|------|
| `cac-sign form.pdf --list` | Lists fields, values, signatures and page sizes. Changes nothing. |
| `cac-sign form.docx` | Converts locally with LibreOffice, suggests fields and opens the review page. |
| `cac-sign --review form.pdf` | Opens a PDF with existing or detected fields; enter details, review and sign. |
| `cac-sign form.pdf --set "Date=14 OCT 2026" --set "Approve=yes"` | Fills fields, then signs the only empty signature field. |
| `cac-sign form.pdf --field "Supervisor Signature"` | Picks a signature field when there are several. |
| `cac-sign form.pdf --fields "Signature1,Signature2"` | Signs multiple signature fields sequentially into one verified incremental PDF. |
| `cac-sign memo.pdf --place 1:400,60,580,95` | No signature field: adds one (page:x1,y1,x2,y2 in points from the bottom-left), then signs. |
| `cac-sign --save-ink signed-in-preview.pdf` | Saves the signature you drew in Preview (only the drawing) for `--ink`. |
| `cac-sign form.pdf --ink` | Signs with that saved signature instead of a CAC: a picture, not a digital signature. No card or PIN. |
| `cac-sign signed-in-preview.pdf --wet-to-cac` | You signed it in Preview (Markup > Sign): CAC-signs it where you drew, with the drawing as the signature's picture. |
| `cac-sign form.pdf --dry-run` | Shows the plan and stops. |
| `cac-sign form.pdf --no-sign --set ...` | Fills only, writing `..._filled.pdf`. |
| `cac-sign file.pdf --verify` | Checks every signature: intact, signer trusted on this Mac, later changes only form filling. Exits 1 if one fails. |
| `cac-sign --list-certs` | Lists the certificates on the inserted CAC. |
| `cac-sign --history` | Lists what you've signed with this tool, newest first. |
| `cac-sign --tool inspect form.pdf --only-blank` | Compact JSON of fields & signature roles for local/shell agents (also `fill`, `render`, `verify`, `open`; never signs). |
| `cac-sign --mcp` | Zero-network local stdio MCP server (`<= 2 KB` schema; `inspect_form`, `fill_form`, `render_preview`, `verify_signatures`, `open_in_app`; no signing or PIN tools). |

### Local agent integration (`--tool` and `--mcp`)

Agents can inspect forms, fill unsigned copies (`--no-sign`), render PNG page previews to check layout, verify signatures, and open the filled PDF in `CACSign.app` for you to review and sign with your CAC. Neither mode exposes any signing, smart-card, or PIN capability:

- **Shell & local-model agents (`--tool`, zero standing context cost):** Run `cac-sign --tool inspect|fill|render|verify|open` on demand. `inspect` strips default `false`/`null` flags, bounding boxes (opt-in via `--include-boxes`), and personal `identity.json` autocomplete values, with `--page` and `--only-blank` filters. `render` writes a `0600` PNG file and returns its path rather than raw image bytes.
- **MCP clients (`--mcp`):** Runs a lazy-loading stdio JSON-RPC server (`tools/list` ~1.6 KB, ~28 ms cold start, zero network calls) backed by the exact same compact tool layer.

Checkboxes take `yes`/`no`, radio buttons the option name, text boxes any text.
Several files at once work too (`cac-sign ~/Downloads/*Renewal.pdf`). The CAC's
signing key needs the PIN for every signature, so macOS asks once per file;
`--opensc` instead takes one PIN in Terminal for the whole batch (needs
`brew install opensc`). A cancelled or refused PIN stops the batch rather than
asking again, because the card locks after three wrong PINs.

### Ink or CAC: you choose

In CACSign.app the review sheet has **Sign with Ink** and **Sign with CAC** side by
side. Sign with CAC is greyed out until a card is ready ("Insert your CAC to
digitally sign"); Sign with Ink until a signature is saved (Settings › Signature ›
Import from a PDF Signed in Preview). Ink adds your signature as a print-visible
stamp in one appended update, so an earlier CAC signature on the form stays intact;
the same checks run (readers agree, looks like what you reviewed, signing log).
An ink signature is a picture: anyone can copy it, and nothing proves who placed it.
Use the CAC where a digital signature is expected.

### Signed in Preview? `--wet-to-cac`

Preview's **Markup > Sign** puts a picture of your signature on the page. It is not
a digital signature, and Preview's saved file is one this tool's reader check
refuses. `--wet-to-cac` makes a clean private copy, takes the drawing out of the
page, and CAC-signs at that spot with the drawing as the signature's picture and
"Digitally signed by ... / Date" in a small band under it. Text boxes you typed in
Preview are drawn into the page. The output is `..._signed.pdf`; the original is
unchanged.

It refuses a file that already has a digital signature (the clean copy would break
it), a form with fields (they would be flattened; sign it the usual way), a rotated
page, an annotation that shows differently on screen and on paper, and a clean copy
that does not look like what Preview shows. The usual reader checks and
verification then run on the clean copy.

## Profiles: forms you sign often

A profile in `profiles/` says how to recognise a form by its field names, what to
fill, and which field to sign. `profiles/rts-course-request.json` is the example.
`${today}` becomes today's date (`14 OCT 2026`); `${full_name}`, `${title}` and
`${duty_phone}` come from `~/Library/Application Support/cac-sign/identity.json`,
which the installer creates (template: `identity.example.json`).
`"if_empty": true` keeps whatever the applicant already typed.

To add a form, run `cac-sign form.pdf --list`, copy the example profile, and change
`match_fields`, `fill` and `sign_field`. Profiles you add to `~/.cac-sign/profiles/`
are kept when you update.

## What it refuses, and why

- **An existing signature does not check out**: it is broken, its certificate does
  not chain to a root this Mac trusts (a self-made certificate can carry anyone's
  name), or the form was changed after signing beyond filling in boxes.
- **PDF readers disagree on the file**: it needed repair, it is an XFA (LiveCycle)
  form, or qpdf, pyHanko and Apple's PDF reader read or draw it differently. What
  you check might not be what Acrobat shows. Acrobat itself can't be run for this
  check, so a file crafted to fool only Acrobat could still pass; if a form from an
  unknown sender matters, open your signed copy in Acrobat too. That goes double for
  PDFs with layers: the review draws them with Apple's renderer alone, and some layer
  settings are left to each viewer, so a layered PDF always asks you to check it in
  Acrobat first. One harmless leftover only warns: a mark that deletes an object the
  file never had, which Acrobat can write when it saves.
- **Something is hidden on screen but prints**: an annotation flagged that way,
  layers switched off, or a box shown only on screen that covers printed text. You
  would be signing content you never saw.
- **The applicant has not signed yet**, when the profile requires it.
- **The document is certified "no changes allowed"**, or the field is locked by a
  signature.
- **An answer is longer than its box holds.** Nothing is cut to fit: a box drawn one
  cell per character would show only part of what the file keeps. Shorten the answer.
- **The field is read-only**, or **the output already exists.**

In Terminal, `--force` overrides the first three (after you have checked the file in
Acrobat) and the last two. The applicant check, locked fields, certified documents
and answers that don't fit can never be forced. The Finder actions never force anything.

Some files are signable but may look different elsewhere: Acrobat scripts that can
reformat values, a form that asks viewers to redraw its fields, page areas outside
what viewers show, or words hidden under a box, picture or stamp (quoted, with long ID
numbers cut to the last four). A cover with a pattern can still get past that last check.
The plan says so in a `WARNING:` line, and the review page won't
sign until you tick that you've read the warning.

After writing, it checks that every signature is intact, that the new signature
covers the whole file, and that the new revision touched only the fields it filled
and signed. If any check fails, the file is kept as `..._signed.FAILED.pdf` and the
exit code is 1.

## Security

- **Your PIN never reaches this tool.** macOS's built-in smart-card support signs
  with the card and shows its own PIN window. (`--opensc` is the exception: you
  type the PIN into Terminal and it is passed to OpenSC.)
- **The review page** runs on `127.0.0.1` only, makes no network requests, needs a
  one-time key that only the opened tab has, rejects requests whose Host header is
  not its own, and stops 10 minutes after the tab closes. It signs the exact bytes
  you reviewed, from a private copy, even if the file on disk changes afterwards.
- **Text from a PDF** (field values, signer names) is escaped before it reaches the
  terminal, a dialog or the page, so a crafted form cannot fake a result.
- **The signing log** (`ledger.jsonl`) is readable only by you and holds times,
  SHA-256 fingerprints, the output path, signer and field, never form content.
- **What gets installed is pinned.** The install line names a release tag; Python
  packages are pinned with hashes in `uv.lock` and installed exactly; and if the
  installer has to fetch uv, it checks the download against a pinned SHA-256.

Found a problem? Open an issue. For anything exploitable, report it privately
through the repository's **Security** tab instead.

## Requirements

- **An Apple silicon Mac** on a recent macOS. One pinned dependency
  (`cryptography`) ships macOS builds for Apple silicon only.
- **A CAC reader**, with the card readable by macOS (it shows up in Keychain
  Access, and CAC websites work in Safari).
- **The DoD root and intermediate certificates in your keychain.** If CAC websites
  open without certificate warnings, you already have them. They let cac-sign tell
  a real CAC signature from a self-made one, and embed your issuing CA so anyone
  can check your signature offline. Without them it refuses to counter-sign a form
  that someone else has signed, and `--verify` reports the signer as untrusted.
- Nothing else: the installer brings its own Python through
  [uv](https://docs.astral.sh/uv/).

## Development

```
git clone https://github.com/Euda1mon1a/cac-sign && cd cac-sign
./install.sh                          # links ~/.cac-sign to this clone
uv run --with pytest pytest -q tests  # synthetic forms and throwaway certificates; no CAC needed
```

`CLAUDE.md` holds the design notes: why each check exists, and what earlier
security reviews changed.

## License

MIT
