"""Book import for the preparation pipeline: TXT and EPUB to chapters of paragraphs (the reference the relay's
TypeScript port in relay/src/prepare/epub.ts is tested against). Formerly part of the retired browser reader."""
from __future__ import annotations

import hashlib
import io
import json
import posixpath
import re
import time
import zipfile
from html.parser import HTMLParser
from pathlib import Path
from urllib.parse import unquote, urlsplit
from xml.etree import ElementTree as ET

WORD = re.compile(r"[A-Za-z]+(?:['’][A-Za-z]+)*")
MAX_UPLOAD = 30 * 1024 * 1024
MAX_TEXT = 3 * 1024 * 1024


def make_book(title, author, chapters, source="import", identifier=None):
    if not isinstance(title, str) or not title.strip():
        title = "Untitled book"
    clean = []
    text_size = 0
    for chapter in chapters:
        paragraphs = []
        for paragraph in chapter.get("paragraphs", []):
            p = " ".join(clean_text(str(paragraph)).split())
            if not p:
                continue
            text_size += len(p.encode("utf-8"))
            if text_size > MAX_TEXT:
                raise ValueError("This prototype accepts up to 3 MB of book text.")
            # Stable chunks: settings and language changes never move the reading location.
            parts = list(re.finditer(r"\S+", p))
            for start in range(0, len(parts), 150):
                end = min(start + 150, len(parts))
                paragraphs.append(p[parts[start].start():parts[end - 1].end()])
        if paragraphs:
            clean.append({"title": str(chapter.get("title") or f"Chapter {len(clean)+1}")[:300], "paragraphs": paragraphs})
    if not clean:
        raise ValueError("No readable text was found in this book.")
    pages = []
    for ci, chapter in enumerate(clean):
        page, count = [], 0
        for paragraph in chapter["paragraphs"]:
            words = len(WORD.findall(paragraph))
            if page and count + words > 190:
                pages.append({"chapter": ci, "title": chapter["title"], "paragraphs": page})
                page, count = [], 0
            page.append(paragraph)
            count += words
        if page:
            pages.append({"chapter": ci, "title": chapter["title"], "paragraphs": page})
    payload = json.dumps(clean, ensure_ascii=False, sort_keys=True)
    return {"id": identifier or "book-" + hashlib.sha256(payload.encode()).hexdigest()[:20],
            "title": clean_text(title.strip())[:300], "author": clean_text(str(author or "Unknown author"))[:300], "source": source,
            "chapters": clean, "pages": pages, "wordCount": sum(len(WORD.findall(p)) for c in clean for p in c["paragraphs"]), "createdAt": int(time.time())}


def clean_text(text):
    return "".join(c for c in text if c in "\n\r\t" or 0x20 <= ord(c) <= 0xD7FF or 0xE000 <= ord(c) <= 0xFFFD or 0x10000 <= ord(c) <= 0x10FFFF)


def xml(data):
    if b"<!ENTITY" in data.upper() or b"<!DOCTYPE" in data.upper():
        raise ValueError("This book contains an unsupported XML declaration.")
    try:
        return ET.fromstring(data)
    except ET.ParseError as exc:
        raise ValueError("The EPUB contains invalid XML.") from exc


class TextExtractor(HTMLParser):
    blocks = {"p", "div", "section", "article", "li", "blockquote", "h1", "h2", "h3", "h4", "pre", "tr"}
    ignored = {"script", "style", "noscript", "svg", "math", "iframe", "object", "template"}

    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.paragraphs, self.parts, self.skip = [], [], []
        self.heading, self.title = False, ""

    def flush(self):
        text = " ".join("".join(self.parts).split())
        if text:
            self.paragraphs.append(text)
            if self.heading and not self.title:
                self.title = text
        self.parts = []

    def handle_starttag(self, tag, attrs):
        if self.skip:
            if tag in self.ignored:
                self.skip.append(tag)
            return
        if tag in self.ignored:
            self.skip.append(tag)
            return
        if tag in self.blocks or tag == "br":
            self.flush()
        if tag in {"h1", "h2"}:
            self.heading = True

    def handle_endtag(self, tag):
        if self.skip:
            if tag == self.skip[-1]:
                self.skip.pop()
            return
        if tag in self.blocks:
            self.flush()
        if tag in {"h1", "h2"}:
            self.heading = False

    def handle_data(self, data):
        if not self.skip:
            self.parts.append(data)


def import_book(filename, data):
    if not data or len(data) > MAX_UPLOAD:
        raise ValueError("Choose a non-empty book smaller than 30 MB.")
    suffix = Path(filename).suffix.lower()
    if suffix == ".txt":
        try:
            text = data.decode("utf-16" if data.startswith((b"\xff\xfe", b"\xfe\xff")) else "utf-8-sig")
        except UnicodeError as exc:
            raise ValueError("Please save the text file as UTF-8 or UTF-16 and try again.") from exc
        paragraphs = re.split(r"\n\s*\n", text.replace("\r\n", "\n"))
        return make_book(Path(filename).stem, "Imported text", [{"title": "Your book", "paragraphs": paragraphs}])
    if suffix != ".epub":
        raise ValueError("Choose a TXT or DRM-free EPUB file.")
    try:
        archive = zipfile.ZipFile(io.BytesIO(data))
    except zipfile.BadZipFile as exc:
        raise ValueError("This file is not a readable EPUB archive.") from exc
    with archive as z:
        infos = z.infolist()
        if len(infos) > 5000 or sum(i.file_size for i in infos) > 80 * 1024 * 1024:
            raise ValueError("The expanded EPUB is too large for this prototype.")
        names = set()
        for info in infos:
            if info.filename.startswith("/") or ".." in info.filename.split("/") or "\\" in info.filename or info.filename in names:
                raise ValueError("The EPUB contains an unsafe or duplicate archive path.")
            if info.flag_bits & 1:
                raise ValueError("Encrypted EPUB files are not supported.")
            names.add(info.filename)

        def read(name):
            if name not in names or z.getinfo(name).file_size > 16 * 1024 * 1024:
                raise ValueError("An EPUB resource is missing or too large.")
            return z.read(name)

        if "META-INF/encryption.xml" in names:
            encryption = xml(read("META-INF/encryption.xml"))
            for element in encryption.iter():
                if element.tag.endswith("EncryptionMethod") and element.get("Algorithm") not in {
                    "http://www.idpf.org/2008/embedding", "http://ns.adobe.com/pdf/enc#RC"}:
                    raise ValueError("This EPUB has encrypted content. Import a DRM-free edition.")
        container = xml(read("META-INF/container.xml"))
        roots = container.findall(".//{*}rootfile")
        if not roots:
            raise ValueError("The EPUB has no package document.")
        opf_path = roots[0].get("full-path", "")
        package = xml(read(opf_path))
        title = package.find(".//{http://purl.org/dc/elements/1.1/}title")
        author = package.find(".//{http://purl.org/dc/elements/1.1/}creator")
        manifest = {i.get("id"): i for i in package.findall(".//{*}manifest/{*}item")}
        chapters, section_paths = [], []
        for ref in package.findall(".//{*}spine/{*}itemref"):
            if ref.get("linear") == "no":
                continue
            item = manifest.get(ref.get("idref"))
            if item is None or "nav" in item.get("properties", "").split():
                continue
            if item.get("media-type") not in ("application/xhtml+xml", "text/html"):
                continue
            href = urlsplit(item.get("href", ""))
            if href.scheme or href.netloc:
                raise ValueError("Remote EPUB chapters are not supported.")
            path = posixpath.normpath(posixpath.join(posixpath.dirname(opf_path), unquote(href.path)))
            if path.startswith(("../", "/")):
                raise ValueError("An EPUB chapter points outside the archive.")
            parser = TextExtractor()
            try:
                parser.feed(read(path).decode("utf-8-sig"))
            except UnicodeError as exc:
                raise ValueError("An EPUB chapter is not encoded as UTF-8.") from exc
            parser.flush()
            chapters.append({"title": parser.title or f"Chapter {len(chapters)+1}", "paragraphs": parser.paragraphs})
            if any(clean_text(p).strip() for p in parser.paragraphs):
                section_paths.append(path)
        book = make_book(title.text if title is not None else Path(filename).stem,
                         author.text if author is not None else "Unknown author", chapters)
        # Add source identity only after the legacy text/ID calculation. Chapter
        # preparation can match navigation links without changing any receipts.
        book['section_paths'] = section_paths
        return book
