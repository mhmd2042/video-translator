# -*- coding: utf-8 -*-
"""On-device translation of novels (txt/epub) and manga/manhwa pages.

Runs on Termux with: tesseract (CLI), python-pillow (raqm).
Free and fully local; Google Translate is used for the text translation.
"""
import io
import os
import re
import subprocess
import tempfile
import zipfile
from pathlib import Path

from PIL import Image, ImageDraw, ImageFont

TESSDATA = Path("/data/data/com.termux/files/usr/share/tessdata")
AR_FONT = Path("/data/data/com.termux/files/usr/share/fonts/TTF/NotoNaskhArabic-Regular.ttf")
LATIN_FONT = Path("/data/data/com.termux/files/usr/share/fonts/TTF/DejaVuSans.ttf")
# Absolute path when present: the server normally runs with the Termux bin
# dir on PATH, but a bare 'tesseract' lookup fails (PermissionError) when it
# is started from a shell without that PATH (e.g. via run-as / a supervisor).
_TERMUX_TESS = Path("/data/data/com.termux/files/usr/bin/tesseract")
TESS_BIN = str(_TERMUX_TESS) if _TERMUX_TESS.exists() else "tesseract"

RTL_LANGS = {"ar", "fa", "ur", "he", "ps", "sd", "ug"}
GOOGLE_TO_TESS = {
    "en": "eng", "ja": "jpn", "ko": "kor", "zh": "chi_sim",
    "fr": "fra", "de": "deu", "es": "spa", "pt": "por", "it": "ita",
    "ru": "rus", "ar": "ara", "hi": "hin", "tr": "tur",
}
_TAG_RE = re.compile(r"<(/?)([a-zA-Z][a-zA-Z0-9]*)((?:\s[^<>]*)?)>")
_TRANSLATE_CHUNK = 1400


# ---------------------------------------------------------------------------
# shared translation (reuses the server's Google pipeline)
# ---------------------------------------------------------------------------

def _translate_texts(texts, src, tgt, on_progress=None):
    """texts: list of str -> dict {index: translated}."""
    from s8_server import translate_segments
    segments = [{"id": i, "text": re.sub(r"\s+", " ", t).strip()} for i, t in enumerate(texts)]
    return translate_segments(segments, src, tgt, on_progress=on_progress)


# ---------------------------------------------------------------------------
# novels: txt
# ---------------------------------------------------------------------------

def translate_txt(data, src, tgt, on_progress=None):
    text = data.decode("utf-8", errors="replace")
    pieces = re.split(r"(\n+)", text)
    ids = []
    translatable = []
    for i, p in enumerate(pieces):
        if p.strip() and re.search(r"[^\W\d_]", p, re.UNICODE):
            ids.append(i)
            translatable.append(p)
    trans = _translate_texts(translatable, src, tgt, on_progress=on_progress) if translatable else {}
    done = 0
    for idx, i in enumerate(ids):
        t = trans.get(idx)
        if t is not None and t.strip():
            pieces[i] = t
        done += 1
        if on_progress and translatable:
            on_progress(min(100, int(done * 100 / len(translatable))))
    return "".join(pieces).encode("utf-8")


# ---------------------------------------------------------------------------
# novels: epub
# ---------------------------------------------------------------------------

def _translate_xhtml(s, src, tgt):
    out = []
    text_buf = []
    pos = 0
    skip = 0  # nesting depth inside script/style

    def flush():
        nonlocal text_buf
        if text_buf:
            txt = "".join(text_buf)
            text_buf = []
            if not txt.strip():
                out.append(txt)
                return
            if len(txt) <= _TRANSLATE_CHUNK:
                out.append(_translate_texts([txt], src, tgt).get(0, txt))
                return
            sentences = re.split(r"(?<=[.!?؟])\s+|\n+", txt)
            chunk, chunks = "", []
            for sent in sentences:
                if sent and len(chunk) + len(sent) + 1 > _TRANSLATE_CHUNK:
                    if chunk:
                        chunks.append(chunk)
                    chunk = sent
                else:
                    chunk = (chunk + " " + sent).strip()
            if chunk:
                chunks.append(chunk)
            trans = _translate_texts(chunks, src, tgt)
            out.append(" ".join(trans.get(i, c) for i, c in enumerate(chunks)))

    for m in _TAG_RE.finditer(s):
        if m.start() > pos:
            if skip == 0:
                text_buf.append(s[pos:m.start()])
        close, tag = m.group(1), m.group(2).lower()
        if tag in ("script", "style"):
            skip += 1 if not close else -1
            if skip < 0:
                skip = 0
            flush()
            out.append(m.group(0))
        else:
            if skip == 0:
                flush()
            out.append(m.group(0))
        pos = m.end()
    if pos < len(s) and skip == 0:
        text_buf.append(s[pos:])
    flush()
    return "".join(out)


def translate_epub(data, src, tgt, on_progress=None):
    zin = zipfile.ZipFile(io.BytesIO(data))
    names = zin.namelist()
    html_names = [
        n for n in names
        if re.search(r"\.(x?html?|htm)$", n, re.I) and not n.startswith("META-INF")
    ]
    total = max(1, len(html_names))
    done = 0
    items = {}
    for n in names:
        raw = zin.read(n)
        if n in html_names:
            try:
                txt = raw.decode("utf-8", errors="replace")
                txt = _translate_xhtml(txt, src, tgt)
                raw = txt.encode("utf-8")
            except Exception:
                pass
            done += 1
            if on_progress:
                on_progress(int(done * 100 / total))
        items[n] = raw
    zin.close()

    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        for n, raw in items.items():
            zi = zipfile.ZipInfo(n)
            zi.compress_type = zipfile.ZIP_STORED if n == "mimetype" else zipfile.ZIP_DEFLATED
            zi.external_attr = 0o600 << 16
            z.writestr(zi, raw)
    return buf.getvalue()


# ---------------------------------------------------------------------------
# manga / manhwa
# ---------------------------------------------------------------------------

def _tessdata_dir_for(lang):
    """Directory holding ``<lang>.traineddata``: main tessdata dir first,
    then the ``fast/`` subset (where chi_sim lives on this server)."""
    if (TESSDATA / f"{lang}.traineddata").exists():
        return TESSDATA
    fast = TESSDATA / "fast"
    if (fast / f"{lang}.traineddata").exists():
        return fast
    return None


def _ocr_words(img, lang, psm=None):
    import PIL.ImageOps
    prep = img.convert("L")
    w, h = prep.size
    if w * h > 800_000:
        scale = (800_000 / (w * h)) ** 0.5
        prep = prep.resize((int(w * scale), int(h * scale)), Image.LANCZOS)
    prep = PIL.ImageOps.autocontrast(prep, cutoff=2)
    from PIL import ImageFilter
    prep = prep.filter(ImageFilter.SHARPEN)
    prep = prep.convert("RGB")
    tess_dir = _tessdata_dir_for(lang)
    if tess_dir is None:
        raise RuntimeError(
            f"OCR language data missing on server: '{lang}' "
            f"(no {lang}.traineddata in tessdata or tessdata/fast)"
        )
    with tempfile.NamedTemporaryFile(suffix=".png", delete=False) as tmp:
        tmp_name = tmp.name
    prep.save(tmp_name)
    try:
        env = dict(os.environ)
        env["TESSDATA_PREFIX"] = str(tess_dir)
        # Use the absolute path of the 'tsv' config: tesseract looks for
        # config files under <TESSDATA_PREFIX>/configs/, and the fast/ subset
        # dir (used for chi_sim) has no configs/ dir, so bare 'tsv' fails
        # there with "read_params_file: Can't open tsv" and yields no TSV.
        tsv_cfg = TESSDATA / "configs" / "tsv"
        cfg_arg = str(tsv_cfg) if tsv_cfg.exists() else "tsv"
        cmd = [TESS_BIN, tmp_name, "stdout", "-l", lang, cfg_arg]
        if psm is not None:
            cmd += ["--psm", str(psm)]
        proc = subprocess.run(
            cmd,
            capture_output=True, text=True, timeout=300, env=env,
        )
        if proc.returncode != 0:
            raise RuntimeError(
                f"tesseract failed for lang '{lang}': "
                f"{(proc.stderr or '').strip()[:200]}"
            )
        tsv = proc.stdout
    finally:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
    words = []
    lines = tsv.splitlines()
    if not lines:
        return words
    header = lines[0].split("\t")
    idx = {name: i for i, name in enumerate(header)}
    for ln in lines[1:]:
        cols = ln.split("\t")
        if len(cols) < len(header):
            continue
        try:
            conf = float(cols[idx["conf"]])
            x, y, w, h = (int(cols[idx[k]]) for k in ("left", "top", "width", "height"))
        except ValueError:
            continue
        text = cols[idx["text"]].strip()
        if not text or conf < 20 or w < 3 or h < 3:
            continue
        block = cols[idx["block_num"]] if "block_num" in idx else ""
        par = cols[idx["par_num"]] if "par_num" in idx else ""
        words.append({"x": x, "y": y, "w": w, "h": h, "text": text, "conf": conf,
                      "block": block, "par": par})
    return words


def _split_lines(words):
    lines = []
    for w in sorted(words, key=lambda w: (w["y"] + w["h"] / 2, w["x"] + w["w"] / 2)):
        placed = False
        for line in lines:
            if w["y"] < line["y"] + line["h"] and w["y"] + w["h"] > line["y"]:
                line["words"].append(w)
                placed = True
                break
        if not placed:
            lines.append({"y": w["y"], "x": w["x"], "w": w["w"], "h": w["h"],
                          "words": [w]})
    out = []
    for line in lines:
        line["words"].sort(key=lambda w: (w["x"], w["y"] + w["h"] / 2))
        xs = [w["x"] for w in line["words"]]
        ys = [w["y"] for w in line["words"]]
        x1s = [w["x"] + w["w"] for w in line["words"]]
        y1s = [w["y"] + w["h"] for w in line["words"]]
        line.update(
            x=min(xs), y=min(ys), w=max(x1s) - min(xs), h=max(y1s) - min(ys),
            text=" ".join(w["text"] for w in line["words"]),
        )
        out.append(line)
    out.sort(key=lambda l: l["y"] + l["h"] / 2)
    return out


def _order_words(words):
    x0 = min(w["x"] for w in words); y0 = min(w["y"] for w in words)
    x1 = max(w["x"] + w["w"] for w in words); y1 = max(w["y"] + w["h"] for w in words)
    if (y1 - y0) > (x1 - x0) * 1.2:
        cols = []
        for w in sorted(words, key=lambda w: (w["x"], w["y"])):
            placed = False
            for c in cols:
                if w["x"] < c["x"] + c["w"] and w["x"] + w["w"] > c["x"]:
                    c["words"].append(w)
                    placed = True
                    break
            if not placed:
                cols.append({"x": w["x"], "w": w["w"], "words": [w]})
        out = []
        for c in sorted(cols, key=lambda c: -c["x"]):
            c["words"].sort(key=lambda w: w["y"])
            out.append("".join(w["text"] for w in c["words"]))
        return "".join(out)
    lines = _split_lines(words)
    return " ".join(l["text"] for l in lines)


def _group_blocks(words):
    if not words:
        return []
    by_par = {}
    for w in words:
        by_par.setdefault((w.get("block", 0), w.get("par", 0)), []).append(w)
    blocks = []
    for par_words in by_par.values():
        if not par_words:
            continue
        text = _order_words(par_words)
        if not text.strip():
            continue
        x0 = min(w["x"] for w in par_words); y0 = min(w["y"] for w in par_words)
        x1 = max(w["x"] + w["w"] for w in par_words); y1 = max(w["y"] + w["h"] for w in par_words)
        if x1 - x0 < 20 or y1 - y0 < 12:
            continue
        blocks.append({"x": x0, "y": y0, "w": x1 - x0, "h": y1 - y0,
                       "text": text, "lines": _split_lines(par_words)})
    return blocks


def _bubble_group_blocks(img, words):
    """Re-group OCR words by manga speech bubbles using a PIL flood-fill.

    A bubble is a connected light region that does NOT touch the image border;
    words whose sampled pixels fall inside the same bubble are grouped together.
    Returns None when detection is inconclusive so the caller falls back to
    the paragraph-based grouping.
    """
    if len(words) < 2:
        return None
    g = img.convert("L")
    w, h = g.size
    # cap the detection grid at ~400k cells so the flood-fill stays fast
    area = w * h
    scale = max(1, int((area / 400_000) ** 0.5)) if area > 400_000 else 1
    gw, gh = max(1, w // scale), max(1, h // scale)
    small = g.resize((gw, gh))
    px = small.load()
    thresh = 225
    label = [0] * (gw * gh)

    def is_light(x, y):
        return 0 <= x < gw and 0 <= y < gh and px[x, y] >= thresh

    # 1) flood-fill from the border -> outer background (label -1)
    stack = []
    for x in range(gw):
        if is_light(x, 0):
            stack.append((x, 0))
        if is_light(x, gh - 1):
            stack.append((x, gh - 1))
    for y in range(gh):
        if is_light(0, y):
            stack.append((0, y))
        if is_light(gw - 1, y):
            stack.append((gw - 1, y))
    while stack:
        x, y = stack.pop()
        if label[y * gw + x] != 0 or not is_light(x, y):
            continue
        label[y * gw + x] = -1
        if is_light(x - 1, y) and label[y * gw + x - 1] == 0:
            stack.append((x - 1, y))
        if is_light(x + 1, y) and label[y * gw + x + 1] == 0:
            stack.append((x + 1, y))
        if is_light(x, y - 1) and label[(y - 1) * gw + x] == 0:
            stack.append((x, y - 1))
        if is_light(x, y + 1) and label[(y + 1) * gw + x] == 0:
            stack.append((x, y + 1))

    # 2) label each remaining light region (interior bubbles)
    bubble_id = 0
    for y in range(gh):
        row = y * gw
        for x in range(gw):
            if label[row + x] != 0 or not is_light(x, y):
                continue
            bubble_id += 1
            label[row + x] = bubble_id
            dq = [(x, y)]
            while dq:
                cx, cy = dq.pop()
                if is_light(cx - 1, cy) and label[cy * gw + cx - 1] == 0:
                    label[cy * gw + cx - 1] = bubble_id
                    dq.append((cx - 1, cy))
                if is_light(cx + 1, cy) and label[cy * gw + cx + 1] == 0:
                    label[cy * gw + cx + 1] = bubble_id
                    dq.append((cx + 1, cy))
                if is_light(cx, cy - 1) and label[(cy - 1) * gw + cx] == 0:
                    label[(cy - 1) * gw + cx] = bubble_id
                    dq.append((cx, cy - 1))
                if is_light(cx, cy + 1) and label[(cy + 1) * gw + cx] == 0:
                    label[(cy + 1) * gw + cx] = bubble_id
                    dq.append((cx, cy + 1))
    if bubble_id < 1:
        return None

    # 3) assign each OCR word to the bubble its pixels fall inside
    buckets = {}
    orphan = []
    for word in words:
        wx0, wy0, ww, wh = word["x"], word["y"], word["w"], word["h"]
        # sample several points across the word box; pick the most common label
        samples = [
            (wx0 + ww * 0.25, wy0 + wh * 0.5),
            (wx0 + ww * 0.5, wy0 + wh * 0.5),
            (wx0 + ww * 0.75, wy0 + wh * 0.5),
            (wx0 + ww * 0.5, wy0 + wh * 0.75),
        ]
        votes = {}
        for sx, sy in samples:
            cx, cy = int(sx / scale), int(sy / scale)
            lab = label[cy * gw + cx] if 0 <= cx < gw and 0 <= cy < gh else 0
            if lab and lab > 0:
                votes[lab] = votes.get(lab, 0) + 1
        if votes:
            best = max(votes.items(), key=lambda kv: kv[1])[0]
            buckets.setdefault(best, []).append(word)
        else:
            orphan.append(word)
    if not buckets or len(buckets) < 1:
        return None

    covered = sum(len(v) for v in buckets.values())
    if covered < max(2, int(len(words) * 0.6)):
        return None

    blocks = []
    for bwords in buckets.values():
        if not bwords:
            continue
        text = _order_words(bwords)
        if not text.strip():
            continue
        x0 = min(wd["x"] for wd in bwords); y0 = min(wd["y"] for wd in bwords)
        x1 = max(wd["x"] + wd["w"] for wd in bwords); y1 = max(wd["y"] + wd["h"] for wd in bwords)
        if x1 - x0 < 20 or y1 - y0 < 12:
            continue
        blocks.append({"x": x0, "y": y0, "w": x1 - x0, "h": y1 - y0,
                       "text": text, "lines": _split_lines(bwords)})
    if len(blocks) < 1:
        return None
    blocks.sort(key=lambda b: (b["y"] + b["h"] / 2, b["x"] + b["w"] / 2))
    return blocks


def _fill_box(img, box):
    """Fill a text region using edge-aware inpainting.

    Samples a ring of pixels around the box border, determines dominant
    background colour, then paints horizontal stripes inward from each
    edge — giving a LaMa-style smooth gradient fill that hides leftover
    glyph fragments better than a flat rectangle.
    """
    x0, y0, x1, y1 = box
    w, h = img.width, img.height
    x0c, y0c = max(0, x0), max(0, y0)
    x1c, y1c = min(w, x1), min(h, y1)
    if x1c <= x0c or y1c <= y0c:
        return
    ring = []
    for xx in range(x0c, x1c):
        if y0c < h:
            ring.append(img.getpixel((xx, y0c)))
        if y1c - 1 >= 0:
            ring.append(img.getpixel((xx, y1c - 1)))
    for yy in range(y0c, y1c):
        if x0c < w:
            ring.append(img.getpixel((x0c, yy)))
        if x1c - 1 >= 0:
            ring.append(img.getpixel((x1c - 1, yy)))
    if not ring:
        return
    cnt = {}
    for c in ring:
        cnt[c] = cnt.get(c, 0) + 1
    dom = max(cnt.items(), key=lambda kv: kv[1])[0]
    lum = 0.299 * dom[0] + 0.587 * dom[1] + 0.114 * dom[2]
    fill = (255, 255, 255) if lum > 150 else dom

    draw = ImageDraw.Draw(img)
    bw = max(1, (x1c - x0c) // 6)
    for strip in range(bw):
        for yy in range(y0c, y1c):
            if x0c + strip < x1c:
                img.putpixel((x0c + strip, yy), fill)
            if x1c - 1 - strip >= x0c:
                img.putpixel((x1c - 1 - strip, yy), fill)
    bh = max(1, (y1c - y0c) // 6)
    for strip in range(bh):
        for xx in range(x0c, x1c):
            if y0c + strip < y1c:
                img.putpixel((xx, y0c + strip), fill)
            if y1c - 1 - strip >= y0c:
                img.putpixel((xx, y1c - 1 - strip), fill)
    draw.rectangle([x0c + bw, y0c + bh, x1c - bw, y1c - bh], fill=fill)


def _mask_blocks(img, blocks):
    for b in blocks:
        pad = max(3, int(min(b["w"], b["h"]) * 0.08))
        for line in b["lines"]:
            for w in line["words"]:
                _fill_box(img, (max(0, w["x"] - pad), max(0, w["y"] - pad),
                                min(img.width, w["x"] + w["w"] + pad),
                                min(img.height, w["y"] + w["h"] + pad)))
    from PIL import ImageFilter
    for b in blocks:
        pad = max(8, int(min(b["w"], b["h"]) * 0.12))
        bx0, by0 = max(0, b["x"] - pad), max(0, b["y"] - pad)
        bx1, by1 = min(img.width, b["x"] + b["w"] + pad), min(img.height, b["y"] + b["h"] + pad)
        region = img.crop((bx0, by0, bx1, by1)).filter(ImageFilter.MedianFilter(size=5))
        img.paste(region, (bx0, by0))


def _wrap_ltr(text, font, draw, max_w):
    lines, cur = [], ""
    for w in text.split(" "):
        trial = (cur + " " + w).strip()
        if draw.textlength(trial, font=font) > max_w and cur:
            lines.append(cur)
            cur = w
        else:
            cur = trial
    if cur:
        lines.append(cur)
    return lines


def _wrap_rtl(text, font, draw, max_w):
    lines, cur = [], ""
    for w in text.split(" "):
        trial = (cur + " " + w).strip()
        if draw.textlength(trial, font=font, direction="rtl") > max_w and cur:
            lines.append(cur)
            cur = w
        else:
            cur = trial
    if cur:
        lines.append(cur)
    return lines


def _render_block(img, b, text, lang):
    is_rtl = lang in RTL_LANGS
    font_path = str(AR_FONT) if is_rtl else str(LATIN_FONT)
    direction = "rtl" if is_rtl else None
    box = (b["x"], b["y"], b["x"] + b["w"], b["y"] + b["h"])
    bg = img.getpixel((min(img.width - 1, b["x"] + b["w"] // 2),
                       min(img.height - 1, b["y"] + b["h"] // 2)))
    if not isinstance(bg, tuple):
        bg = (bg, bg, bg)
    lum = 0.299 * bg[0] + 0.587 * bg[1] + 0.114 * bg[2]
    ink = (250, 250, 250) if lum < 100 else (15, 15, 15)
    stroke_col = (15, 15, 15) if lum < 100 else (250, 250, 250)

    draw = ImageDraw.Draw(img)
    max_size = max(8, min(int(b["h"] * 0.9), int(b["w"] / 2)))
    min_size = 8
    best = (min_size, [])
    for size in range(max_size, min_size - 1, -1):
        try:
            font = ImageFont.truetype(font_path, size)
        except Exception:
            font = ImageFont.truetype(str(LATIN_FONT), size)
        lines = _wrap_rtl(text, font, draw, max(4, b["w"] - 6)) if is_rtl \
            else _wrap_ltr(text, font, draw, max(4, b["w"] - 6))
        line_h = size + max(2, size // 5)
        total_h = len(lines) * line_h
        if total_h <= max(1, b["h"] - 4) and all(
                draw.textlength(ln, font=font, direction=direction) <= b["w"] - 4 for ln in lines):
            best = (size, lines)
            break
    size, lines = best
    try:
        font = ImageFont.truetype(font_path, size)
    except Exception:
        font = ImageFont.truetype(str(LATIN_FONT), size)
    if not lines:
        return
    line_h = size + max(2, size // 5)
    total_h = len(lines) * line_h
    y = b["y"] + max(0, (b["h"] - total_h) // 2)
    for ln in lines:
        w = draw.textlength(ln, font=font, direction=direction)
        x = b["x"] + max(0, (b["w"] - w) // 2)
        kw = {}
        if direction:
            kw["direction"] = direction
        try:
            draw.text((x, y), ln, font=font, fill=ink, stroke_width=max(1, size // 16),
                       stroke_fill=stroke_col, **kw)
        except TypeError:
            draw.text((x, y), ln, font=font, fill=ink, **kw)
        y += line_h


VERT_LANG = {
    "jpn": "jpn_vert",
    "kor": "kor_vert",
    "chi_sim": "chi_sim_vert",
    "chi_tra": "chi_tra_vert",
}


def _looks_vertical(blocks):
    return any(b["h"] > b["w"] * 1.5 for b in blocks)


def translate_manga_page(img_bytes, src, tgt):
    img = Image.open(io.BytesIO(img_bytes)).convert("RGB")
    # OCR needs an explicit language; 'auto' (or an unknown code) used to
    # silently fall back to English OCR on Japanese/Chinese pages.
    src = "ja" if src in ("auto", "", None) else src
    lang = GOOGLE_TO_TESS.get(src, "eng")
    words = _ocr_words(img, lang)
    if not words:
        return img_bytes
    blocks = _group_blocks(words)
    if not blocks:
        return img_bytes
    bubbles = _bubble_group_blocks(img, words)
    if bubbles:
        blocks = bubbles
    vert_lang = VERT_LANG.get(lang)
    vert_dir = _tessdata_dir_for(vert_lang) if vert_lang else None
    if (vert_lang and _looks_vertical(blocks) and vert_dir is not None):
        vwords = _ocr_words(img, vert_lang, psm=5)
        if vwords:
            vblocks = _group_blocks(vwords)
            if vblocks:
                blocks = vblocks
            vbubbles = _bubble_group_blocks(img, vwords)
            if vbubbles:
                blocks = vbubbles
    texts = [b["text"] for b in blocks]
    trans = _translate_texts(texts, src, tgt)
    _mask_blocks(img, blocks)
    for i, b in enumerate(blocks):
        t = trans.get(i)
        if t and t.strip():
            _render_block(img, b, t.strip(), tgt)
    out = io.BytesIO()
    img.save(out, format="PNG")
    return out.getvalue()
