"""Book import (preparation/book_import.py): the tests kept from the retired browser reader."""
import io
import unittest
import zipfile

from preparation.book_import import import_book


def epub(chapters=None, order=None, extra=None, encrypted=None):
    chapters = chapters or {"one": "<h1>First</h1><p>A book by the river.</p>", "two": "<h1>Second</h1><p>Tea and bread.</p>"}
    order = order or list(chapters)
    out = io.BytesIO()
    with zipfile.ZipFile(out, 'w') as z:
        z.writestr('mimetype','application/epub+zip')
        z.writestr('META-INF/container.xml','<container xmlns="urn:oasis:names:tc:opendocument:xmlns:container"><rootfiles><rootfile full-path="OPS/book.opf"/></rootfiles></container>')
        manifest = ''.join(f'<item id="{id}" href="{id}.xhtml" media-type="application/xhtml+xml"/>' for id in chapters)
        spine = ''.join(f'<itemref idref="{id}"/>' for id in order)
        z.writestr('OPS/book.opf',f'<package xmlns="http://www.idpf.org/2007/opf"><metadata xmlns:dc="http://purl.org/dc/elements/1.1/"><dc:title>Tea &amp; books</dc:title><dc:creator>Test Author</dc:creator></metadata><manifest>{manifest}</manifest><spine>{spine}</spine></package>')
        for id, content in chapters.items():z.writestr('OPS/'+id+'.xhtml','<html><body>'+content+'</body></html>')
        if extra:
            for name,content in extra.items():z.writestr(name,content)
        if encrypted:z.writestr('META-INF/encryption.xml',f'<encryption><EncryptionMethod Algorithm="{encrypted}"/></encryption>')
    return out.getvalue()


class BookTests(unittest.TestCase):
    def test_txt_unicode_and_stable_pagination(self):
        text='A book by the river.\n\n'+('Tea and bread. '*300)+'\n\n中文 and café.'
        a=import_book('test.txt',text.encode());b=import_book('again.txt',text.encode())
        self.assertEqual(a['id'],b['id'])
        self.assertGreater(len(a['pages']),3)
        self.assertTrue(any('中文' in p for page in a['pages'] for p in page['paragraphs']))
        self.assertEqual(a['wordCount'],907)

    def test_epub_spine_order_and_inline_spacing(self):
        book=import_book('a.epub',epub({'one':'<p>A <em>book</em> &amp; tea.</p>','two':'<p>Last comes first.</p>'},['two','one']))
        self.assertEqual(book['chapters'][0]['paragraphs'],['Last comes first.'])
        self.assertEqual(book['chapters'][1]['paragraphs'],['A book & tea.'])
        self.assertEqual(book['title'],'Tea & books')

    def test_scripts_and_styles_not_imported(self):
        book=import_book('a.epub',epub({'one':'<script>fetch("bad")</script><style>body{}</style><p>Safe <b>book</b>.</p>'}))
        self.assertEqual(book['chapters'][0]['paragraphs'],['Safe book.'])

    def test_zip_traversal_and_drm_rejected(self):
        with self.assertRaisesRegex(ValueError,'unsafe'):import_book('bad.epub',epub(extra={'../escape':'bad'}))
        with self.assertRaisesRegex(ValueError,'encrypted'):import_book('bad.epub',epub(encrypted='http://www.w3.org/2001/04/xmlenc#aes128-cbc'))
        self.assertTrue(import_book('fonts.epub',epub(encrypted='http://www.idpf.org/2008/embedding'))['pages'])

    def test_unsupported_and_empty_inputs(self):
        for filename,data in [('bad.pdf',b'pdf'),('empty.txt',b' '),('bad.epub',b'not a zip')]:
            with self.assertRaises(ValueError):import_book(filename,data)


if __name__ == "__main__":
    unittest.main()
