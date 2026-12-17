"""Chapter mapping and sparse look-ahead without live services or real book text."""
import copy
import tempfile
import unittest
import zipfile
from pathlib import Path
from preparation.chapters import chapter_ranges, study_window
from preparation.pack import plan_book, make_pack, validate_result
from preparation.cloud import prepare, request_body, decode_response
from preparation.test_preparation import FakeProvider


class ChapterTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.book = self.root / 'chapters.epub'
        self.sections = [{'title': f'Chapter {i}', 'paragraphs': ['She walked beside the river after the long journey. '*60]} for i in range(1,6)]
        with zipfile.ZipFile(self.book, 'w') as z:
            z.writestr('META-INF/container.xml','<container><rootfiles><rootfile full-path="book.opf"/></rootfiles></container>')
            manifest = ''; spine = ''; nav = ''
            for i,section in enumerate(self.sections,1):
                z.writestr(f'c{i}.xhtml',f'<html><body><h1>{section["title"]}</h1><p>{section["paragraphs"][0]}</p></body></html>')
                manifest += f'<item id="c{i}" href="c{i}.xhtml" media-type="application/xhtml+xml"/>'
                spine += f'<itemref idref="c{i}"/>'
                nav += f'<navPoint><navLabel><text>{section["title"]}</text></navLabel><content src="c{i}.xhtml"/></navPoint>'
            z.writestr('book.opf','<package xmlns="http://www.idpf.org/2007/opf"><manifest>'+manifest+'</manifest><spine>'+spine+'</spine></package>')
            z.writestr('toc.ncx','<ncx><navMap>'+nav+'</navMap><pageList><pageTarget><navLabel><text>Page only</text></navLabel></pageTarget></pageList></ncx>')

    def tearDown(self):
        self.temp.cleanup()

    def test_ranges_are_exact_and_ignore_page_list_and_ambiguous_titles(self):
        book={'chapters':copy.deepcopy(self.sections)}
        book['chapters'].insert(1,{'title':'Page only','paragraphs':['one two three']})
        chapters=chapter_ranges(self.book,book)
        self.assertEqual(len(chapters),5)
        self.assertEqual(chapters[0]['stop'],540)
        self.assertEqual(chapters[1]['start'],543)
        book['chapters'].append(copy.deepcopy(book['chapters'][0]))
        self.assertNotIn('chapter1',[c['key'] for c in chapter_ranges(self.book,book)])
        self.assertEqual(chapter_ranges(self.root/'example.txt',book),[])

    def test_sparse_future_selection_stays_in_boundaries_and_horizon(self):
        plan=plan_book(self.book,chunk_words=100,max_entries_per_passage=8)
        window={'source_word':10,'passages':[0,1]}
        result=study_window(plan,window,3)
        self.assertEqual(len(result['future_passages']),3)
        self.assertEqual(result['chapter_index'],1)
        for number,c in zip(result['future_passages'],plan['chapters'][1:4]):
            chunk=plan['chunks'][number]
            self.assertGreaterEqual(chunk['start'],c['start'])
            self.assertLessEqual(chunk['stop'],c['stop'])
        self.assertEqual(study_window(plan,window,0)['passages'],window['passages'])
        self.assertEqual(window,{'source_word':10,'passages':[0,1]},'Input snapshot is immutable')
        for invalid in (-1,4,True,2.5,'3'):
            with self.assertRaises(ValueError):study_window(plan,window,invalid)

    def test_navigation_targets_override_stylized_headings_without_text_changes(self):
        book={'chapters':copy.deepcopy(self.sections),'section_paths':[f'c{i}.xhtml' for i in range(1,6)]}
        for section in book['chapters']:section['title']='Decorative heading'
        chapters=chapter_ranges(self.book,book)
        self.assertEqual([c['key'] for c in chapters],[f'chapter{i}' for i in range(1,6)])
        self.assertEqual(book['chapters'][0]['title'],'Decorative heading')

    def test_chapter_metadata_preserves_receipts_and_anchors(self):
        plan=plan_book(self.book,chunk_words=100,max_entries_per_passage=8)
        old=copy.deepcopy(plan);old.pop('chapters')
        provider=FakeProvider()
        prepare(old,self.root/'cache','gpt-6-luna',provider,passage_numbers={0})
        calls=provider.calls
        result=prepare(plan,self.root/'cache','gpt-6-luna',provider,passage_numbers={0})
        self.assertEqual(provider.calls,calls,'Chapter metadata must not rebill cached requests')
        import json
        pack=json.loads(Path(result['pack']).read_text())
        self.assertEqual(len(pack['chapters']),5)
        self.assertEqual(pack['entries'][0]['chapter_index'],1)
        self.assertEqual(request_body(old['chunks'][0],'gpt-6-luna'),request_body(plan['chunks'][0],'gpt-6-luna'))

    def test_epub3_navigation(self):
        book={'chapters':self.sections}
        nav=self.root/'nav.epub'
        with zipfile.ZipFile(nav,'w') as z:
            z.writestr('nav.xhtml','<html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops"><body><nav epub:type="toc"><a>Chapter <span>3</span></a></nav><nav epub:type="page-list"><a>Chapter 2</a></nav></body></html>')
        self.assertEqual([c['key'] for c in chapter_ranges(nav,book)],['chapter3'])


if __name__=='__main__':unittest.main()
