"""Wet to CAC: turn a PDF signed in Preview into one CAC-signed at the same spot.

Preview's Markup > Sign stores the drawn signature as an unsigned signature widget
(/FT /Sig, no /V) that is not in /AcroForm, and saves with cross-reference quirks qpdf
has to repair, so `reader_problems` refuses the file. This module makes a private,
cleanly rewritten snapshot instead:

- the drawn signature widget is removed, its page and rectangle kept, and its
  appearance saved as a one-page PDF that becomes the CAC signature's picture;
- every other annotation (Preview's text boxes) is drawn into the page;
- the snapshot must look, outside the signature box, like the original does in
  PDFKit, which is what Preview draws.

A full rewrite breaks digital signatures, so a file that has one is refused, as is a
form with fields (its fields would be flattened), a rotated page, and any annotation
that is hidden, screen-only or print-only (flattening would change what was seen).
The snapshot then goes through the normal gate, signing and verification.
"""
from __future__ import annotations
import hashlib, os, tempfile

import pikepdf

F_INVISIBLE, F_HIDDEN, F_PRINT, F_NOVIEW = 1, 2, 4, 32
IGNORED = ("/Link", "/Popup")  # flattening draws neither


class NotConvertible(ValueError):
    """The file cannot be turned into a CAC-signable copy safely; the message says why."""


class Wet:
    def __init__(self, snapshot, ink, page, rect, folder):
        self.snapshot, self.ink, self.page, self.rect, self.folder = snapshot, ink, page, rect, folder
        self.original = None      # private copy of the bytes read, once, from the user's file
        self.source_sha256 = None  # their hash: the ledger's input, never a re-read of the path

    def cleanup(self):
        for p in (self.snapshot, self.ink, self.original):
            if p and os.path.exists(p):
                os.remove(p)
        if os.path.isdir(self.folder):
            os.rmdir(self.folder)


def _inherited(annot, key):
    """`key` from the annotation or the nearest field above it (fields inherit /FT and /V)."""
    node, depth = annot, 0
    while isinstance(node, pikepdf.Dictionary) and depth < 32:
        if key in node:
            return node[key]
        node, depth = node.get("/Parent"), depth + 1
    if depth >= 32:
        raise NotConvertible("its form fields nest too deeply to check")
    return None


def _ft(annot):
    return _inherited(annot, "/FT")


def _drawn(annot):
    """A Preview-style drawn signature: a signature widget with an appearance and no value."""
    return (annot.get("/Subtype") == "/Widget" and _ft(annot) == "/Sig" and _inherited(annot, "/V") is None
            and isinstance(annot.get("/AP", {}).get("/N"), pikepdf.Stream))


def _check(pdf):
    """The drawn signature (page index, annotation); raise NotConvertible otherwise."""
    acro = pdf.Root.get("/AcroForm")
    if acro is not None and len(acro.get("/Fields", [])):
        raise NotConvertible("it has form fields; sign it normally (this rewrite would flatten them)")
    if acro is not None and int(acro.get("/SigFlags", 0)) & 2:  # SignaturesExist, with no fields left to show it
        raise NotConvertible("it says it carries a digital signature, which a rewrite would break")
    found = []
    for pi, page in enumerate(pdf.pages):
        if int(page.obj.get("/Rotate", 0)) % 360:
            raise NotConvertible(f"page {pi + 1} is rotated; sign it normally with --place")
        for a in page.obj.get("/Annots", []):
            if not isinstance(a, pikepdf.Dictionary):
                raise NotConvertible(f"page {pi + 1} has a malformed annotation")
            if _ft(a) == "/Sig" and _inherited(a, "/V") is not None:
                raise NotConvertible("it already carries a digital signature, which a rewrite would break")
            if _drawn(a):
                found.append((pi, a))
                continue
            if a.get("/Subtype") in IGNORED:
                continue
            flags = int(a.get("/F", 0))
            if flags & (F_INVISIBLE | F_HIDDEN | F_NOVIEW) or not flags & F_PRINT or "/OC" in a:
                raise NotConvertible(f"page {pi + 1} has an annotation that shows on screen and on paper "
                                     "differently; flattening it would change what you saw")
    if not found:
        raise NotConvertible("no drawn signature found (sign it in Preview first: Markup > Sign)")
    if len(found) > 1:
        raise NotConvertible(f"it has {len(found)} drawn signatures; keep only the one to CAC-sign")
    return found[0]


def _box(rect):
    x0, y0, x1, y1 = (float(v) for v in rect)
    return min(x0, x1), min(y0, y1), max(x0, x1), max(y0, y1)


def _ink_pdf(ap, rect, path):
    """One page the size of `rect` showing the appearance as a viewer maps it there (PDF 32000 12.5.5)."""
    x0, y0, x1, y1 = _box(rect)
    w, h = x1 - x0, y1 - y0
    a, b, c, d, e, f = (float(v) for v in ap.get("/Matrix", [1, 0, 0, 1, 0, 0]))
    bx0, by0, bx1, by1 = _box(ap.BBox)
    pts = [(a * x + c * y + e, b * x + d * y + f) for x in (bx0, bx1) for y in (by0, by1)]
    tx0, ty0 = min(p[0] for p in pts), min(p[1] for p in pts)
    tw, th = max(p[0] for p in pts) - tx0, max(p[1] for p in pts) - ty0
    if min(w, h, tw, th) <= 0:
        raise NotConvertible("the drawn signature has an empty box")
    sx, sy = w / tw, h / th
    out = pikepdf.new()
    xo = out.copy_foreign(ap)
    page = out.add_blank_page(page_size=(w, h))
    page.obj.Resources = pikepdf.Dictionary(XObject=pikepdf.Dictionary(Ink=xo))
    page.obj.Contents = out.make_stream(f"q {sx:.6f} 0 0 {sy:.6f} {-tx0 * sx:.6f} {-ty0 * sy:.6f} cm /Ink Do Q".encode())
    _save(out, path)
    return x0, y0, x1, y1


def _mul(m, n):
    """m then n, PDF row-vector convention (`cm` makes CTM' = M x CTM)."""
    a, b, c, d, e, f = m
    A, B, C, D, E, F = n
    return (a * A + b * C, a * B + b * D, c * A + d * C, c * B + d * D, e * A + f * C + E, e * B + f * D + F)


def _ink_from_page(pdf, page, rect, path):
    """Preview (macOS 26+) burns the ink into the page as an image and leaves an empty marker widget.

    Take that image out of the page content -- exactly one image drawn inside the marker -- and
    return the page's new content plus the image's box; `path` gets the picture.
    """
    x0, y0, x1, y1 = _box(rect)
    images = {k: v for k, v in page.Resources.get("/XObject", {}).items() if v.get("/Subtype") == "/Image"}
    ops = pikepdf.parse_content_stream(page)
    ctm, stack, hits = (1, 0, 0, 1, 0, 0), [], []
    for i, ins in enumerate(ops):
        if isinstance(ins, pikepdf.ContentStreamInlineImage):
            continue
        op = str(ins.operator)
        if op == "q":
            stack.append(ctm)
        elif op == "Q" and stack:
            ctm = stack.pop()
        elif op == "cm":
            ctm = _mul(tuple(float(v) for v in ins.operands), ctm)
        elif op == "Do" and str(ins.operands[0]) in images:
            a, b, c, d, e, f = ctm
            xs, ys = [e, a + e, c + e, a + c + e], [f, b + f, d + f, b + d + f]
            box = min(xs), min(ys), max(xs), max(ys)
            if box[0] >= x0 - 1 and box[1] >= y0 - 1 and box[2] <= x1 + 1 and box[3] <= y1 + 1:
                hits.append((i, ctm, str(ins.operands[0]), box))
    if len(hits) != 1:
        raise NotConvertible("could not find the drawn signature's ink" if not hits else
                             "several pictures sit inside the drawn signature; sign it normally with --place")
    i, (a, b, c, d, e, f), name, box = hits[0]
    w, h = box[2] - box[0], box[3] - box[1]
    out = pikepdf.new()
    img = out.copy_foreign(images[name])
    pg = out.add_blank_page(page_size=(w, h))
    pg.obj.Resources = pikepdf.Dictionary(XObject=pikepdf.Dictionary(Ink=img))
    pg.obj.Contents = out.make_stream(
        f"q {a:.6f} {b:.6f} {c:.6f} {d:.6f} {e - box[0]:.6f} {f - box[1]:.6f} cm /Ink Do Q".encode())
    _save(out, path)
    return pikepdf.unparse_content_stream(ops[:i] + ops[i + 1:]), box


def _save(pdf, path):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "wb") as f:
        pdf.save(f)


def _pdfkit_png(path, index, scale):
    """PNG of a page as PDFKit draws it, annotations included: what Preview showed."""
    import Quartz
    from Foundation import NSURL, NSMutableData
    doc = Quartz.PDFDocument.alloc().initWithURL_(NSURL.fileURLWithPath_(path))
    if doc is None:
        raise NotConvertible("PDFKit (Preview's reader) cannot open it")
    page = doc.pageAtIndex_(index)
    box = page.boundsForBox_(Quartz.kPDFDisplayBoxCropBox)
    W, H = int(box.size.width * scale), int(box.size.height * scale)
    ctx = Quartz.CGBitmapContextCreate(None, W, H, 8, 0, Quartz.CGColorSpaceCreateDeviceRGB(),
                                       Quartz.kCGImageAlphaPremultipliedLast)
    Quartz.CGContextSetRGBFillColor(ctx, 1, 1, 1, 1)
    Quartz.CGContextFillRect(ctx, ((0, 0), (W, H)))
    Quartz.CGContextScaleCTM(ctx, scale, scale)
    page.drawWithBox_toContext_(Quartz.kPDFDisplayBoxCropBox, ctx)
    out = NSMutableData.data()
    dest = Quartz.CGImageDestinationCreateWithData(out, "public.png", 1, None)
    Quartz.CGImageDestinationAddImage(dest, Quartz.CGBitmapContextCreateImage(ctx), None)
    Quartz.CGImageDestinationFinalize(dest)
    return bytes(out)


def _looks_the_same(original, snapshot, sig_page, rect, scale=1.0):
    """Index of the first page whose snapshot differs from Preview's view, or None."""
    from pdf_readers import _differs, render_page
    with pikepdf.open(snapshot) as pdf:
        n = len(pdf.pages)
        cb = [float(v) for v in pdf.pages[sig_page].cropbox]
    x0, y0, x1, y1 = rect
    w, h = cb[2] - cb[0], cb[3] - cb[1]
    mask = ((x0 - cb[0]) / w, (cb[3] - y1) / h, (x1 - cb[0]) / w, (cb[3] - y0) / h)
    for i in range(n):
        if _differs(_pdfkit_png(original, i, scale), render_page(snapshot, i, scale),
                    mask if i == sig_page else None):
            return i
    return None


def prepare(path):
    """Make the private snapshot and ink picture for `path`. The caller must call .cleanup()."""
    from cac_signing import verify_signatures
    folder = tempfile.mkdtemp(prefix="cac-sign-wet-")  # 0700
    snap, ink = os.path.join(folder, "snapshot.pdf"), os.path.join(folder, "ink.pdf")
    wet = Wet(None, None, None, None, folder)
    try:
        # One read: the hash, the snapshot and the Preview comparison all come from these bytes,
        # so a file swapped on disk mid-run is neither signed nor logged as the input.
        with open(path, "rb") as f:
            data = f.read()
        wet.source_sha256 = hashlib.sha256(data).hexdigest()
        wet.original = os.path.join(folder, "original.pdf")
        fd = os.open(wet.original, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "wb") as f:
            f.write(data)
        try:
            has_sigs = bool(verify_signatures(wet.original))
        except Exception:
            has_sigs = False  # pyHanko could not read it; the pikepdf checks below still apply
        if has_sigs:
            raise NotConvertible("it already carries a digital signature, which a rewrite would break")
        try:
            pdf = pikepdf.open(wet.original)
        except pikepdf.PasswordError:
            raise NotConvertible("it is password-protected")
        with pdf:
            pi, annot = _check(pdf)
            wet.ink = ink
            page = pdf.pages[pi]
            if annot.AP.N.read_bytes().strip(b" \t\r\n") in (b"", b"q Q"):  # Preview's empty marker
                content, ink_box = _ink_from_page(pdf, page, annot.Rect, ink)
                page.obj.Contents = pdf.make_stream(content)
            else:
                ink_box = _ink_pdf(annot.AP.N, annot.Rect, ink)
            rect = _box(annot.Rect)
            page.obj.Annots = pikepdf.Array([a for a in page.obj.Annots if not _drawn(a)])  # the only one (_check)
            if "/AcroForm" in pdf.Root:
                del pdf.Root["/AcroForm"]  # no fields (checked); Preview's orphan widget is gone
            pdf.flatten_annotations("print")  # same as "screen" here: _check refused any difference
            wet.snapshot = snap
            _save(pdf, snap)
        wet.page, wet.rect = pi, rect
        bad = _looks_the_same(wet.original, snap, pi, rect)
        if bad is not None:
            raise NotConvertible(f"the clean copy of page {bad + 1} does not look like what Preview shows")
        return wet
    except BaseException:
        wet.cleanup()
        raise


# ---------- a saved signature for signing without a CAC ("ink") ----------

INK_FILE = "signature-ink.pdf"  # in Application Support; a one-page PDF of the drawing, 0600


def ink_path(app_support):
    return os.path.join(app_support, INK_FILE)


def lift_ink(path, dest):
    """Save the drawn signature in a PDF signed in Preview as a one-page PDF at `dest` (0600, replaced).

    Only the drawing is taken; nothing else in the file is used or kept.
    """
    try:
        pdf = pikepdf.open(path)
    except pikepdf.PasswordError:
        raise NotConvertible("it is password-protected")
    with pdf:
        found = [(pi, a) for pi, page in enumerate(pdf.pages) for a in page.obj.get("/Annots", [])
                 if isinstance(a, pikepdf.Dictionary) and _drawn(a)]
        if len(found) != 1:
            raise NotConvertible("no drawn signature found (sign it in Preview first: Markup > Sign)" if not found
                                 else f"it has {len(found)} drawn signatures; use a file with exactly one")
        pi, annot = found[0]
        folder = os.path.dirname(os.path.abspath(dest))
        os.makedirs(folder, mode=0o700, exist_ok=True)
        tmp = os.path.join(folder, f".{INK_FILE}.{os.getpid()}.partial")
        if os.path.lexists(tmp):
            os.remove(tmp)
        try:
            if annot.AP.N.read_bytes().strip(b" \t\r\n") in (b"", b"q Q"):
                _ink_from_page(pdf, pdf.pages[pi], annot.Rect, tmp)
            else:
                _ink_pdf(annot.AP.N, annot.Rect, tmp)
            os.replace(tmp, dest)
        finally:
            if os.path.lexists(tmp):
                os.remove(tmp)
    return dest


def ink_size(path):
    """(width, height) in points of a saved ink PDF, or None if it is missing or unreadable."""
    try:
        with pikepdf.open(path) as pdf:
            if len(pdf.pages) != 1:
                return None
            x0, y0, x1, y1 = (float(v) for v in pdf.pages[0].mediabox)
            return (x1 - x0, y1 - y0) if x1 > x0 and y1 > y0 else None
    except Exception:
        return None
