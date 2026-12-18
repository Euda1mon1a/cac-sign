"""Synthetic tests for spatial signature classification, multi-signature signing, and stdio MCP server."""
from __future__ import annotations

import datetime
import io
import json
import os
import sys
from pathlib import Path

import pikepdf
import pytest
from asn1crypto import x509 as a509
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.hazmat.primitives.serialization import pkcs12
from cryptography.x509.oid import NameOID
from reportlab.pdfgen import canvas as rl_canvas

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if ROOT not in sys.path:
    sys.path.insert(0, ROOT)

import cac_sign
import cac_sign_desktop
import cac_sign_mcp
import cac_signing
import pdf_readers


@pytest.fixture
def synthetic_p12(tmp_path):
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    sub = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "SYNTHETIC.SIGNER.1000000001")])
    cert = (
        x509.CertificateBuilder()
        .subject_name(sub).issuer_name(sub).public_key(key.public_key())
        .serial_number(x509.random_serial_number())
        .not_valid_before(datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=1))
        .not_valid_after(datetime.datetime.now(datetime.timezone.utc) + datetime.timedelta(days=30))
        .add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
        .add_extension(
            x509.KeyUsage(
                digital_signature=True, content_commitment=True, key_encipherment=False,
                data_encipherment=False, key_agreement=False, key_cert_sign=True,
                crl_sign=False, encipher_only=False, decipher_only=False,
            ),
            critical=True,
        )
        .sign(key, hashes.SHA256())
    )
    p12_path = tmp_path / "signer.p12"
    p12_path.write_bytes(
        pkcs12.serialize_key_and_certificates(b"test", key, cert, None, serialization.BestAvailableEncryption(b"pass"))
    )
    cac_signing.EXTRA_TRUST_ROOTS.append(a509.Certificate.load(cert.public_bytes(serialization.Encoding.DER)))
    yield str(p12_path), "pass"
    cac_signing.EXTRA_TRUST_ROOTS.pop()


@pytest.fixture
def multi_sig_pdf(tmp_path):
    """Build a synthetic 1-page PDF with 1 text field and 4 unlabeled /Sig fields."""
    raw_path = tmp_path / "base.pdf"
    c = rl_canvas.Canvas(str(raw_path), pagesize=(612, 792))
    c.setFont("Helvetica-Bold", 13)
    c.drawString(50, 740, "SYNTHETIC MULTI-SIGNATURE CONSENT FORM")
    c.setFont("Helvetica", 10)
    c.drawString(50, 700, "Participant Name:")
    c.drawString(50, 640, "Hold Harmless Release: Sponsor agrees to program terms.")
    c.drawString(50, 615, "Sponsor's Signature/Date:")
    c.drawString(50, 560, "Media Release: Choose whether photos may be taken.")
    c.drawString(50, 535, "Permission Signature/Date:")
    c.drawString(50, 505, "Denied Permission Signature/Date:")
    c.drawString(50, 440, "Program Representative's Signature and Date:")
    c.showPage()
    c.save()

    out_path = tmp_path / "multi_consent.pdf"
    with pikepdf.open(raw_path) as pdf:
        pg = pdf.pages[0]
        fields = pikepdf.Array()
        annots = pikepdf.Array()

        text_w = pdf.make_indirect(pikepdf.Dictionary({
            "/Type": pikepdf.Name("/Annot"),
            "/Subtype": pikepdf.Name("/Widget"),
            "/FT": pikepdf.Name("/Tx"),
            "/T": pikepdf.String("ParticipantName"),
            "/Rect": pikepdf.Array([155, 695, 420, 713]),
            "/F": 4,
            "/P": pg.obj,
            "/DA": pikepdf.String("/Helv 10 Tf 0 g"),
        }))
        fields.append(text_w)
        annots.append(text_w)

        sig_specs = [
            ("Signature1", [200, 608, 430, 628]),
            ("Signature2", [200, 528, 430, 548]),
            ("Signature3", [225, 498, 455, 518]),
            ("Signature4", [275, 432, 505, 452]),
        ]
        for sname, rect in sig_specs:
            sw = pdf.make_indirect(pikepdf.Dictionary({
                "/Type": pikepdf.Name("/Annot"),
                "/Subtype": pikepdf.Name("/Widget"),
                "/FT": pikepdf.Name("/Sig"),
                "/T": pikepdf.String(sname),
                "/Rect": pikepdf.Array(rect),
                "/F": 4,
                "/P": pg.obj,
            }))
            fields.append(sw)
            annots.append(sw)

        pg.obj["/Annots"] = annots
        pdf.Root["/AcroForm"] = pdf.make_indirect(pikepdf.Dictionary({
            "/Fields": fields,
            "/SigFlags": 3,
        }))
        pdf.save(out_path)
    return out_path


@pytest.mark.skipif(sys.platform != "darwin", reason="PDFKit spatial classification")
def test_spatial_signature_slot_classification_pairs_grant_deny_and_staff(multi_sig_pdf):
    w = cac_sign_desktop.DesktopWorker()
    try:
        doc = w.dispatch({"id": 1, "op": "inspect", "paths": [str(multi_sig_pdf)]})["documents"][0]
    finally:
        w.close()
    assert doc["blocked"] is None
    sigs = {f["name"]: f for f in doc["fields"] if f["kind"] == "signature"}

    assert sigs["Signature1"]["sig_role"] == "signer_required"
    assert "Hold Harmless" in (sigs["Signature1"].get("label") or "")

    assert sigs["Signature2"]["sig_role"] == "signer_choice"
    assert sigs["Signature3"]["sig_role"] == "signer_choice"
    assert sigs["Signature2"]["exclusive_group"] == sigs["Signature3"]["exclusive_group"]
    assert sigs["Signature2"]["sig_polarity"] == "grant"
    assert sigs["Signature3"]["sig_polarity"] == "deny"

    assert sigs["Signature4"]["sig_role"] == "other_party"


def test_multi_signature_single_pass_cli_and_desktop_worker(multi_sig_pdf, synthetic_p12, tmp_path, monkeypatch):
    p12_path, p12_pass = synthetic_p12
    monkeypatch.setattr(cac_sign, "LEDGER", str(tmp_path / "ledger.jsonl"))

    # 1. CLI --fields sequential signing
    cli_out = tmp_path / "cli_multi_signed.pdf"
    rc = cac_sign.main([
        str(multi_sig_pdf),
        "--set", "ParticipantName=Jordan Sample",
        "--fields", "Signature1,Signature2",
        "-o", str(cli_out),
        "--p12", p12_path,
        "--p12-pass", p12_pass,
    ])
    assert rc == 0 and cli_out.is_file()
    cli_sigs = cac_signing.verify_signatures(str(cli_out))
    assert [(s["field"], s["ok"]) for s in cli_sigs] == [("Signature1", True), ("Signature2", True)]
    assert pdf_readers.reader_problems(str(cli_out)) == []

    # 2. DesktopWorker prepare(fields=[...]) + commit (including multi-box visual diff)
    w = cac_sign_desktop.DesktopWorker()
    try:
        prep = w.dispatch({
            "id": 1, "op": "prepare", "pdf_path": str(multi_sig_pdf),
            "values": {"ParticipantName": "Taylor Example"},
            "additions": [], "mode": "field",
            "fields": ["Signature1", "Signature3"],
        })
        assert prep["ready"] is True
        assert len(prep["where_boxes"]) == 2
        cm = w.dispatch({
            "id": 2, "op": "commit", "job_id": prep["job_id"],
            "ack": True, "p12_path": p12_path, "p12_pass": p12_pass,
        })
        assert cm["signed"] is True
        assert [(s["field"], s["ok"]) for s in cm["signatures"]] == [("Signature1", True), ("Signature3", True)]
        assert pdf_readers.reader_problems(cm["output"]) == []
    finally:
        w.close()


def test_mcp_server_tools_and_no_signing_boundary(multi_sig_pdf, tmp_path, monkeypatch, capsys):
    import cac_sign_launch

    server = cac_sign_mcp.MCPServer()
    try:
        init = server.handle_message({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}})
        assert init["result"]["serverInfo"]["name"] == "cac-sign-mcp"

        listed = server.handle_message({"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
        tool_names = {t["name"] for t in listed["result"]["tools"]}
        assert tool_names == {"inspect_form", "render_preview", "fill_form", "verify_signatures", "open_in_app"}
        # Security boundary: no signing/commit/PIN tools exposed to agents
        assert not any(w in n for n in tool_names for w in ("sign", "commit", "pin") if n != "verify_signatures")
        # Lightweight MCP contract: compact schema <= 2 KB and worker stays lazily unloaded before tool calls
        schema_bytes = len(json.dumps(listed["result"], separators=(",", ":")).encode("utf-8"))
        assert schema_bytes <= 2000, f"tools/list schema too heavy for local models: {schema_bytes} B"
        assert server._worker is None

        # inspect_form (compact by default: strips autocomplete PII, default false/null flags, and widget boxes)
        insp = server.handle_message({
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            "params": {"name": "inspect_form", "arguments": {"path": str(multi_sig_pdf)}},
        })
        assert insp["result"]["isError"] is False
        doc = json.loads(insp["result"]["content"][0]["text"])
        assert doc["blocked"] is None
        assert doc["pages"] == 1
        assert "autocomplete" not in doc
        assert len(doc["fields"]) == 5
        pf = next(f for f in doc["fields"] if f["name"] == "ParticipantName")
        assert "widgets" not in pf and "readonly" not in pf and "maxlen" not in pf

        # inspect_form with include_boxes=True includes widgets and page_sizes
        insp_boxes = server.handle_message({
            "jsonrpc": "2.0", "id": 31, "method": "tools/call",
            "params": {"name": "inspect_form", "arguments": {"path": str(multi_sig_pdf), "include_boxes": True}},
        })
        doc_boxes = json.loads(insp_boxes["result"]["content"][0]["text"])
        assert "page_sizes" in doc_boxes
        assert "widgets" in next(f for f in doc_boxes["fields"] if f["name"] == "ParticipantName")

        # fill_form -> writes unsigned copy, leaves original untouched, passes 3-reader check
        filled_out = tmp_path / "mcp_filled.pdf"
        orig_bytes = multi_sig_pdf.read_bytes()
        filled = server.handle_message({
            "jsonrpc": "2.0", "id": 4, "method": "tools/call",
            "params": {
                "name": "fill_form",
                "arguments": {
                    "path": str(multi_sig_pdf),
                    "values": {"ParticipantName": "Casey Sample"},
                    "output_path": str(filled_out),
                },
            },
        })
        assert filled["result"]["isError"] is False
        fill_data = json.loads(filled["result"]["content"][0]["text"])
        assert fill_data["saved"] is True
        assert fill_data["reader_problems"] == []
        assert filled_out.is_file()
        assert multi_sig_pdf.read_bytes() == orig_bytes

        # inspect_form with only_blank=True omits already-filled ParticipantName, keeping unsigned sigs
        insp_blank = server.handle_message({
            "jsonrpc": "2.0", "id": 41, "method": "tools/call",
            "params": {"name": "inspect_form", "arguments": {"path": str(filled_out), "only_blank": True}},
        })
        blank_doc = json.loads(insp_blank["result"]["content"][0]["text"])
        assert blank_doc["total_fields"] == 5
        assert {f["name"] for f in blank_doc["fields"]} == {"Signature1", "Signature2", "Signature3", "Signature4"}

        # render_preview: file-path-first by default (no accidental base64 bomb); inline=True opts into image block
        prev_auto = server.handle_message({
            "jsonrpc": "2.0", "id": 50, "method": "tools/call",
            "params": {"name": "render_preview", "arguments": {"path": str(filled_out), "page": 0}},
        })
        assert prev_auto["result"]["isError"] is False
        assert prev_auto["result"]["content"][0]["type"] == "text"
        auto_png = Path(json.loads(prev_auto["result"]["content"][0]["text"])["path"])
        assert auto_png.is_file()
        auto_png.unlink(missing_ok=True)

        png_out = tmp_path / "preview.png"
        prev_file = server.handle_message({
            "jsonrpc": "2.0", "id": 5, "method": "tools/call",
            "params": {"name": "render_preview", "arguments": {"path": str(filled_out), "page": 0, "output_path": str(png_out)}},
        })
        assert prev_file["result"]["isError"] is False and png_out.is_file()

        prev_inline = server.handle_message({
            "jsonrpc": "2.0", "id": 6, "method": "tools/call",
            "params": {"name": "render_preview", "arguments": {"path": str(filled_out), "page": 0, "scale": 1.0, "inline": True}},
        })
        assert prev_inline["result"]["content"][0]["type"] == "image"
        assert prev_inline["result"]["content"][0]["mimeType"] == "image/png"

        # verify_signatures
        ver = server.handle_message({
            "jsonrpc": "2.0", "id": 7, "method": "tools/call",
            "params": {"name": "verify_signatures", "arguments": {"path": str(filled_out)}},
        })
        assert ver["result"]["isError"] is False
        ver_doc = json.loads(ver["result"]["content"][0]["text"])
        assert ver_doc["ok"] is True and ver_doc["reader_problems"] == []

        # open_in_app (mocked subprocess)
        fake_app = tmp_path / "CACSign.app"
        fake_app.mkdir()
        monkeypatch.setenv("CAC_SIGN_APP", str(fake_app))
        opened = []
        monkeypatch.setattr(
            cac_sign_mcp.subprocess, "run",
            lambda cmd, **kw: opened.append(cmd) or type("R", (), {"returncode": 0, "stderr": ""})(),
        )
        op_res = server.handle_message({
            "jsonrpc": "2.0", "id": 8, "method": "tools/call",
            "params": {"name": "open_in_app", "arguments": {"paths": [str(filled_out)]}},
        })
        assert op_res["result"]["isError"] is False
        assert opened[-1] == ["open", "-a", str(fake_app), str(filled_out)]

        # CLI --tool mode (zero standing MCP tax for shell/local coding agents)
        cli_filled = tmp_path / "cli_tool_filled.pdf"
        rc_ins = cac_sign_launch.cli(["--tool", "inspect", str(multi_sig_pdf), "--only-blank"])
        assert rc_ins == 0
        cli_ins = json.loads(capsys.readouterr().out)
        assert cli_ins["pages"] == 1 and len(cli_ins["fields"]) == 5

        rc_fill = cac_sign_launch.cli([
            "--tool", "fill", str(multi_sig_pdf),
            "--set", "ParticipantName=Morgan Example",
            "-o", str(cli_filled),
        ])
        assert rc_fill == 0 and cli_filled.is_file()
        assert json.loads(capsys.readouterr().out)["saved"] is True

        rc_ver = cac_sign_launch.cli(["--tool", "verify", str(cli_filled)])
        assert rc_ver == 0
        assert json.loads(capsys.readouterr().out)["ok"] is True

        # Test Content-Length stdio framing roundtrip
        body = json.dumps({"jsonrpc": "2.0", "id": 9, "method": "ping"}).encode("utf-8")
        stream_in = io.BytesIO(f"Content-Length: {len(body)}\r\n\r\n".encode("ascii") + body)
        parsed, framed = cac_sign_mcp._read_message(stream_in)
        assert framed is True and parsed["method"] == "ping"
    finally:
        server.close()
