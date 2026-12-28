#!/usr/bin/env python3
"""Zero-network local stdio MCP server for cac-sign (inspect, render, fill, verify, open).

Intentionally exposes NO cryptographic signing, smart-card, or PIN tools:
agents prepare, visually verify, and hand off filled forms to CACSign.app;
the human owner always reviews and signs with their CAC/PIV.
"""
from __future__ import annotations

import argparse
import base64
import json
import os
import secrets
import subprocess
import sys
import tempfile
from typing import Any

# Strip proxy/network env vars immediately; this server performs zero network I/O.
for _proxy_var in (
    "HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY",
    "http_proxy", "https_proxy", "all_proxy",
    "SSL_CERT_FILE", "REQUESTS_CA_BUNDLE",
):
    os.environ.pop(_proxy_var, None)

HERE = os.path.dirname(os.path.abspath(__file__))
if HERE not in sys.path:
    sys.path.insert(0, HERE)

# Heavy PDF/Quartz dependencies (cac_sign_desktop, pdf_readers) are imported lazily
# on the first tool call so idle MCP startup stays fast and low-RAM.

SERVER_INFO = {"name": "cac-sign-mcp", "version": "0.2.0"}
PROTOCOL_VERSION = "2024-11-05"

TOOLS: list[dict[str, Any]] = [
    {
        "name": "inspect_form",
        "description": "Inspect PDF/DOCX fields and signature slots (compact by default; read-only).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string"},
                "page": {"type": "integer", "minimum": 0},
                "only_blank": {"type": "boolean"},
                "include_boxes": {"type": "boolean"},
            },
            "required": ["path"],
            "additionalProperties": False,
        },
    },
    {
        "name": "render_preview",
        "description": "Render a PDF page to a PNG file path (set inline=true for base64 image).",
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string"},
                "page": {"type": "integer", "minimum": 0, "default": 0},
                "scale": {"type": "number", "minimum": 0.5, "maximum": 3.0, "default": 1.0},
                "output_path": {"type": "string"},
                "inline": {"type": "boolean", "default": False},
            },
            "required": ["path"],
            "additionalProperties": False,
        },
    },
    {
        "name": "fill_form",
        "description": "Write an unsigned filled PDF copy (--no-sign) and check 3-reader integrity.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string"},
                "values": {"type": "object"},
                "additions": {"type": "array", "items": {"type": "object"}},
                "output_path": {"type": "string"},
            },
            "required": ["path", "values"],
            "additionalProperties": False,
        },
    },
    {
        "name": "verify_signatures",
        "description": "Verify digital signatures and 3-reader integrity on a PDF.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string"},
            },
            "required": ["path"],
            "additionalProperties": False,
        },
    },
    {
        "name": "open_in_app",
        "description": "Open PDF/DOCX files in CACSign.app for human review and CAC signing.",
        "inputSchema": {
            "type": "object",
            "properties": {
                "paths": {"type": "array", "items": {"type": "string"}, "minItems": 1},
            },
            "required": ["paths"],
            "additionalProperties": False,
        },
    },
]


def _resolve_existing(raw_path: Any, exts: tuple[str, ...]) -> str:
    if not isinstance(raw_path, str) or not raw_path.strip():
        raise ValueError("path must be a non-empty string.")
    abs_p = os.path.abspath(os.path.expanduser(raw_path.strip()))
    if not os.path.isfile(abs_p):
        raise ValueError(f"File not found: {abs_p}")
    if not abs_p.lower().endswith(exts):
        raise ValueError(f"Unsupported file type (expected {', '.join(exts)}): {os.path.basename(abs_p)}")
    return abs_p


def _cacsign_app_path() -> str | None:
    explicit = os.environ.get("CAC_SIGN_APP")
    if explicit and os.path.isdir(explicit):
        return explicit
    for candidate in ("/Applications/CACSign.app", os.path.expanduser("~/Applications/CACSign.app")):
        if os.path.isdir(candidate):
            return candidate
    return None


def _compact_json(obj: Any) -> str:
    return json.dumps(obj, ensure_ascii=False, separators=(",", ":"))


def _norm_key(s: Any) -> str:
    return "".join(ch for ch in str(s or "").lower() if ch.isalnum())


def _is_blank_value(kind: str, val: Any) -> bool:
    if kind == "checkbox":
        return not bool(val)
    return val is None or (isinstance(val, str) and not val.strip())


def _compact_field(f: dict[str, Any], multi_page: bool, include_boxes: bool) -> dict[str, Any]:
    kind = f.get("kind") or "text"
    name = f.get("name") or ""
    out: dict[str, Any] = {"name": name, "kind": kind}

    label = f.get("label")
    if label and _norm_key(label) != _norm_key(name):
        out["label"] = label

    val = f.get("value")
    if not _is_blank_value(kind, val):
        out["value"] = val

    widgets = f.get("widgets") or []
    if include_boxes and widgets:
        out["widgets"] = widgets
    elif multi_page and widgets:
        pages = sorted({int(w["page"]) for w in widgets if "page" in w})
        if pages:
            out["page"] = pages[0] if len(pages) == 1 else pages

    # Emit only non-default flags to avoid repeating false/null noise on every field.
    for flag in ("readonly", "locked", "required", "multiline"):
        if f.get(flag):
            out[flag] = True
    if f.get("editable") is False:
        out["editable"] = False
    if f.get("maxlen") is not None:
        out["maxlen"] = f["maxlen"]

    if f.get("options"):
        out["options"] = f["options"]
    if f.get("choice_options"):
        out["choice_options"] = [
            o["value"] if o.get("label") == o.get("value") else o
            for o in f["choice_options"]
        ]

    if kind == "signature":
        if f.get("sig_role"):
            out["sig_role"] = f["sig_role"]
        if f.get("exclusive_group"):
            out["exclusive_group"] = f["exclusive_group"]
        if f.get("sig_polarity") and f["sig_polarity"] != "none":
            out["sig_polarity"] = f["sig_polarity"]
        sig = f.get("signature")
        if isinstance(sig, dict):
            csig: dict[str, Any] = {
                "signer": sig.get("signer", ""),
                "when": sig.get("when", ""),
                "ok": bool(sig.get("ok", False)),
            }
            if sig.get("detail"):
                csig["detail"] = sig["detail"]
            out["signature"] = csig
    return out


def compact_inspect_doc(
    doc: dict[str, Any],
    *,
    page: int | None = None,
    only_blank: bool = False,
    include_boxes: bool = False,
) -> dict[str, Any]:
    """Strip default flags, bounding boxes, and identity autocomplete PII for lightweight model context."""
    pages_raw = doc.get("pages") or []
    n_pages = len(pages_raw)
    if page is not None and (page < 0 or page >= n_pages):
        raise ValueError(f"page {page} out of range (document has {n_pages} page(s)).")

    raw_fields = doc.get("fields") or []
    filtered: list[dict[str, Any]] = []
    for f in raw_fields:
        widgets = f.get("widgets") or []
        if page is not None:
            if not any(w.get("page") == page for w in widgets):
                continue
        if only_blank:
            kind = f.get("kind") or "text"
            if kind == "signature":
                if f.get("signature"):
                    continue
            else:
                if f.get("editable") is False or f.get("readonly") or f.get("locked"):
                    continue
                if not _is_blank_value(kind, f.get("value")):
                    continue
        filtered.append(_compact_field(f, multi_page=(n_pages > 1), include_boxes=include_boxes))

    out: dict[str, Any] = {
        "file": doc.get("file", ""),
        "path": doc.get("pdf_path", ""),
        "pages": n_pages,
        "blocked": doc.get("blocked"),
    }
    if doc.get("source_path") and doc["source_path"] != doc.get("pdf_path"):
        out["source"] = doc["source_path"]
    if include_boxes and pages_raw:
        out["page_sizes"] = pages_raw
    if doc.get("conversion_note"):
        out["conversion_note"] = doc["conversion_note"]
    if isinstance(doc.get("profile"), dict) and doc["profile"].get("id"):
        out["profile"] = doc["profile"]["id"]
    if doc.get("sign_target"):
        out["sign_target"] = doc["sign_target"]
    if doc.get("suggested_signature"):
        out["suggested_signature"] = doc["suggested_signature"]
    if doc.get("warnings"):
        out["warnings"] = _unquoted(doc["warnings"])
    if doc.get("notes"):
        out["notes"] = _unquoted(doc["notes"])
    if doc.get("signed_before"):
        out["signed_before"] = doc["signed_before"]
    if page is not None or only_blank:
        out["total_fields"] = len(raw_fields)
    out["fields"] = filtered
    return out


def _unquoted(warnings: list[str]) -> list[str]:
    from pdf_readers import unquoted  # only here: the server starts without the PDF libraries
    return unquoted(warnings)


def _compact_verify(res: dict[str, Any]) -> dict[str, Any]:
    sigs_out = []
    for s in res.get("signatures") or []:
        cs = {k: v for k, v in s.items() if v not in ("", None)}
        sigs_out.append(cs)
    probs = res.get("reader_problems") or []
    all_ok = (not probs) and all(bool(s.get("ok")) for s in sigs_out)
    out: dict[str, Any] = {
        "file": res.get("file", ""),
        "ok": all_ok,
        "reader_problems": probs,
        "signatures": sigs_out,
    }
    if res.get("warnings"):
        out["warnings"] = _unquoted(res["warnings"])
    return out


def _default_preview_path(pdf_path: str, page: int) -> str:
    preview_dir = os.path.join(tempfile.gettempdir(), f"cac-sign-previews-{os.getuid()}")
    os.makedirs(preview_dir, mode=0o700, exist_ok=True)
    os.chmod(preview_dir, 0o700)
    stem = os.path.splitext(os.path.basename(pdf_path))[0]
    safe = "".join(ch if (ch.isalnum() or ch in "-_.") else "_" for ch in stem)[:48] or "page"
    return os.path.join(preview_dir, f"{safe}_p{page}_{secrets.token_hex(3)}.png")


def _write_png_0600(out_abs: str, png_bytes: bytes) -> None:
    if os.path.islink(out_abs):
        raise ValueError("Refusing to write to a symlink.")
    os.makedirs(os.path.dirname(out_abs) or ".", exist_ok=True)
    fd = os.open(out_abs, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as fh:
        fh.write(png_bytes)
    os.chmod(out_abs, 0o600)


class MCPServer:
    def __init__(self) -> None:
        self._worker: Any = None

    def _get_worker(self) -> Any:
        if self._worker is None:
            import cac_sign_desktop
            self._worker = cac_sign_desktop.DesktopWorker()
        return self._worker

    def close(self) -> None:
        if self._worker is not None:
            self._worker.close()
            self._worker = None

    def call_tool(self, name: str, args: dict[str, Any]) -> dict[str, Any]:
        if name == "inspect_form":
            p = _resolve_existing(args.get("path"), (".pdf", ".docx"))
            page_arg = args.get("page")
            page = int(page_arg) if page_arg is not None else None
            only_blank = bool(args.get("only_blank", False))
            include_boxes = bool(args.get("include_boxes", False))
            res = self._get_worker().dispatch({"op": "inspect", "paths": [p]})
            doc = compact_inspect_doc(
                res["documents"][0],
                page=page,
                only_blank=only_blank,
                include_boxes=include_boxes,
            )
            return {"content": [{"type": "text", "text": _compact_json(doc)}], "isError": False}

        if name == "render_preview":
            import pdf_readers
            p = _resolve_existing(args.get("path"), (".pdf",))
            page = int(args.get("page", 0))
            scale = float(args.get("scale", 1.0))
            if scale < 0.5 or scale > 3.0:
                raise ValueError("scale must be between 0.5 and 3.0.")
            png_bytes = pdf_readers.render_page(p, page, scale=scale)
            inline = bool(args.get("inline", False))
            out_raw = args.get("output_path")
            if inline and out_raw is None:
                b64 = base64.b64encode(png_bytes).decode("ascii")
                return {"content": [{"type": "image", "data": b64, "mimeType": "image/png"}], "isError": False}
            if out_raw is not None:
                if not isinstance(out_raw, str) or not out_raw.strip().lower().endswith(".png"):
                    raise ValueError("output_path must end with .png.")
                out_abs = os.path.abspath(os.path.expanduser(out_raw.strip()))
            else:
                out_abs = _default_preview_path(p, page)
            _write_png_0600(out_abs, png_bytes)
            payload = {"path": out_abs, "page": page, "bytes": len(png_bytes)}
            return {"content": [{"type": "text", "text": _compact_json(payload)}], "isError": False}

        if name == "fill_form":
            import pdf_readers
            p = _resolve_existing(args.get("path"), (".pdf",))
            values = args.get("values")
            if not isinstance(values, dict):
                raise ValueError("values must be an object mapping field names to values.")
            additions = args.get("additions") or []
            if not isinstance(additions, list):
                raise ValueError("additions must be an array.")
            out_raw = args.get("output_path")
            target_out = None
            if out_raw is not None:
                if not isinstance(out_raw, str) or not out_raw.strip().lower().endswith(".pdf"):
                    raise ValueError("output_path must end with .pdf.")
                target_out = os.path.abspath(os.path.expanduser(out_raw.strip()))
                if os.path.lexists(target_out):
                    raise ValueError(f"Refusing to overwrite existing output_path: {target_out}")

            res = self._get_worker().dispatch({
                "op": "fill_copy", "pdf_path": p, "values": values, "additions": additions,
            })
            if not res.get("saved") or not res.get("output"):
                return {"content": [{"type": "text", "text": _compact_json(res)}], "isError": True}
            final_out = res["output"]
            if target_out:
                os.makedirs(os.path.dirname(target_out) or ".", exist_ok=True)
                os.replace(final_out, target_out)
                final_out = target_out
            os.chmod(final_out, 0o600)
            probs = pdf_readers.reader_problems(final_out)
            payload = {
                "saved": True,
                "output": final_out,
                "name": os.path.basename(final_out),
                "reader_problems": probs,
            }
            if res.get("text"):
                payload["text"] = res["text"]
            return {"content": [{"type": "text", "text": _compact_json(payload)}], "isError": False}

        if name == "verify_signatures":
            p = _resolve_existing(args.get("path"), (".pdf",))
            res = self._get_worker().dispatch({"op": "verify", "path": p})
            return {"content": [{"type": "text", "text": _compact_json(_compact_verify(res))}], "isError": False}

        if name == "open_in_app":
            raw_paths = args.get("paths")
            if not isinstance(raw_paths, list) or not raw_paths:
                raise ValueError("paths must be a non-empty array of file paths.")
            resolved = [_resolve_existing(rp, (".pdf", ".docx")) for rp in raw_paths]
            app = _cacsign_app_path()
            if not app:
                raise ValueError("CACSign.app is not installed in /Applications or ~/Applications.")
            proc = subprocess.run(["open", "-a", app, *resolved], capture_output=True, text=True)
            if proc.returncode != 0:
                raise RuntimeError(proc.stderr.strip() or f"open -a failed with exit {proc.returncode}")
            payload = {"opened": True, "app": app, "paths": resolved}
            return {"content": [{"type": "text", "text": _compact_json(payload)}], "isError": False}

        raise ValueError(f"Unknown tool: {name!r}")

    def handle_message(self, msg: dict[str, Any]) -> dict[str, Any] | None:
        method = msg.get("method")
        req_id = msg.get("id")
        params = msg.get("params") or {}

        # Notifications carry no id and expect no reply.
        if req_id is None:
            return None
        try:
            if method == "initialize":
                result: Any = {
                    "protocolVersion": PROTOCOL_VERSION,
                    "capabilities": {"tools": {}},
                    "serverInfo": SERVER_INFO,
                }
            elif method == "ping":
                result = {}
            elif method == "tools/list":
                result = {"tools": TOOLS}
            elif method == "tools/call":
                tname = str(params.get("name") or "")
                targs = params.get("arguments") or {}
                if not isinstance(targs, dict):
                    raise ValueError("arguments must be an object.")
                result = self.call_tool(tname, targs)
            else:
                return {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32601, "message": f"Unknown method: {method}"}}
            return {"jsonrpc": "2.0", "id": req_id, "result": result}
        except Exception as exc:
            if method == "tools/call":
                return {
                    "jsonrpc": "2.0",
                    "id": req_id,
                    "result": {"content": [{"type": "text", "text": f"{type(exc).__name__}: {exc}"}], "isError": True},
                }
            return {"jsonrpc": "2.0", "id": req_id, "error": {"code": -32602, "message": str(exc)}}


def _read_message(stream) -> tuple[dict[str, Any] | None, bool]:
    """Read either newline-delimited JSON-RPC or Content-Length framed JSON-RPC. Returns (msg, framed)."""
    while True:
        line = stream.readline()
        if not line:
            return None, False
        stripped = line.strip()
        if not stripped:
            continue
        if stripped.lower().startswith(b"content-length:"):
            length = int(stripped.split(b":", 1)[1].strip())
            while True:
                hdr = stream.readline()
                if not hdr or hdr.strip() == b"":
                    break
            body = stream.read(length)
            return (json.loads(body.decode("utf-8")) if body else None), True
        return json.loads(stripped.decode("utf-8")), False


def _write_message(stream, payload: dict[str, Any], framed: bool) -> None:
    raw = _compact_json(payload).encode("utf-8")
    if framed:
        stream.write(f"Content-Length: {len(raw)}\r\n\r\n".encode("ascii") + raw)
    else:
        stream.write(raw + b"\n")
    stream.flush()


def _parse_set_pair(raw: str) -> tuple[str, Any]:
    if "=" not in raw:
        raise ValueError(f"--set requires FIELD=VALUE, got {raw!r}")
    k, v = raw.split("=", 1)
    k = k.strip()
    if not k:
        raise ValueError("--set field name cannot be empty.")
    low = v.strip().lower()
    if low == "true":
        return k, True
    if low == "false":
        return k, False
    return k, v


def main_tool(argv: list[str] | None = None) -> int:
    """Zero-standing-tax CLI runner sharing the exact compact MCP tools (no signing/PIN)."""
    parser = argparse.ArgumentParser(
        prog="cac-sign --tool",
        description="Compact local agent CLI (inspect, fill, render, verify, open; never signs).",
    )
    sub = parser.add_subparsers(dest="cmd")

    p_ins = sub.add_parser("inspect", help="Compact JSON of fields and signature slots")
    p_ins.add_argument("path")
    p_ins.add_argument("--page", type=int, default=None)
    p_ins.add_argument("--only-blank", action="store_true")
    p_ins.add_argument("--include-boxes", action="store_true")

    p_fill = sub.add_parser("fill", help="Write unsigned filled copy and verify 3-reader integrity")
    p_fill.add_argument("path")
    p_fill.add_argument("--values", default=None, help="JSON object of field values")
    p_fill.add_argument("--values-file", default=None, help="Path to JSON file of field values")
    p_fill.add_argument("--set", action="append", default=[], help="FIELD=VALUE (repeatable; true/false for checkboxes)")
    p_fill.add_argument("--additions-file", default=None, help="Optional JSON array file of flat-form additions")
    p_fill.add_argument("-o", "--out", dest="output_path", default=None)

    p_ren = sub.add_parser("render", help="Render PDF page to a PNG file path")
    p_ren.add_argument("path")
    p_ren.add_argument("--page", type=int, default=0)
    p_ren.add_argument("--scale", type=float, default=1.0)
    p_ren.add_argument("-o", "--out", dest="output_path", default=None)

    p_ver = sub.add_parser("verify", help="Verify digital signatures and 3-reader integrity")
    p_ver.add_argument("path")

    p_open = sub.add_parser("open", help="Open PDF/DOCX in CACSign.app for human review/signing")
    p_open.add_argument("paths", nargs="+")

    args = parser.parse_args(argv or [])
    if not args.cmd:
        parser.print_help()
        return 2

    server = MCPServer()
    try:
        if args.cmd == "inspect":
            tool_name = "inspect_form"
            tool_args: dict[str, Any] = {
                "path": args.path,
                "only_blank": args.only_blank,
                "include_boxes": args.include_boxes,
            }
            if args.page is not None:
                tool_args["page"] = args.page
        elif args.cmd == "fill":
            vals: dict[str, Any] = {}
            if args.values_file:
                with open(os.path.expanduser(args.values_file), encoding="utf-8") as fh:
                    loaded = json.load(fh)
                if not isinstance(loaded, dict):
                    raise ValueError("--values-file must contain a JSON object.")
                vals.update(loaded)
            if args.values:
                loaded = json.loads(args.values)
                if not isinstance(loaded, dict):
                    raise ValueError("--values must be a JSON object.")
                vals.update(loaded)
            for pair in args.set:
                k, v = _parse_set_pair(pair)
                vals[k] = v
            tool_name = "fill_form"
            tool_args = {"path": args.path, "values": vals}
            if args.additions_file:
                with open(os.path.expanduser(args.additions_file), encoding="utf-8") as fh:
                    tool_args["additions"] = json.load(fh)
            if args.output_path:
                tool_args["output_path"] = args.output_path
        elif args.cmd == "render":
            tool_name = "render_preview"
            tool_args = {"path": args.path, "page": args.page, "scale": args.scale, "inline": False}
            if args.output_path:
                tool_args["output_path"] = args.output_path
        elif args.cmd == "verify":
            tool_name = "verify_signatures"
            tool_args = {"path": args.path}
        elif args.cmd == "open":
            tool_name = "open_in_app"
            tool_args = {"paths": args.paths}
        else:
            raise ValueError(f"Unknown command: {args.cmd}")

        res = server.call_tool(tool_name, tool_args)
        text = res["content"][0]["text"]
        sys.stdout.write(text + "\n")
        return 1 if res.get("isError") else 0
    except Exception as exc:
        sys.stderr.write(f"{type(exc).__name__}: {exc}\n")
        return 1
    finally:
        server.close()


def main(argv: list[str] | None = None) -> int:
    if argv and argv[0] in ("-h", "--help"):
        sys.stdout.write("Usage: cac-sign --mcp   (stdio JSON-RPC MCP server; no signing/PIN tools)\n")
        return 0
    server = MCPServer()
    try:
        while True:
            try:
                msg, framed = _read_message(sys.stdin.buffer)
            except Exception as exc:
                _write_message(
                    sys.stdout.buffer,
                    {"jsonrpc": "2.0", "id": None, "error": {"code": -32700, "message": f"Parse error: {exc}"}},
                    False,
                )
                continue
            if msg is None:
                break
            resp = server.handle_message(msg)
            if resp is not None:
                _write_message(sys.stdout.buffer, resp, framed)
        return 0
    finally:
        server.close()


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
