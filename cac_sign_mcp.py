#!/usr/bin/env python3
"""Zero-network local stdio MCP server for cac-sign (inspect, render, fill, verify, open).

Intentionally exposes NO cryptographic signing, smart-card, or PIN tools:
agents prepare, visually verify, and hand off filled forms to CACSign.app;
the human owner always reviews and signs with their CAC/PIV.
"""
from __future__ import annotations

import base64
import json
import os
import subprocess
import sys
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

import cac_sign_desktop
import pdf_readers

SERVER_INFO = {"name": "cac-sign-mcp", "version": "0.2.0"}
PROTOCOL_VERSION = "2024-11-05"

TOOLS: list[dict[str, Any]] = [
    {
        "name": "inspect_form",
        "description": (
            "Inspect a PDF or DOCX form locally: returns pages, AcroForm and detected flat-form fields, "
            "spatial signature-slot labels/roles/exclusive Grant-vs-Deny groups, 3-reader blockers, "
            "warnings, and existing signatures. Never alters the source file."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string", "description": "Absolute path to a local .pdf or .docx form."},
            },
            "required": ["path"],
            "additionalProperties": False,
        },
    },
    {
        "name": "render_preview",
        "description": (
            "Render a flattened screen-view PNG of a PDF page (using pikepdf screen flatten + Quartz) "
            "to visually inspect filled text, checkboxes, clipping, and signature placement."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string", "description": "Absolute path to a local .pdf file."},
                "page": {"type": "integer", "minimum": 0, "default": 0, "description": "0-based page index."},
                "scale": {"type": "number", "minimum": 0.5, "maximum": 3.0, "default": 1.5},
                "output_path": {
                    "type": "string",
                    "description": "Optional .png path to write instead of returning inline base64 image.",
                },
            },
            "required": ["path"],
            "additionalProperties": False,
        },
    },
    {
        "name": "fill_form",
        "description": (
            "Write a filled, unsigned PDF copy next to the source using strict incremental updates (--no-sign). "
            "Never modifies the source file, never signs, and verifies 3-reader agreement on the output."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string", "description": "Absolute path to the source .pdf file."},
                "values": {
                    "type": "object",
                    "description": "Map of field name to string or boolean (checkbox) value.",
                },
                "additions": {
                    "type": "array",
                    "description": "Optional flat-form field additions [{name, kind, label, page, box}].",
                    "items": {"type": "object"},
                },
                "output_path": {
                    "type": "string",
                    "description": "Optional non-existing destination .pdf path (created 0600; never overwrites).",
                },
            },
            "required": ["path", "values"],
            "additionalProperties": False,
        },
    },
    {
        "name": "verify_signatures",
        "description": (
            "Verify all digital signatures and 3-reader agreement (qpdf, pyHanko strict, CoreGraphics) "
            "on a local PDF file."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "path": {"type": "string", "description": "Absolute path to a local .pdf file."},
            },
            "required": ["path"],
            "additionalProperties": False,
        },
    },
    {
        "name": "open_in_app",
        "description": (
            "Open one or more local PDF/DOCX forms in CACSign.app on macOS for human visual review "
            "and smart-card (CAC/PIV) signing."
        ),
        "inputSchema": {
            "type": "object",
            "properties": {
                "paths": {
                    "type": "array",
                    "items": {"type": "string"},
                    "minItems": 1,
                    "description": "Absolute paths to local .pdf or .docx files.",
                },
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


class MCPServer:
    def __init__(self) -> None:
        self.worker = cac_sign_desktop.DesktopWorker()

    def close(self) -> None:
        self.worker.close()

    def call_tool(self, name: str, args: dict[str, Any]) -> dict[str, Any]:
        if name == "inspect_form":
            p = _resolve_existing(args.get("path"), (".pdf", ".docx"))
            res = self.worker.dispatch({"op": "inspect", "paths": [p]})
            doc = res["documents"][0]
            return {"content": [{"type": "text", "text": json.dumps(doc, ensure_ascii=False)}], "isError": False}

        if name == "render_preview":
            p = _resolve_existing(args.get("path"), (".pdf",))
            page = int(args.get("page", 0))
            scale = float(args.get("scale", 1.5))
            if scale < 0.5 or scale > 3.0:
                raise ValueError("scale must be between 0.5 and 3.0.")
            png_bytes = pdf_readers.render_page(p, page, scale=scale)
            out_raw = args.get("output_path")
            if out_raw is not None:
                if not isinstance(out_raw, str) or not out_raw.strip().lower().endswith(".png"):
                    raise ValueError("output_path must end with .png.")
                out_abs = os.path.abspath(os.path.expanduser(out_raw.strip()))
                if os.path.islink(out_abs):
                    raise ValueError("Refusing to write to a symlink.")
                os.makedirs(os.path.dirname(out_abs) or ".", exist_ok=True)
                with open(out_abs, "wb") as fh:
                    fh.write(png_bytes)
                os.chmod(out_abs, 0o600)
                payload = {"path": out_abs, "page": page, "bytes": len(png_bytes)}
                return {"content": [{"type": "text", "text": json.dumps(payload)}], "isError": False}
            b64 = base64.b64encode(png_bytes).decode("ascii")
            return {"content": [{"type": "image", "data": b64, "mimeType": "image/png"}], "isError": False}

        if name == "fill_form":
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

            res = self.worker.dispatch({
                "op": "fill_copy", "pdf_path": p, "values": values, "additions": additions,
            })
            if not res.get("saved") or not res.get("output"):
                return {"content": [{"type": "text", "text": json.dumps(res)}], "isError": True}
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
                "text": res.get("text", ""),
            }
            return {"content": [{"type": "text", "text": json.dumps(payload, ensure_ascii=False)}], "isError": False}

        if name == "verify_signatures":
            p = _resolve_existing(args.get("path"), (".pdf",))
            res = self.worker.dispatch({"op": "verify", "path": p})
            return {"content": [{"type": "text", "text": json.dumps(res, ensure_ascii=False)}], "isError": False}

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
            return {"content": [{"type": "text", "text": json.dumps(payload)}], "isError": False}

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
    raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    if framed:
        stream.write(f"Content-Length: {len(raw)}\r\n\r\n".encode("ascii") + raw)
    else:
        stream.write(raw + b"\n")
    stream.flush()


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
