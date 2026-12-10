"""--wet-to-cac on synthetic Preview-style PDFs (no real signatures or forms).

Preview (macOS 26+) saves Markup > Sign as an image in the page content plus an empty
"signature marker" widget, and its text boxes as FreeText annotations.
"""
import os, sys

import pikepdf
import pytest
from PIL import Image, ImageDraw
from reportlab.pdfgen import canvas

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
from test_cac_sign import certs, private_ledger, run  # noqa: E402,F401  (fixtures)
import wet_to_cac  # noqa: E402
from cac_signing import add_empty_sig_field, verify_signatures  # noqa: E402

RECT = (100, 100, 220, 140)  # marker widget; the ink image sits inside it


def _ink_png(path):
    im = Image.new("RGB", (240, 80), "white")
    ImageDraw.Draw(im).line([(10, 60), (60, 10), (110, 60), (160, 15), (230, 50)], fill="navy", width=6)
    im.save(path)
    return str(path)


def _freetext(pdf, rect, text, flags=4):
    ap = pdf.make_stream(f"q BT /Helv 9 Tf 0 g 2 4 Td ({text}) Tj ET Q".encode(), Type=pikepdf.Name.XObject,
                         Subtype=pikepdf.Name.Form, BBox=[0, 0, rect[2] - rect[0], rect[3] - rect[1]],
                         Resources=pikepdf.Dictionary(Font=pikepdf.Dictionary(Helv=pikepdf.Dictionary(
                             Type=pikepdf.Name.Font, Subtype=pikepdf.Name.Type1, BaseFont=pikepdf.Name.Helvetica))))
    return pdf.make_indirect(pikepdf.Dictionary(Type=pikepdf.Name.Annot, Subtype=pikepdf.Name.FreeText,
                                                Rect=list(rect), F=flags, Contents=text, DA="/Helv 9 Tf 0 g",
                                                AP=pikepdf.Dictionary(N=ap)))


def _marker(pdf, rect=RECT):
    ap = pdf.make_stream(b"q Q", Type=pikepdf.Name.XObject, Subtype=pikepdf.Name.Form, BBox=[0, 0, 0, 0])
    return pdf.make_indirect(pikepdf.Dictionary(Type=pikepdf.Name.Annot, Subtype=pikepdf.Name.Widget,
                                                FT=pikepdf.Name.Sig, T="Signature", F=4, Rect=list(rect),
                                                AP=pikepdf.Dictionary(N=ap)))


def preview_signed(tmp_path, name="preview.pdf", extra=(), markers=1):
    raw, out = tmp_path / "raw.pdf", tmp_path / name
    c = canvas.Canvas(str(raw), pagesize=(612, 792))
    c.drawString(72, 700, "Advisor review form")
    c.line(100, 112, 400, 112)
    c.drawImage(_ink_png(tmp_path / "ink.png"), 110, 104, width=90, height=30)
    c.showPage()
    c.save()
    with pikepdf.open(raw) as pdf:
        annots = [_marker(pdf, (RECT[0] + 200 * i, RECT[1], RECT[2] + 200 * i, RECT[3])) for i in range(markers)]
        annots.append(_freetext(pdf, (230, 115, 400, 129), "MAJ Pat Example, MD"))
        annots += [f(pdf) for f in extra]
        pdf.pages[0].obj.Annots = pdf.make_indirect(pikepdf.Array(annots))
        pdf.save(out)
    return out


def test_preview_signed_pdf_becomes_cac_signed(tmp_path, certs, monkeypatch):
    import tempfile
    scratch = tmp_path / "scratch"
    scratch.mkdir()
    monkeypatch.setattr(tempfile, "tempdir", str(scratch))
    src = preview_signed(tmp_path)
    assert run(src, "--wet-to-cac", "--p12", certs["supervisor"], "--p12-pass", "test") == 0
    out = tmp_path / "preview_signed.pdf"
    sig = verify_signatures(str(out))
    assert len(sig) == 1 and sig[0]["ok"] and sig[0]["coverage"] == "ENTIRE_FILE"
    with pikepdf.open(out) as pdf:
        page = pdf.pages[0]
        kinds = [str(a.Subtype) for a in page.obj.Annots]
        assert kinds == ["/Widget"]  # the CAC signature only: marker gone, text box drawn in
        assert "/V" in page.obj.Annots[0]
        xo = page.Resources.get("/XObject", {})
        drawn = [str(i.operands[0]) for i in pikepdf.parse_content_stream(page) if str(i.operator) == "Do"]
        assert drawn and all(xo[n].Subtype == "/Form" for n in drawn)  # text box drawn in; the ink image left
    assert os.listdir(scratch) == []  # the private snapshot folder is gone


def test_ink_picture_is_where_it_was_drawn(tmp_path):
    wet = wet_to_cac.prepare(str(preview_signed(tmp_path)))
    try:
        assert wet.page == 0 and wet.rect == RECT
        with pikepdf.open(wet.ink) as ink:
            assert [float(v) for v in ink.pages[0].mediabox] == pytest.approx([0, 0, 90, 30])
        assert oct(os.stat(wet.snapshot).st_mode & 0o777) == "0o600"
    finally:
        wet.cleanup()
    assert not os.path.exists(wet.folder)


@pytest.mark.parametrize("why, make", [
    ("no drawn signature", lambda tmp: preview_signed(tmp, markers=0)),
    ("drawn signatures", lambda tmp: preview_signed(tmp, markers=2)),
    ("differently", lambda tmp: preview_signed(tmp, extra=[lambda p: _freetext(p, (72, 300, 300, 320), "HIDDEN", 4 | 32)])),
    ("differently", lambda tmp: preview_signed(tmp, extra=[lambda p: _freetext(p, (72, 300, 300, 320), "SCREEN ONLY", 0)])),
])
def test_refuses_what_it_cannot_convert_faithfully(tmp_path, why, make):
    with pytest.raises(wet_to_cac.NotConvertible, match=why):
        wet_to_cac.prepare(str(make(tmp_path)))


def test_refuses_digitally_signed_or_form_pdfs(tmp_path, certs):
    src = preview_signed(tmp_path)
    form = tmp_path / "form.pdf"
    add_empty_sig_field(str(src), str(form), (72, 600, 300, 622), field="Other")
    with pytest.raises(wet_to_cac.NotConvertible, match="form fields"):
        wet_to_cac.prepare(str(form))
    assert run(form, "--wet-to-cac", "--p12", certs["supervisor"], "--p12-pass", "test") == 1
    assert not os.path.exists(tmp_path / "form_signed.pdf")


def test_wet_to_cac_rejects_conflicting_options(tmp_path):
    with pytest.raises(SystemExit):
        run(preview_signed(tmp_path), "--wet-to-cac", "--place", "1:1,1,50,50")


def test_refuses_a_signature_value_inherited_from_a_parent_field(tmp_path):
    """A kid widget with no /V of its own still belongs to a signed field."""
    src = preview_signed(tmp_path)
    out = tmp_path / "inherited.pdf"
    with pikepdf.open(src) as pdf:
        parent = pdf.make_indirect(pikepdf.Dictionary(FT=pikepdf.Name.Sig, T="Signed",
                                                      V=pdf.make_indirect(pikepdf.Dictionary(Type=pikepdf.Name.Sig))))
        kid = _marker(pdf, (300, 300, 400, 330))
        del kid["/FT"]
        kid.Parent = parent
        parent.Kids = pikepdf.Array([kid])
        pdf.pages[0].obj.Annots.append(kid)
        pdf.save(out)
    with pytest.raises(wet_to_cac.NotConvertible, match="digital signature"):
        wet_to_cac.prepare(str(out))


def test_ledger_records_the_bytes_that_were_signed_not_a_later_read(tmp_path, certs, monkeypatch):
    import hashlib, json
    src = preview_signed(tmp_path)
    want = hashlib.sha256(src.read_bytes()).hexdigest()
    real_prepare = wet_to_cac.prepare

    def prepare_then_swap(path):
        wet = real_prepare(path)
        with open(path, "ab") as f:  # the file changes on disk after the one read
            f.write(b"\n% swapped\n")
        return wet
    monkeypatch.setattr(wet_to_cac, "prepare", prepare_then_swap)
    assert run(src, "--wet-to-cac", "--p12", certs["supervisor"], "--p12-pass", "test") == 0
    import cac_sign
    entry = json.loads(open(cac_sign.LEDGER).read().splitlines()[-1])
    assert entry["input_sha256"] == want
