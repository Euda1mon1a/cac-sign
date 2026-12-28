"""Words a page hides, and answers longer than their box. Synthetic files only."""
import os
import sys

import pikepdf
import pytest
from reportlab.pdfgen import canvas

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import cac_sign
import cac_sign_editor
import pdf_readers

pytest.importorskip("Quartz")
DUMMY_ID = "219", "09", "9999"  # a published specimen; joined in the tests so no file holds an SSN-shaped string


def page(path, draw, rotate=0, **options):
    c = canvas.Canvas(str(path), **options)
    c.setFont("Helvetica", 11)
    draw(c)
    c.showPage()
    c.save()
    if rotate:  # reportlab's own rotation also swaps the page size, which would push the words off the page
        with pikepdf.open(path, allow_overwriting_input=True) as pdf:
            pdf.pages[0].obj.Rotate = rotate
            pdf.save(path)
    return str(path)


def hidden(path):
    return [w for w in pdf_readers.viewer_warnings(path) if "hidden under" in w or "Could not check" in w]


def box(c, grey, x=70, y=697, w=170, h=11):
    c.setFillGray(grey)
    c.rect(x, y, w, h, stroke=0, fill=1)
    c.setFillGray(0)


@pytest.mark.parametrize("grey", [0, 0.5, 1], ids=["black box", "grey box", "white box"])
@pytest.mark.parametrize("rotate", [0, 90, 180, 270])
def test_words_under_a_box_are_a_warning(tmp_path, grey, rotate):
    def draw(c):
        c.drawString(72, 700, "APPROVED FOR 90 DAYS")
        c.drawString(72, 650, "Everyone can read this line")
        box(c, grey)
    found = hidden(page(tmp_path / "a.pdf", draw, rotate))
    assert len(found) == 1 and '"APPROVED FOR 90 DAYS" (page 1)' in found[0]
    assert "Everyone" not in found[0]


def test_only_the_covered_part_of_a_line_is_named_and_ids_are_masked(tmp_path):
    def draw(c):
        c.drawString(72, 700, "SSN:" + "-".join(DUMMY_ID))
        box(c, 0, x=72 + c.stringWidth("SSN:", "Helvetica", 11), w=80)
    found = hidden(page(tmp_path / "a.pdf", draw))
    assert len(found) == 1 and "9999" in found[0] and "219" not in found[0] and "SSN" not in found[0]


def test_words_under_a_picture_and_inside_a_drawing_are_found(tmp_path):
    from PIL import Image
    Image.new("RGB", (40, 10), (250, 250, 250)).save(tmp_path / "blank.png")

    def draw(c):
        c.beginForm("block")
        c.setFont("Helvetica", 11)
        c.drawString(72, 700, "Leave is denied")
        c.endForm()
        c.doForm("block")
        c.drawImage(str(tmp_path / "blank.png"), 70, 696, 120, 14)
    assert '"Leave is denied"' in hidden(page(tmp_path / "a.pdf", draw))[0]


def test_a_stamp_over_printed_words_is_found(tmp_path):
    path = page(tmp_path / "a.pdf", lambda c: c.drawString(72, 700, "Not authorised"))
    with pikepdf.open(path, allow_overwriting_input=True) as pdf:
        ap = pdf.make_stream(b"1 1 1 rg 0 0 120 14 re f", Type=pikepdf.Name.XObject, Subtype=pikepdf.Name.Form,
                             BBox=[0, 0, 120, 14])
        pdf.pages[0].obj.Annots = pikepdf.Array([pdf.make_indirect(pikepdf.Dictionary(
            Type=pikepdf.Name.Annot, Subtype=pikepdf.Name.Stamp, Rect=[70, 696, 190, 710], F=4,
            AP=pikepdf.Dictionary(N=ap)))])
        pdf.save(path)
    assert '"Not authorised"' in hidden(path)[0]


def test_ordinary_pages_and_harmless_unseen_words_are_not_flagged(tmp_path):
    def draw(c):
        box(c, 0.85, h=14)
        c.drawString(72, 700, "Black words on a grey row")
        box(c, 0, y=670, h=14)
        c.setFillGray(1)
        c.drawString(72, 673, "White words on a black row")
        c.drawString(72, 640, "SignHereTag")  # white on paper: a tag an e-signing service leaves
        c.setFillGray(0)
        t = c.beginText(72, 610)
        t.setTextRenderMode(3)  # a scan's text layer
        t.textOut("Recognised words from a scan")
        c.drawText(t)
        c.setFont("Helvetica", 1)
        c.drawString(72, 580, "form software tag")
    assert hidden(page(tmp_path / "a.pdf", draw)) == []


@pytest.mark.parametrize("colour", [(1, 0, 1), (0, 1, 0), (0.95, 0.05, 1)], ids=["magenta", "green", "near magenta"])
def test_words_in_the_colour_of_the_test_paper_are_still_found(tmp_path, colour):
    def draw(c):
        c.setFillColorRGB(*colour)
        c.drawString(72, 700, "Clause nine applies")
        box(c, 1)
    assert '"Clause nine applies"' in hidden(page(tmp_path / "a.pdf", draw))[0]


def test_agents_hear_about_hidden_words_but_not_what_they_say(tmp_path, capsys):
    import cac_sign_mcp

    def draw(c):
        c.drawString(72, 700, "Pat Example " + "-".join(DUMMY_ID))
        box(c, 0)
    path = page(tmp_path / "a.pdf", draw)
    assert "Pat Example" in hidden(path)[0]
    for tool in ("inspect", "verify"):
        cac_sign_mcp.main_tool([tool, path])
        said = capsys.readouterr()
        assert "Pat" not in said.out + said.err and "9999" not in said.out + said.err
        assert tool == "verify" or "Words are hidden under something" in said.out


@pytest.mark.parametrize("number", [*(mark.join(DUMMY_ID) for mark in ("-", " ", ".", "\u2013")), "2190999999"])
def test_long_id_numbers_are_masked(number):
    masked = pdf_readers._mask_ids(f"ID {number} on 12 Dec 2026")
    assert masked.endswith("99 on 12 Dec 2026") and "219" not in masked


def test_a_failed_check_says_so(tmp_path, monkeypatch):
    path = page(tmp_path / "a.pdf", lambda c: c.drawString(72, 700, "Words"))
    monkeypatch.setattr(pdf_readers, "_covered_words", lambda source: 1 / 0)
    assert hidden(path) == ["Could not check this file for words hidden under something (ZeroDivisionError)."]


def test_the_quick_page_image_matches_the_review_render(tmp_path):
    import io
    from PIL import Image
    path = page(tmp_path / "a.pdf", lambda c: c.drawString(72, 700, "Same pixels"), pagesize=(601, 333))
    doc = pdf_readers._cg_doc(open(path, "rb").read())
    png = Image.open(io.BytesIO(pdf_readers._render(doc, 0, 1.0))).convert("RGB")
    assert png.tobytes() == pdf_readers._page_image(doc, 0, 1.0).tobytes()


@pytest.fixture
def limited(tmp_path):
    """A form whose ID box is drawn one cell per character, five cells, beside a plain five-character box."""
    def draw(c):
        c.acroForm.textfield(name="ID", x=72, y=700, width=100, height=20, maxlen=5, fieldFlags="comb")
        c.acroForm.textfield(name="Code", x=72, y=660, width=100, height=20, maxlen=5)
        c.acroForm.textfield(name="Notes", x=72, y=620, width=100, height=20, maxlen=0)
    return page(tmp_path / "limited.pdf", draw)


@pytest.mark.parametrize("name", ["ID", "Code"])
def test_an_answer_longer_than_its_box_is_refused_not_cut(tmp_path, limited, name, capsys):
    stage = tmp_path / "stage"
    stage.mkdir()
    why = f'"{name}" holds 5 characters, and the answer has 9. Shorten it.'
    ask = {"mode": "place", "page": 0, "box": [0.1, 0.5, 0.4, 0.55], "values": {name: "123456789"}}
    assert cac_sign_editor.prepare(limited, ask, str(stage)) == ({"ok": False, "text": why}, None)
    assert cac_sign_editor.fill_copy(limited, {"values": {name: "123456789"}}) == {"ok": False, "text": why}
    for extra in ([], ["--force"]):
        cac_sign.main([limited, "--set", f"{name}=123456789", "--no-sign", *extra])
        assert why in capsys.readouterr().out
    assert sorted(p.name for p in tmp_path.iterdir()) == ["limited.pdf", "stage"] and not list(stage.iterdir())


def test_line_breaks_count_as_they_are_stored():
    assert cac_sign.over_limit("Notes", "text", 5, "ab\r\ncd") and not cac_sign.over_limit("Notes", "text", 5, "ab\ncd")


def test_an_answer_that_fits_is_written_whole(limited):
    res = cac_sign_editor.fill_copy(limited, {"values": {"ID": "12345", "Code": "ABCDE", "Notes": "no limit here"}})
    assert res["ok"], res["text"]
    with pikepdf.open(res["output"]) as pdf:
        assert {str(f.T): str(f.V) for f in pdf.Root.AcroForm.Fields} == {
            "ID": "12345", "Code": "ABCDE", "Notes": "no limit here"}


def test_the_fill_code_itself_refuses_an_overlong_answer(limited):
    from pyhanko.pdf_utils.incremental_writer import IncrementalPdfFileWriter
    with open(limited, "rb") as f:
        w = IncrementalPdfFileWriter(f)
        acro = w.root["/AcroForm"]
        with pytest.raises(ValueError, match="holds 5 characters"):
            cac_sign.set_field(w, acro, cac_sign.walk_fields(acro)["ID"], "123456", {})
