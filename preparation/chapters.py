"""Exact source-word chapter ranges, matched to an EPUB's own navigation labels."""
import re
import posixpath
import zipfile
from collections import Counter
from urllib.parse import unquote, urlsplit
from preparation.book_import import xml


def chapter_key(title):
    return re.sub('[^a-z0-9]', '', title.lower())


def chapter_ranges(path, book):
    sections, offset = [], 0
    for section in book['chapters']:
        count = sum(len(re.findall('[A-Za-z]+', p)) for p in section['paragraphs'])
        sections.append(dict(title=section['title'], key=chapter_key(section['title']), start=offset, stop=offset+count))
        offset += count
    if path.suffix.lower() != '.epub':
        return []  # A text-file paragraph boundary is not a chapter boundary.
    labels, links = set(), {}
    def navigation(title, href, origin):
        key=chapter_key(title)
        if not key:return
        labels.add(key)
        target=urlsplit(href)
        if not target.path or target.scheme or target.netloc:return
        path=posixpath.normpath(posixpath.join(posixpath.dirname(origin),unquote(target.path)))
        links.setdefault(path,{})[key]=title
    with zipfile.ZipFile(path) as archive:
        for name in archive.namelist():
            if name.endswith('.ncx'):
                # EPUB2 NCX files normally start with a plain DOCTYPE; drop it
                # (an internal subset or ENTITY is still refused by xml()).
                if archive.getinfo(name).file_size > 4*1024*1024:
                    continue
                data = archive.read(name)
                data = re.sub(rb'<!DOCTYPE[^\[>]*>', b'', data, count=1, flags=re.IGNORECASE)
                try:
                    root = xml(data)
                except ValueError:
                    continue
                for point in root.findall('.//{*}navMap//{*}navPoint'):
                    label=point.find('{*}navLabel/{*}text');content=point.find('{*}content')
                    if label is not None:
                        navigation(label.text or '',content.get('src','') if content is not None else '',name)
            elif name.endswith(('.xhtml', '.html')) and archive.getinfo(name).file_size < 1024*1024:
                # Only XML navigation documents qualify; ordinary HTML headings
                # are already represented by the validated book importer.
                raw = archive.read(name)
                if b'<nav' not in raw or b'toc' not in raw:
                    continue
                try:
                    root = xml(raw)
                except ValueError:
                    continue
                for nav in root.findall('.//{*}nav'):
                    if 'toc' in nav.get('{http://www.idpf.org/2007/ops}type', '').split():
                        for a in nav.findall('.//{*}a'):
                            navigation(''.join(a.itertext()),a.get('href',''),name)
    # Navigation hrefs identify the actual spine section, even when a stylized
    # heading differs from its TOC label. Multiple chapters in one section need
    # fragment mapping and are intentionally not guessed here.
    paths=book.get('section_paths',[])
    if len(paths)==len(sections):
        for section,path in zip(sections,paths):
            matches=links.get(path,{})
            if len(matches)==1:
                section['key'],section['title']=next(iter(matches.items()))
            elif len(matches)>1:
                section['key']=''
    counts = Counter(s['key'] for s in sections)
    chapters = [s for s in sections if s['key'] in labels and counts[s['key']] == 1]
    for i, section in enumerate(chapters):
        section['index'] = i+1
        # A section without a matched heading is not silently absorbed into a
        # named chapter: its words stay outside the chapter-study curriculum.
    return chapters


def chapter_at(chapters, position):
    return next((c for c in chapters if c['start'] <= position < c['stop']), None)


def study_window(plan, window, ahead):
    """Add one sparse vocabulary passage from each of up to three future chapters."""
    if type(ahead) is not int or not 0 <= ahead <= 3:
        raise ValueError('Study look-ahead must be between zero and three chapters')
    current = chapter_at(plan.get('chapters', []), window['source_word'])
    result = dict(window)
    result['chapter_index'] = current['index'] if current else None
    result['future_passages'] = []
    if current and ahead:
        for chapter in plan['chapters']:
            if current['index'] < chapter['index'] <= current['index']+ahead:
                # Use a wholly contained passage when possible, avoiding the
                # boundary's preceding chapter and preserving receipt keys.
                choices = [c for c in plan['chunks'] if chapter['start'] <= c['start'] and c['stop'] <= chapter['stop'] and c['candidates']]
                if choices:
                    result['future_passages'].append(choices[0]['number'])
    result['passages'] = sorted(set(window['passages']) | set(result['future_passages']))
    return result
