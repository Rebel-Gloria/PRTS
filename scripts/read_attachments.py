"""Shared raw DEFLATE decoding for packed diagnostics and individual Dev Capture files."""

import hashlib
import re
import struct
import zlib
from pathlib import Path

MAX_ATTACHMENT = 64 * 1024 * 1024


def _inflate(encoded, expected):
    """Callers bound both sizes before reading. Reject extra output or trailing streams."""
    decoder = zlib.decompressobj(-15)
    try:
        raw = decoder.decompress(encoded, expected + 1)
    except zlib.error as error:
        raise ValueError("invalid deflate stream") from error
    if len(raw) != expected or not decoder.eof or decoder.unused_data or decoder.unconsumed_tail:
        raise ValueError("invalid decompressed size or stream")
    return raw


def attachment(directory, ref):
    if not isinstance(ref, dict):
        raise ValueError("invalid attachment reference")
    name = ref.get("file", "")
    codec = ref.get("codec")
    if (
        not isinstance(name, str)
        or not re.fullmatch(r"data-[0-9]{5,}\.bin", name)
        or codec not in ("raw", "deflate-raw")
    ):
        raise ValueError("invalid attachment filename or codec")
    offset, length, expected = (
        ref.get(k) for k in ("offset", "compressedBytes", "uncompressedBytes")
    )
    if not all(isinstance(x, int) and not isinstance(x, bool) for x in (offset, length, expected)):
        raise ValueError("invalid attachment sizes")
    if offset < 0 or not 0 <= length <= MAX_ATTACHMENT or not 0 <= expected <= MAX_ATTACHMENT:
        raise ValueError("attachment outside size bounds")
    path = directory / name
    if path.is_symlink():
        raise ValueError("attachment must not be a symlink")
    with path.open("rb") as f:
        f.seek(offset)
        header = f.read(8)
        if len(header) != 8 or struct.unpack("<II", header) != (length, expected):
            raise ValueError("missing/mismatched binary header")
        encoded = f.read(length)
        if len(encoded) != length:
            raise ValueError("truncated binary payload")
    if codec == "raw":
        if length != expected:
            raise ValueError("invalid raw attachment size")
        raw = encoded
    else:
        raw = _inflate(encoded, expected)
    if "sha256" in ref and hashlib.sha256(raw).hexdigest() != ref["sha256"]:
        raise ValueError("attachment checksum mismatch")
    return raw


def legacy_capture(folder, ref):
    """A historical Dev Capture file has no segment header and always includes a digest."""
    if not isinstance(ref, dict):
        raise ValueError("invalid attachment reference")
    name = ref.get("file")
    if (
        not isinstance(name, str)
        or name in ("", ".", "..")
        or Path(name).name != name
        or "\\" in name
    ):
        raise ValueError("unsafe attachment path")
    if ref.get("codec") != "deflate-raw":
        raise ValueError("unsupported codec")
    compressed, expected = ref.get("compressedBytes"), ref.get("uncompressedBytes")
    if not all(type(n) is int and 0 < n <= MAX_ATTACHMENT for n in (compressed, expected)):
        raise ValueError("attachment exceeds limits")
    path = folder / name
    if path.is_symlink() or not path.is_file():
        raise ValueError("expected a regular attachment file")
    with path.open("rb") as stream:
        encoded = stream.read(compressed + 1)
    if len(encoded) != compressed:
        raise ValueError("compressed size mismatch")
    raw = _inflate(encoded, expected)
    if hashlib.sha256(raw).hexdigest() != ref.get("sha256"):
        raise ValueError("checksum mismatch")
    return raw
