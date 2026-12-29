"""
What the PDF readers see: page rendering, and whether the readers agree on a file.

Used by cac_sign_editor.py, for the review page and its pixel check, and by
cac_sign.py, as a pre-flight refusal. Three independent readers are compared: qpdf
(pikepdf), pyHanko's strict parser and Apple's CoreGraphics. Acrobat is a fourth
reader this cannot run. A file they read differently can look one way here and
another way to the recipient, so it is not signed. Nor is a file that hides on
screen something it prints: the review shows the screen view, and a printout is
what gets filed.
"""
from __future__ import annotations
import contextvars, functools, hashlib, io, os, re

import cac_sign


def _screen_view(source):
    """The PDF (a path or its bytes) with every on-screen annotation drawn into the page."""
    import pikepdf
    with pikepdf.open(io.BytesIO(source) if isinstance(source, bytes) else source) as pdf:
        pdf.flatten_annotations("screen")  # in memory only; the file is never rewritten
        buf = io.BytesIO()
        pdf.save(buf)
    return buf.getvalue()


@functools.lru_cache(maxsize=8)
def _flattened(path, *stat_key):
    """The PDF with every on-screen annotation drawn into the page, as other viewers show it."""
    return _screen_view(path)


def _cg_doc(data):
    import Quartz
    from Foundation import NSData
    provider = Quartz.CGDataProviderCreateWithCFData(NSData.dataWithBytes_length_(data, len(data)))
    return Quartz.CGPDFDocumentCreateWithProvider(provider)


def _draw(doc, index, scale, paper=(1, 1, 1)):
    """One page of a CoreGraphics document drawn on `paper` (red, green, blue), as a bitmap context."""
    import Quartz
    page = Quartz.CGPDFDocumentGetPage(doc, index + 1)
    if page is None:
        raise IndexError("no such page")
    box = Quartz.CGPDFPageGetBoxRect(page, Quartz.kCGPDFCropBox)
    w, h = box.size.width, box.size.height
    if Quartz.CGPDFPageGetRotationAngle(page) % 180:
        w, h = h, w
    W, H = int(w * scale), int(h * scale)
    ctx = Quartz.CGBitmapContextCreate(None, W, H, 8, 0, Quartz.CGColorSpaceCreateDeviceRGB(),
                                       Quartz.kCGImageAlphaPremultipliedLast)
    Quartz.CGContextSetRGBFillColor(ctx, *paper, 1)
    Quartz.CGContextFillRect(ctx, ((0, 0), (W, H)))
    Quartz.CGContextScaleCTM(ctx, scale, scale)
    Quartz.CGContextConcatCTM(ctx, Quartz.CGPDFPageGetDrawingTransform(page, Quartz.kCGPDFCropBox,
                                                                       ((0, 0), (w, h)), 0, True))
    Quartz.CGContextDrawPDFPage(ctx, page)
    return ctx


def _page_image(doc, index, scale, paper=(1, 1, 1)):
    """One page as an RGB image, without the trip through PNG that `_render` makes."""
    import Quartz
    from PIL import Image
    drawn = Quartz.CGBitmapContextCreateImage(_draw(doc, index, scale, paper))
    size = Quartz.CGImageGetWidth(drawn), Quartz.CGImageGetHeight(drawn)
    pixels = bytes(Quartz.CGDataProviderCopyData(Quartz.CGImageGetDataProvider(drawn)))
    return Image.frombytes("RGBA", size, pixels, "raw", "RGBA", Quartz.CGImageGetBytesPerRow(drawn)).convert("RGB")


def _render(doc, index, scale):
    """PNG of one page of a CoreGraphics document (page content only; CG draws no annotations)."""
    import Quartz
    from Foundation import NSMutableData
    ctx = _draw(doc, index, scale)
    out = NSMutableData.data()
    dest = Quartz.CGImageDestinationCreateWithData(out, "public.png", 1, None)
    Quartz.CGImageDestinationAddImage(dest, Quartz.CGBitmapContextCreateImage(ctx), None)
    Quartz.CGImageDestinationFinalize(dest)
    return bytes(out)


def render_page(path, index, scale=2.0):
    """PNG of one page as viewers will show it: page content plus annotation appearances."""
    return _render(_cg_doc(_flattened(path, *_stat_key(path))), index, scale)


def _stat_key(path):
    """Cache key for a file's contents. ctime can't be set back by the file's writer, unlike mtime."""
    st = os.stat(path)
    return st.st_ino, st.st_size, st.st_mtime_ns, st.st_ctime_ns


def _differs(png_a, png_b, mask=None):
    """True if two renders differ visibly (anti-aliasing noise ignored), outside `mask` (fractions)."""
    from PIL import Image, ImageChops, ImageDraw
    a = Image.open(io.BytesIO(png_a)).convert("RGB")
    b = Image.open(io.BytesIO(png_b)).convert("RGB")
    if a.size != b.size:
        return True
    diff = ImageChops.difference(a, b).convert("L").point(lambda v: 255 if v > 24 else 0)
    if mask:
        boxes = mask if isinstance(mask[0], (list, tuple)) else [mask]
        W, H = diff.size
        draw = ImageDraw.Draw(diff)
        for l, t, r, btm in boxes:
            draw.rectangle([l * W - 4, t * H - 4, r * W + 4, btm * H + 4], fill=0)
    return diff.getbbox() is not None


# ---------- do the PDF readers agree? ----------

def _plain(v):
    """A field value both parsers can be compared on: text or a name, else None (not compared)."""
    import pikepdf
    from pyhanko.pdf_utils import generic
    if isinstance(v, (pikepdf.String, generic.TextStringObject)):
        return ("s", str(v))
    if isinstance(v, (pikepdf.Name, generic.NameObject)):
        return ("n", str(v))
    return None


def _qpdf_fields(acro):
    out = {}

    def visit(node, parent, ft, v, seen):
        if node.is_indirect:
            if node.objgen in seen:
                return
            seen.add(node.objgen)
        t = node.get("/T")
        name = f"{parent}.{t}" if (parent and t is not None) else (str(t) if t is not None else parent)
        ft, v = node.get("/FT", ft), node.get("/V", v)
        kids = list(node.get("/Kids", []) or [])
        if any("/T" in k for k in kids):
            for k in kids:
                visit(k, name, ft, v, seen)
        else:
            out[name] = (str(ft), None if str(ft) == "/Sig" else _plain(v))
    for f in (acro.get("/Fields", []) if acro is not None else []) or []:
        visit(f, "", None, None, set())
    return out


def _sha(b):
    return hashlib.sha256(b).hexdigest() if b is not None else None


def _q_streams(obj):
    import pikepdf
    if isinstance(obj, pikepdf.Stream):
        return [obj]
    return [x for x in (obj or []) if isinstance(x, pikepdf.Stream)] if isinstance(obj, pikepdf.Array) else []


def _q_view(pdf):
    """qpdf's view: per page (content digest, [(subtype, rect, flags, state, appearance digest)])."""
    import pikepdf
    out = []
    for pg in pdf.pages:
        content = _sha(b"\n".join(st.read_bytes() for st in _q_streams(pg.obj.get("/Contents"))))
        annots = []
        for a in pg.obj.get("/Annots", []) or []:
            n = (a.get("/AP") or {}).get("/N")
            state = str(a.get("/AS")) if "/AS" in a else ""
            if isinstance(n, pikepdf.Dictionary) and not isinstance(n, pikepdf.Stream):
                n = n.get(state) if state else None
            ap = _sha(n.read_bytes()) if isinstance(n, pikepdf.Stream) else None
            rect = tuple(round(float(v), 2) for v in list(a.get("/Rect") or [])[:4])
            annots.append((str(a.get("/Subtype")), rect, int(a.get("/F", 0)), state, ap))
        out.append((content, annots))
    return out


def _h_view(pages):
    """pyHanko's view, same shape as _q_view."""
    from pyhanko.pdf_utils import generic
    out = []
    for pg in pages:
        c = pg["/Contents"] if "/Contents" in pg else None
        streams = [c] if isinstance(c, generic.StreamObject) else \
            [x.get_object() for x in c] if isinstance(c, generic.ArrayObject) else []
        content = _sha(b"\n".join(st.data for st in streams if isinstance(st, generic.StreamObject)))
        annots = []
        arr = pg["/Annots"] if "/Annots" in pg else []
        for i in range(len(arr)):
            a = arr[i]
            ap_dict = a["/AP"] if "/AP" in a else None
            n = ap_dict["/N"] if ap_dict is not None and "/N" in ap_dict else None
            state = str(a["/AS"]) if "/AS" in a else ""
            if isinstance(n, generic.DictionaryObject) and not isinstance(n, generic.StreamObject):
                n = n[state] if state and state in n else None
            ap = _sha(n.data) if isinstance(n, generic.StreamObject) else None
            r = a["/Rect"] if "/Rect" in a else []
            rect = tuple(round(float(r[k]), 2) for k in range(min(4, len(r))))
            annots.append((str(a["/Subtype"]) if "/Subtype" in a else "None", rect,
                           int(a["/F"]) if "/F" in a else 0, state, ap))
        out.append((content, annots))
    return out


def _cg_view(doc):
    """Apple CoreGraphics' view, same shape as _q_view."""
    import ctypes
    import Quartz

    def name(d, key):
        import warnings
        with warnings.catch_warnings():  # pyobjc warns on every raw char* it hands back
            warnings.simplefilter("ignore")
            ok, ptr = Quartz.CGPDFDictionaryGetName(d, key, None)
        return "/" + ctypes.string_at(ptr.pointerAsInteger).decode("latin-1") if ok and ptr else None

    def data(stream):
        dat, _fmt = Quartz.CGPDFStreamCopyData(stream, None)
        return bytes(dat) if dat is not None else b""

    out = []
    for i in range(Quartz.CGPDFDocumentGetNumberOfPages(doc)):
        d = Quartz.CGPDFPageGetDictionary(Quartz.CGPDFDocumentGetPage(doc, i + 1))
        ok, st = Quartz.CGPDFDictionaryGetStream(d, b"Contents", None)
        if ok:
            content = _sha(data(st))
        else:
            ok, arr = Quartz.CGPDFDictionaryGetArray(d, b"Contents", None)
            parts = []
            for j in range(Quartz.CGPDFArrayGetCount(arr) if ok else 0):
                oks, st = Quartz.CGPDFArrayGetStream(arr, j, None)
                if oks:
                    parts.append(data(st))
            content = _sha(b"\n".join(parts))
        annots = []
        ok, arr = Quartz.CGPDFDictionaryGetArray(d, b"Annots", None)
        for j in range(Quartz.CGPDFArrayGetCount(arr) if ok else 0):
            oka, a = Quartz.CGPDFArrayGetDictionary(arr, j, None)
            if not oka:
                annots.append(None)
                continue
            okr, r = Quartz.CGPDFDictionaryGetArray(a, b"Rect", None)
            rect = tuple(round(float(Quartz.CGPDFArrayGetNumber(r, k, None)[1]), 2)
                         for k in range(min(4, Quartz.CGPDFArrayGetCount(r) if okr else 0)))
            okf, flags = Quartz.CGPDFDictionaryGetInteger(a, b"F", None)
            state = name(a, b"AS") or ""
            ap = None
            okap, apd = Quartz.CGPDFDictionaryGetDictionary(a, b"AP", None)
            if okap:
                okn, st = Quartz.CGPDFDictionaryGetStream(apd, b"N", None)
                if okn:
                    ap = _sha(data(st))
                elif state:
                    okd, nd = Quartz.CGPDFDictionaryGetDictionary(apd, b"N", None)
                    if okd:
                        oks, st = Quartz.CGPDFDictionaryGetStream(nd, state[1:].encode("latin-1"), None)
                        ap = _sha(data(st)) if oks else None
            annots.append((name(a, b"Subtype") or "None", rect, int(flags) if okf else 0, state, ap))
        out.append((content, annots))
    return out


def _views_agree(left, right, rect_tol=0.02):
    """Return True if two per-page (content_hash, annots) reader views agree.

    Page content digests, annotation counts, subtypes, flags, appearance states, and
    appearance digests must match identically. Annotation /Rect coordinates allow a tiny
    sub-pixel tolerance (default 0.02 pt) so IEEE-754 1-ULP differences on `.xx5`
    coordinates (e.g. pikepdf vs CoreGraphics) do not cross a 2-decimal rounding cliff.
    """
    if len(left) != len(right):
        return False
    for (lc, la), (rc, ra) in zip(left, right):
        if lc != rc or len(la) != len(ra):
            return False
        for a, b in zip(la, ra):
            if a == b:
                continue
            if a is None or b is None:
                return False
            if a[0] != b[0] or a[2] != b[2] or a[3] != b[3] or a[4] != b[4]:
                return False
            if len(a[1]) != len(b[1]):
                return False
            if any(abs(x - y) > rect_tol for x, y in zip(a[1], b[1])):
                return False
    return True


def _pyhanko_pages(reader):
    out = []

    def visit(node):
        obj = node.get_object() if hasattr(node, "get_object") else node
        if "/Kids" in obj:
            kids = obj["/Kids"]
            for i in range(len(kids)):
                visit(kids.raw_get(i))
        else:
            out.append(obj)
    visit(reader.root.raw_get("/Pages"))
    return out


def _orphan_widgets(pdf):
    """Form-field boxes on no page's /Annots: (count pointing at a page via /P, count not). pikepdf document.

    The review draws a page's /Annots; a viewer that builds fields from /AcroForm may still
    place a widget that names its page in /P. Leftovers of flattened forms carry no /P.
    """
    import pikepdf
    on_pages = {a.objgen for pg in pdf.pages for a in (pg.obj.get("/Annots", []) or []) if a.is_indirect}
    acro = pdf.Root.get("/AcroForm")
    seen, counts = set(), [0, 0]

    def visit(node, depth):
        # Deeper than any real form, or not a dictionary at all: count it as one that may show, so it is refused.
        if depth > 32 or not isinstance(node, pikepdf.Dictionary):
            counts[0] += 1
            return
        if node.is_indirect:
            if node.objgen in seen:
                return
            seen.add(node.objgen)
        if "/Rect" in node and not (node.is_indirect and node.objgen in on_pages):
            counts[0 if "/P" in node else 1] += 1
        for kid in node.get("/Kids", []) or []:
            visit(kid, depth + 1)
    for f in (acro.get("/Fields", []) if acro is not None else []) or []:
        visit(f, 0)
    return tuple(counts)


def _screen_only_boxes(pdf):
    """{page index: [rect, ...]} of annotations drawn on screen but not printed (no Print flag, not Hidden or
    NoView, with a normal appearance). Harmless over an empty area (a Print or Reset button); over anything
    that prints, they hide it from the review while the printout shows it."""
    import pikepdf
    out = {}
    for i, pg in enumerate(pdf.pages):
        for a in pg.obj.get("/Annots", []) or []:
            if not isinstance(a, pikepdf.Dictionary):
                continue
            flags = int(a.get("/F", 0))
            ap = a.get("/AP")
            if flags & (2 | 32) or flags & 4 or not isinstance(ap, pikepdf.Dictionary) or "/N" not in ap:
                continue
            r = [float(v) for v in list(a.get("/Rect") or [])[:4]]
            if len(r) == 4:
                out.setdefault(i, []).append((min(r[0], r[2]), min(r[1], r[3]), max(r[0], r[2]), max(r[1], r[3])))
    return out


def _boxes_in_render(cg, index, rects, scale):
    """PDF-space rects on page `index` -> pixel boxes (left, top, right, bottom) in `_render`'s image."""
    import Quartz
    page = Quartz.CGPDFDocumentGetPage(cg, index + 1)
    box = Quartz.CGPDFPageGetBoxRect(page, Quartz.kCGPDFCropBox)
    w, h = box.size.width, box.size.height
    if Quartz.CGPDFPageGetRotationAngle(page) % 180:
        w, h = h, w
    t = Quartz.CGPDFPageGetDrawingTransform(page, Quartz.kCGPDFCropBox, ((0, 0), (w, h)), 0, True)
    H = int(h * scale)
    out = []
    for x1, y1, x2, y2 in rects:
        pts = [Quartz.CGPointApplyAffineTransform((x, y), t) for x in (x1, x2) for y in (y1, y2)]
        xs, ys = [p.x * scale for p in pts], [H - p.y * scale for p in pts]
        out.append((min(xs), min(ys), max(xs), max(ys)))
    return out


def _covered_print(print_doc, boxes_by_page, scale=2.0, inset=1):
    """How many screen-only boxes sit over something in the printed view (any non-uniform pixels).

    Per colour channel, so text in a colour as bright as its background still counts. A 1 px inset
    keeps out anti-aliasing from content that merely touches the box edge."""
    from PIL import Image
    covered = 0
    for i, rects in boxes_by_page.items():
        img = Image.open(io.BytesIO(_render(print_doc, i, scale))).convert("RGB")
        for l, t, r, b in _boxes_in_render(print_doc, i, rects, scale):
            l, t = max(int(l) + inset, 0), max(int(t) + inset, 0)
            r, b = min(int(r) - inset, img.width), min(int(b) - inset, img.height)
            if r > l and b > t:
                spread = max(hi - lo for lo, hi in img.crop((l, t, r, b)).getextrema())
                covered += spread > 6  # vector renders are flat; any visible mark under the box counts
    return covered


def _misplaced_annotations(pdf):
    """Annotations on a page other than the one their /P names, on several pages, or not dictionaries at
    all. Viewers that place by /Annots (as the review does) and viewers that place by /P (or by a form's
    fields) would draw them in different places. Every kind counts, direct or indirect; none of 177 real
    PDFs has one."""
    import pikepdf
    page_of = {pg.obj.objgen: i for i, pg in enumerate(pdf.pages)}
    where, named, bad = {}, {}, 0
    for i, pg in enumerate(pdf.pages):
        for j, a in enumerate(pg.obj.get("/Annots", []) or []):
            if not isinstance(a, pikepdf.Dictionary):
                bad += 1
                continue
            key = a.objgen if a.is_indirect else ("direct", i, j)
            where.setdefault(key, set()).add(i)
            if "/P" in a:
                named[key] = page_of.get(a.P.objgen) if a.P.is_indirect else None
    for key, pages in where.items():
        bad += len(pages) > 1 or (key in named and named[key] not in pages)
    return bad


# Annotation types a viewer draws from their own data (text, colours, points) when they carry no appearance.
_DRAWN_WITHOUT_AP = {"/FreeText", "/Square", "/Circle", "/Line", "/Polygon", "/PolyLine", "/Ink", "/Highlight",
                     "/Underline", "/Squiggly", "/StrikeOut", "/Stamp", "/Caret", "/Text", "/FileAttachment",
                     "/Sound", "/Redact", "/Watermark"}


def _undrawn_problems(pdf):
    """Visible things another viewer draws but the review cannot, because they carry no appearance of their
    own: markup with no /AP /N, field values with no drawing, and comments set to open by default.
    None of 177 real PDFs has one."""
    import pikepdf
    markup = values = opened = 0
    for pg in pdf.pages:
        for a in pg.obj.get("/Annots", []) or []:
            if not isinstance(a, pikepdf.Dictionary) or int(a.get("/F", 0)) & (2 | 32):
                continue
            sub = str(a.get("/Subtype", ""))
            ap = a.get("/AP")
            drawn = isinstance(ap, pikepdf.Dictionary) and "/N" in ap
            popup = a.get("/Popup")
            if bool(a.get("/Open", False)) or (isinstance(popup, pikepdf.Dictionary) and bool(popup.get("/Open", False))):
                opened += 1  # a note or its popup shown open: its text is on screen in other viewers
            if sub == "/Widget" and not drawn:
                node, v, seen = a, None, set()
                while True:  # the value may be inherited from a parent field
                    if not isinstance(node, pikepdf.Dictionary) or (node.is_indirect and node.objgen in seen) \
                            or len(seen) > 64:
                        v = "unresolvable"  # a cycle or a broken chain: fail closed
                        break
                    if node.is_indirect:
                        seen.add(node.objgen)
                    if "/V" in node:
                        v = node.V
                        break
                    if "/Parent" not in node:
                        break
                    node = node.Parent
                values += v is not None and str(v) not in ("", "/Off")
            elif sub in _DRAWN_WITHOUT_AP and not drawn:
                markup += 1
    out = []
    if markup:
        out.append(f"{markup} annotation(s) have no drawing of their own, so other viewers draw them and this "
                   "review can't")
    if values:
        out.append(f"{values} form field(s) have a value but no drawing of it, so other viewers show a value "
                   "this review can't")
    if opened:
        out.append(f"{opened} comment(s) open by default in other viewers, and this review can't show their text")
    return out


def _optional_content(pdf):
    """Every layer (OCG) the pages or the layer table can reach, and how many layer slots hold something
    that isn't a dictionary. Returns (groups, odd).

    A breadth-first walk over every key (no key is skipped, no depth cap; the seen set bounds it). An
    object counts as a layer by where it is referenced, not only by /Type: the layer table's /OCGs,
    any /OC value, any entry of a /Properties map, and the members of an OCMD (/OCGs, /VE). The table
    can leave groups out and a page can define one inline, so neither is trusted alone. Undeclared
    leftovers that nothing reaches (Acrobat edits leave some) draw nothing and are ignored.
    """
    import collections
    import pikepdf
    groups, seen, odd = [], set(), 0
    queue = collections.deque()  # (object, role): role is None, "group", "list" (of groups) or "map" (of groups)
    for pg in pdf.pages:
        queue.append((pg.obj, None))
    oc = pdf.Root.get("/OCProperties")
    if isinstance(oc, pikepdf.Dictionary):
        queue.append((oc, None))
        queue.append((oc.get("/OCGs", pikepdf.Array()), "list"))
    while queue:
        x, role = queue.popleft()
        if not isinstance(x, pikepdf.Object):
            odd += role == "group"  # a number or bool where a layer should be
            continue
        if x.is_indirect:
            if (x.objgen, role) in seen:
                continue
            seen.add((x.objgen, role))
        if isinstance(x, pikepdf.Array):
            for v in x:
                queue.append((v, "group" if role in ("list", "group") else None) if not isinstance(v, pikepdf.Array)
                             else (v, "list" if role in ("list", "group") else None))
            continue
        if not isinstance(x, (pikepdf.Dictionary, pikepdf.Stream)):
            odd += role == "group" and not isinstance(x, pikepdf.Name)  # names in /VE expressions are operators
            continue
        kind = str(x.get("/Type", ""))
        if role == "map":
            for k in list(x.keys()):
                queue.append((x.get(k), "group"))
            continue
        if kind == "/OCMD":
            # CoreGraphics, the review's renderer, doesn't resolve visibility expressions or policies the way
            # the spec (and Acrobat) does; only the default "any member on" is safe to trust. Real OCMDs use it.
            odd += "/VE" in x or str(x.get("/P", "/AnyOn")) != "/AnyOn"
            queue.append((x.get("/OCGs", pikepdf.Array()), "list"))
            queue.append((x.get("/VE", pikepdf.Array()), "list"))
        elif role in ("group", "list") or kind == "/OCG" or "/Usage" in x:  # /OCGs may be one dictionary
            groups.append(x)
        for k in list(x.keys()):
            name = str(k)
            child = "group" if name == "/OC" else "map" if name == "/Properties" else None
            queue.append((x.get(k), child))
    return groups, odd


def _layer_problems(pdf):
    """Layers that can make the review differ from what other viewers show or print."""
    import pikepdf
    groups, odd = _optional_content(pdf)
    oc = pdf.Root.get("/OCProperties")
    if not groups and not odd and oc is None:
        return []
    informational = {"/CreatorInfo", "/Language", "/Export", "/User", "/PageElement"}

    def viewed(intent):  # an intent (name or array) that includes /View, which every viewer applies
        names = [intent] if isinstance(intent, pikepdf.Name) else list(intent or [])
        return intent is None or "/View" in [str(n) for n in names]
    d = oc.get("/D") if isinstance(oc, pikepdf.Dictionary) else None
    d = d if isinstance(d, pikepdf.Dictionary) else pikepdf.Dictionary()
    # Judged on what a group does, not on whether the layer table lists it: Acrobat's Headers/Footers
    # leave per-page groups out of /OCGs (3 real forms), and a group outside the table or with no table at
    # all is still checked here because the walk starts from the pages.
    bad = odd or any(isinstance(g.get("/Usage"), pikepdf.Dictionary) and any(str(k) not in informational for k in g.Usage.keys())
              or ("/Usage" in g and not isinstance(g.get("/Usage"), pikepdf.Dictionary))
              or not viewed(g.get("/Intent")) for g in groups)
    bad = bad or len(d.get("/OFF", []) or []) or str(d.get("/BaseState", "/ON")) != "/ON" \
        or len(d.get("/AS", []) or []) or not viewed(d.get("/Intent")) \
        or any(len(rb) > 1 for rb in (d.get("/RBGroups", []) or []) if isinstance(rb, pikepdf.Array)) \
        or (isinstance(oc, pikepdf.Dictionary) and len(oc.get("/Configs", []) or []))  # none of 177 real PDFs
    return ["it has layers (optional content) that are switched off, or that show differently on screen "
            "and in print"] if bad else []


def _screen_print_problems(pdf):
    """What the screen view (and so the review) leaves out but a printout shows. pikepdf document."""
    import pikepdf
    out, hidden_print = [], 0
    out += _undrawn_problems(pdf)
    placed, _ = _orphan_widgets(pdf)
    if placed:
        out.append(f"{placed} form field box(es) name a page but are missing from it, so viewers disagree on "
                   "whether they show")
    misplaced = _misplaced_annotations(pdf)
    if misplaced:
        out.append(f"{misplaced} annotation(s) or form box(es) sit on a different page from the one they name, "
                   "or on several pages, so viewers disagree on where they show")
    for pg in pdf.pages:
        for a in pg.obj.get("/Annots", []) or []:
            flags = int(a.get("/F", 0))
            if flags & (2 | 32) and flags & 4:  # Hidden or NoView, yet Print
                hidden_print += 1
    if hidden_print:
        out.append(f"{hidden_print} annotation(s) are hidden on screen but print, so this review cannot show them")
    out += _layer_problems(pdf)
    return out


# ---------- a deletion mark for an object that never existed ----------

_IGNORED_MARKS = contextvars.ContextVar("cac_sign_ignored_marks", default=frozenset())


def _phantom_marks(reader):
    """Object numbers an update marks deleted (next generation 0) although the file never has them.

    Acrobat's incremental saves leave these behind. pyHanko's strict parser refuses every one, because
    the spec doesn't say what a later reuse would mean. Only a number no revision defines and nothing
    refers to is returned: every reader sees the same nothing there.
    """
    from pyhanko.pdf_utils import generic
    sections = []
    for rev in range(reader.xrefs.total_revisions):
        data = reader.xrefs.get_xref_data(rev)
        sections.append([data] + ([data.hybrid.xref_data] if data.hybrid is not None else []))
    marked = {n for parts in sections[1:] for d in parts for n, gen in d.freed.items() if gen == 0}
    marked -= {n for parts in sections for d in parts for n in (*d.standard_xrefs, *d.xrefs_in_objstm)}
    if not marked:
        return frozenset()
    used = set()

    def visit(obj):
        if isinstance(obj, generic.IndirectObject):
            used.add(obj.idnum)
        elif isinstance(obj, dict):
            for k in obj:
                visit(obj.raw_get(k))
        elif isinstance(obj, list):
            for i in range(len(obj)):
                visit(obj.raw_get(i))
    for rev, parts in enumerate(sections):
        visit(reader.trailer.flatten(rev))
        for d in parts:
            for num, gen in [(n, g) for n, (g, _) in d.standard_xrefs.items()] + [(n, 0) for n in d.xrefs_in_objstm]:
                visit(reader.get_object(generic.Reference(num, gen, reader), revision=rev))
    return frozenset(marked - used)


def _install_mark_filter():
    """Let pyHanko's strict check skip the marks in _IGNORED_MARKS (none, unless _strict_reader sets some)."""
    from pyhanko.pdf_utils import xref
    check = xref._check_freed_refs
    if getattr(check, "cac_sign", False):
        return

    def filtered(ix, section, all_sections):
        freed, ignore = section.xref_data.freed, _IGNORED_MARKS.get()
        skipped = {n: gen for n, gen in freed.items() if ix > 0 and gen == 0 and n in ignore}
        for n in skipped:
            del freed[n]
        try:
            check(ix, section, all_sections)
        finally:
            freed.update(skipped)
    filtered.cac_sign = True
    xref._check_freed_refs = filtered


def _strict_reader(data):
    """(pyHanko's strict reader, phantom deletion marks it was told to skip). Every other rule stays on."""
    from pyhanko.pdf_utils.misc import PdfStrictReadError
    from pyhanko.pdf_utils.reader import PdfFileReader
    try:
        return PdfFileReader(io.BytesIO(data), strict=True), frozenset()
    except PdfStrictReadError as e:
        if "free xref with next generation 0" not in str(e):
            raise
        marks = _phantom_marks(PdfFileReader(io.BytesIO(data), strict=False))
        if not marks:
            raise
        _install_mark_filter()
        token = _IGNORED_MARKS.set(marks)
        try:
            return PdfFileReader(io.BytesIO(data), strict=True), marks
        finally:
            _IGNORED_MARKS.reset(token)


# ---------- what changed after someone signed ----------

def _short(v):
    v = " ".join(str(v).split())
    return v if len(v) <= 40 else v[:39] + "\u2026"


def changed_since_signed(path):
    """Per earlier signature, the boxes whose value is no longer what that person signed.

    [{"field", "signer", "when", "changed": [(name, then, now)], "filled": [name]}]. `filled` boxes were
    blank when they signed. The signature still verifies either way: PDF lets boxes be filled in later.
    """
    from pyhanko.pdf_utils.reader import PdfFileReader
    blank, out = (None, "", "/Off"), []

    def values(root):
        acro = cac_sign._get(root, "/AcroForm")
        fields = cac_sign.walk_fields(acro) if acro is not None else {}
        return {n: ("" if f.value in blank else str(f.value)) for n, f in fields.items()
                if f.kind not in ("signature", "button")}
    with open(path, "rb") as f:
        r = PdfFileReader(f, strict=False)
        sigs = [s for s in r.embedded_signatures if s.signed_revision < r.xrefs.total_revisions - 1]
        if not sigs:
            return out
        info = {s["field"]: s for s in cac_sign.verify_signatures(path)}
        now = values(r.root)
        for s in sigs:
            then = values(r.get_historical_root(s.signed_revision))
            diff = [(n, then.get(n, ""), v) for n, v in now.items() if v != then.get(n, "")]
            if diff:
                who = info.get(s.field_name, {})
                out.append({"field": s.field_name, "when": who.get("when", "?"),
                            "signer": re.sub(r"\.\d{10}$", "", str(who.get("signer", "?"))),
                            "changed": [d for d in diff if d[1]], "filled": [d[0] for d in diff if not d[1]]})
    return out


def _signed_change_warnings(path):
    out = []
    for s in changed_since_signed(path):
        if s["changed"]:
            what = "; ".join(f'"{n}" was "{_short(a)}", now ' + (f'"{_short(b)}"' if b else "blank")
                             for n, a, b in s["changed"][:6])
            more = len(s["changed"]) - 6
            out.append(f'Changed after {s["signer"]} signed ({s["when"]}): {what}' +
                       (f"; and {more} more" if more > 0 else "") +
                       ". That signature covers the earlier values, not these.")
    return out


def signed_change_notes(path):
    """Boxes that were blank when an earlier signer signed and are filled now: ordinary, but worth seeing."""
    try:
        return [f'Filled in after {s["signer"]} signed ({s["when"]}): ' + ", ".join(s["filled"][:8]) +
                (f" and {len(s['filled']) - 8} more" if len(s["filled"]) > 8 else "") + "."
                for s in changed_since_signed(path) if s["filled"]]
    except Exception:
        return []  # viewer_warnings already says the comparison could not be made


# ---------- words the page hides ----------

_WORD = re.compile(r"[^\W_]+")
_PAINTS = {"f", "F", "f*", "B", "B*", "b", "b*", "S", "s"}  # fill or outline a shape
_PAPERS = (255, 0, 255), (0, 255, 0)  # two unlike papers: no colour of ink can match both, white included
_COVERED = "Words are hidden under something drawn on the page"


def _words_only(data, pages):
    """The PDF with every shape, line, picture and shading taken off `pages` (in memory), leaving the words."""
    import pikepdf
    with pikepdf.open(io.BytesIO(data)) as pdf:
        done = set()

        def words(stream, resources, depth=0):
            kept = []
            forms = resources.get("/XObject", {}) if resources is not None else {}
            for ins in pikepdf.parse_content_stream(stream):
                op = str(ins.operator)
                if op in _PAINTS:  # end the path without painting it, so a clip set with it still applies
                    ins = pikepdf.ContentStreamInstruction([], pikepdf.Operator("n"))
                elif op in ("sh", "INLINE IMAGE"):
                    continue
                elif op == "Do":
                    x = forms.get(str(ins.operands[0]))
                    if x is None or str(x.get("/Subtype")) != "/Form":
                        continue
                    if x.objgen not in done:
                        done.add(x.objgen)
                        if depth > 32:
                            raise ValueError("drawings nested too deeply")
                        x.write(words(x, x.get("/Resources", resources), depth + 1))
                kept.append(ins)
            return pikepdf.unparse_content_stream(kept)
        for i in pages:
            page = pdf.pages[i]
            page.obj.Contents = pdf.make_stream(words(page, page.resources))
        out = io.BytesIO()
        pdf.save(out)
    return out.getvalue()


def _ink(images, box):
    """The colour drawn inside `box` on pages of `_PAPERS`, or None if nothing is."""
    for paper, image in zip(_PAPERS, images):
        def off(colour):
            return sum(abs(a - b) for a, b in zip(colour, paper))
        ink = max((c for _, c in _cut(image, box).getcolors(1 << 24)), key=off)
        if off(ink) > 90:
            return ink
    return None


def _cut(image, box):
    l, t, r, b = box
    l, t, r, b = max(int(l), 0), max(int(t), 0), min(int(r) + 1, image.width), min(int(b) + 1, image.height)
    return image.crop((l, t, r, b)) if r > l and b > t else None


def _word_middle(x, y, w, h):
    """The band of a word that every letter and digit crosses. The full box is no good: a cover is often a
    little shorter than the line, which leaves a strip of paper above it."""
    if h > 1.8 * w and h > 12:  # words running up the page
        return x + 0.35 * w, y, x + 0.65 * w, y + h
    return x, y + 0.32 * h, x + w, y + 0.58 * h


def _placed_words(page, text):
    """[(match in `text`, PDF-space rect of its middle)] for the words PDFKit finds on a page. Leaves out words
    under 4 pt high (form software tags) and off the visible page (the crop-box warning covers those)."""
    import Quartz
    crop = page.boundsForBox_(Quartz.kPDFDisplayBoxCropBox)
    out, start, seen = [], 0, 0
    for m in _WORD.finditer(text):
        start += len(text[seen:m.start()].encode("utf-16-le")) // 2  # NSString counts UTF-16 units
        seen = m.start()
        sel = page.selectionForRange_((start, len(m.group().encode("utf-16-le")) // 2))
        if sel is None:
            continue
        b = sel.boundsForPage_(page)
        if b.size.width > 0 and b.size.height >= 4 and Quartz.CGRectIntersectsRect(b, crop):
            out.append((m, _word_middle(b.origin.x, b.origin.y, b.size.width, b.size.height)))
    return out


@functools.lru_cache(maxsize=4)
def _covered_words(source, scale=2.0):
    """{page index: [text]} of words in the file (its bytes) that something drawn on the page hides.

    A word is a suspect when the page shows one flat colour where its letters should be. It counts when the
    same words, drawn alone, do have ink there, in a colour that would show against that flat colour: so
    something is on top. Words in the colour of the paper are left out (form software and e-signing services
    leave tags like that), and so are a scan's invisible text layer and words cut off by their own box.
    Known gap: a patterned cover is not one flat colour, so it is not caught."""
    import Quartz
    from Foundation import NSData
    view = _screen_view(source)
    cg = _cg_doc(view)
    doc = Quartz.PDFDocument.alloc().initWithData_(NSData.dataWithBytes_length_(view, len(view)))
    if cg is None or doc is None:
        raise ValueError("Apple's PDF reader could not open it")
    texts, suspects, out = {}, {}, {}
    for i in range(doc.pageCount()):
        page = doc.pageAtIndex_(i)
        texts[i] = str(page.string() or "")
        words = _placed_words(page, texts[i])
        if not words:
            continue
        image = _page_image(cg, i, scale)
        for (m, _), box in zip(words, _boxes_in_render(cg, i, [r for _, r in words], scale)):
            middle = _cut(image, box)
            if middle is None:
                continue
            shades = middle.getextrema()
            if max(hi - lo for lo, hi in shades) <= 6:
                suspects.setdefault(i, []).append((m, box, [lo for lo, _ in shades]))
    if not suspects:
        return out
    alone = _cg_doc(_words_only(view, suspects))
    for i, words in suspects.items():
        images, spans = [_page_image(alone, i, scale, [v / 255 for v in paper]) for paper in _PAPERS], []
        for m, box, shown in words:
            ink = _ink(images, box)
            if ink is None:
                continue  # nothing is drawn there: an invisible text layer, or words cut off by their box
            # Same colour as what is there: tag text on white paper, but black words under a black box.
            if max(abs(a - b) for a, b in zip(ink, shown)) <= 48 and min(shown) >= 207:
                continue
            if spans and not _WORD.search(texts[i][spans[-1][1]:m.start()]):
                spans[-1][1] = m.end()
            else:
                spans.append([m.start(), m.end()])
        found = [" ".join(texts[i][a:b].split()) for a, b in spans]
        found = [f for f in found if sum(c.isalnum() for c in f) > 1]
        if found:
            out[i] = found
    return out


def _mask_ids(text):
    """SSN- and DoD-ID-length numbers cut to their last four: a warning can end up in a log or an agent's view."""
    def last4(m):
        keep = len(re.sub(r"\D", "", m.group())) - 4
        return re.sub(r"\d", lambda d, n=iter(range(99)): "\u2022" if next(n) < keep else d.group(), m.group())
    return re.sub(r"\d(?:[ ./\u2010-\u2015-]?\d){8,}", last4, text)


def unquoted(warnings):
    """The same warnings for an agent or a log: hidden words may be exactly what someone meant to remove."""
    return [_COVERED + ". Open the file in CACSign to see them." if w.startswith(_COVERED) else w for w in warnings]


def _covered_word_warnings(path):
    try:
        import Quartz  # noqa: F401
    except ImportError:  # not a Mac: nothing here can draw the page
        return []
    with open(path, "rb") as f:
        hidden = _covered_words(f.read())
    if not hidden:
        return []
    quotes = [(i, _short(_mask_ids(text))) for i, found in sorted(hidden.items()) for text in found]
    more = len(quotes) - 4
    return [_COVERED + ": " +
            "; ".join(f'"{text}" (page {i + 1})' for i, text in quotes[:4]) +
            (f"; and {more} more" if more > 0 else "") +
            ". You can't see them here, but they are in what you sign, and anyone can copy them out of the file."]


def viewer_warnings(path):
    """Things other viewers may show differently, in a file that is otherwise consistent.

    These do not block signing; the signer has to have seen them first. The review page
    makes them tick to acknowledge, and the CLI and the quick Quick Action print them in
    the plan the signer confirms.
    """
    import pikepdf
    out, scripted = [], 0
    with pikepdf.open(path) as pdf:
        root = pdf.Root
        acro = root.get("/AcroForm")
        if acro is not None and bool(acro.get("/NeedAppearances", False)):
            out.append("This form asks viewers to redraw its fields, so other viewers may show values "
                       "differently from what you see here. Compare the values listed with the page.")
        doc_js = "/OpenAction" in root or "/AA" in root or ("/Names" in root and "/JavaScript" in root.Names)
        seen = set()

        def visit(node):
            nonlocal scripted
            if node.is_indirect:
                if node.objgen in seen:
                    return
                seen.add(node.objgen)
            if "/AA" in node or ("/A" in node and str(node.A.get("/S")) == "/JavaScript"):
                scripted += 1
            for kid in node.get("/Kids", []) or []:
                visit(kid)
        for f in (acro.get("/Fields", []) if acro is not None else []) or []:
            visit(f)
        if doc_js or scripted:
            out.append("This PDF contains Acrobat scripts" + (f" on {scripted} field(s)" if scripted else "") +
                       "; Acrobat may reformat or recalculate values when it opens the file.")
        comments = sum(1 for pg in pdf.pages for a in (pg.obj.get("/Annots", []) or [])
                       if isinstance(a, pikepdf.Dictionary) and not int(a.get("/F", 0)) & (2 | 32)
                       and str(a.get("/Subtype", "")) not in ("/Link", "/Widget", "/Popup", "/FreeText")
                       and (len(str(a.get("/Contents", ""))) or len(str(a.get("/RC", "")))))
        if comments:
            out.append(f"{comments} comment(s) carry text this review doesn't show (other viewers open it on "
                       "a click). Open them in Acrobat if they could matter.")
        if _optional_content(pdf)[0]:
            out.append("This PDF has layers. Other viewers can resolve layers differently from this review, "
                       "or let readers switch them off, and either can show something a layer covers here. "
                       "Check the file in Acrobat before signing.")
        _, unplaced = _orphan_widgets(pdf)
        if unplaced:
            out.append(f"{unplaced} form field(s) are on no page: this review can't show them, and common "
                       "viewers don't either. Check the file in Acrobat if they could matter.")
        cropped = [i + 1 for i, pg in enumerate(pdf.pages)
                   if [round(float(v), 1) for v in pg.cropbox] != [round(float(v), 1) for v in pg.mediabox]]
        if cropped:
            out.append(f"Part of page {', '.join(map(str, cropped[:5]))} lies outside the area viewers show "
                       "(its crop box), so anything there is not shown here but is in what you sign.")
    try:
        with open(path, "rb") as f:
            marks = _strict_reader(f.read())[1]
    except Exception:
        marks = ()  # reader_problems refuses the file and says why
    if marks:
        out.append(f"This file marks object {', '.join(map(str, sorted(marks)[:5]))} as deleted, but never had it. "
                   "Acrobat can leave this behind when it saves. Nothing on the page uses it.")
    try:
        out += _signed_change_warnings(path)
    except Exception as e:
        out.append(f"Could not compare this form with what earlier signers signed ({type(e).__name__}).")
    try:
        out += _covered_word_warnings(path)
    except Exception as e:
        out.append(f"Could not check this file for words hidden under something ({type(e).__name__}).")
    return out


@functools.lru_cache(maxsize=8)
def _reader_problems(path, *stat_key):
    import pikepdf
    try:
        import Quartz
    except ImportError:  # not a Mac: no CoreGraphics to compare against
        Quartz = None
    with open(path, "rb") as f:
        data = f.read()
    problems = []
    hybrid = b"/XRefStm" in data  # belt; the parsed checks below are the braces
    with pikepdf.open(io.BytesIO(data)) as pdf:
        syntax = pdf.check_pdf_syntax()
        hybrid = hybrid or "/XRefStm" in pdf.trailer
        q_pages = len(pdf.pages)
        q_annots = [[tuple(a.objgen) for a in (pg.obj.get("/Annots", []) or []) if a.is_indirect] for pg in pdf.pages]
        q_view = _q_view(pdf)
        acro = pdf.Root.get("/AcroForm")
        if acro is not None and "/XFA" in acro:
            problems.append("it is an XFA (LiveCycle) form: Acrobat shows its own XFA layer, which this page "
                            "cannot show or fill")
        q_fields = _qpdf_fields(acro)
        problems += _screen_print_problems(pdf)
        screen_only = _screen_only_boxes(pdf)
        if screen_only and acro is not None and bool(acro.get("/NeedAppearances", False)):
            # viewers redraw the fields, so the print view rendered here may be missing what they print
            problems.append("it has boxes shown on screen but not printed, on a form that asks viewers to redraw "
                            "its fields, so what they cover can't be checked")
            screen_only = {}
        if screen_only:
            with pikepdf.open(io.BytesIO(data)) as printed:
                printed.flatten_annotations("print")  # in memory only: what a printout shows
                pbuf = io.BytesIO()
                printed.save(pbuf)
                print_view = pbuf.getvalue()
        buf = io.BytesIO()
        pdf.save(buf)
        resaved = buf.getvalue()
        warnings = list(pdf.get_warnings())
    if warnings or syntax:
        problems.append("qpdf had to repair it or found errors (" + "; ".join(warnings + syntax)[:240] + ")")
    try:
        r = _strict_reader(data)[0]
        pages = _pyhanko_pages(r)
        h_annots = []
        for pg in pages:
            arr = pg["/Annots"] if "/Annots" in pg else []
            h_annots.append([(arr.raw_get(i).idnum, arr.raw_get(i).generation) for i in range(len(arr))
                             if hasattr(arr.raw_get(i), "idnum")])
        h_fields = {}
        if "/AcroForm" in r.root:
            for n, fld in cac_sign.walk_fields(r.root["/AcroForm"]).items():
                h_fields[n] = (fld.ft, None if fld.ft == "/Sig" else _plain(cac_sign._get(fld.obj, "/V", fld.inh.get("/V"))))
        _ = r.embedded_signatures
        hybrid = hybrid or bool(r.xrefs.hybrid_xrefs_present)
    except Exception as e:
        problems.append(f"pyHanko's strict parser rejects it ({type(e).__name__}: {str(e)[:160]})")
        return problems
    h_view = _h_view(pages)  # outside the try: a bug here must surface, not pose as a rejection
    if hybrid:
        problems.append("it uses hybrid cross-reference tables, which readers resolve differently")
    if len(pages) != q_pages:
        problems.append(f"qpdf sees {q_pages} page(s) but pyHanko sees {len(pages)}")
    elif h_annots != q_annots or not _views_agree(h_view, q_view):
        problems.append("qpdf and pyHanko disagree on the page content or the annotations (fields, stamps)")
    if h_fields != q_fields:
        odd = sorted(set(h_fields) ^ set(q_fields)) or [n for n in h_fields if h_fields[n] != q_fields.get(n)]
        problems.append(f"qpdf and pyHanko disagree on the form fields (e.g. {str(odd[:3])[:120]})")
    if Quartz is None:
        if screen_only:
            problems.append("it has boxes shown on screen but not printed, which can only be checked on a Mac")
        return problems
    if screen_only:
        n = _covered_print(_cg_doc(print_view), screen_only)
        if n:
            problems.append(f"{n} box(es) shown on screen but not printed cover something that prints, so this "
                            "review would hide it")
    cg = _cg_doc(data)
    if cg is None or Quartz.CGPDFDocumentGetNumberOfPages(cg) != q_pages:
        problems.append("Apple's PDF reader and qpdf disagree on the pages")
    elif not _views_agree(_cg_view(cg), q_view):
        problems.append("Apple's PDF reader and qpdf disagree on the page content or the annotations")
    else:
        resaved_cg = _cg_doc(resaved)
        for i in range(q_pages):
            if _differs(_render(cg, i, 1.0), _render(resaved_cg, i, 1.0)):
                problems.append(f"Apple's PDF reader and qpdf draw page {i + 1} differently")
                break
    return problems


def reader_problems(path):
    """Ways the PDF readers involved disagree about this file, had to repair it, or would print what the
    screen hides. Empty means signing may go ahead."""
    try:
        return _reader_problems(path, *_stat_key(path))
    except Exception as e:  # a structure these checks can't walk is not signable: refuse, and say why
        return [f"its structure could not be checked ({type(e).__name__}: {str(e)[:120]})"]
