import hashlib
import json
import tempfile
import unittest
from pathlib import Path

from preparation.cloud import CloudError, book_lock, decode_response, prepare, request_body
from preparation.pack import estimate, koreader_md5, make_pack, plan_book, validate_result, validate_partial_result


class FakeProvider:
    def __init__(self, mode="ok"):
        self.calls, self.mode = 0, mode

    def complete(self, body):
        self.calls += 1
        if self.mode == "timeout":
            raise CloudError("Simulated timeout")
        user = json.loads(body["input"])
        c = next(c for c in user["candidates"] if c["english"].lower() == "river")
        result = {"entries": [{**c, "gloss": "natural flowing water", "fr": "rivière",
                   "fr_note": "feminine noun", "zh": "河流", "pinyin": "hé liú", "zh_note": ""}]}
        response = {"status": "completed", "usage": {"input_tokens": 1000, "output_tokens": 100},
            "output": [{"type": "message", "content": [{"type": "output_text", "text": json.dumps(result)}]}]}
        if self.mode == "invalid":
            result["entries"][0]["index"] = -1
            response["output"][0]["content"][0]["text"] = json.dumps(result)
        if self.mode == "refuse":
            response["output"][0]["content"] = [{"type": "refusal", "refusal": "No"}]
        return response


class PreparationTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.root = Path(self.temp.name)
        self.book = self.root / "walk.txt"
        self.book.write_text("She walked beside the river after the long journey. " * 30)
        self.plan = plan_book(self.book, chunk_words=100)

    def tearDown(self):
        self.temp.cleanup()

    def test_koreader_hash_uses_sparse_windows(self):
        data = bytes(range(256)) * 500
        expected = hashlib.md5(b"".join(data[o:o+1024] for o in [0, 1024, 4096, 16384, 65536])).hexdigest()
        self.assertEqual(koreader_md5(data), expected)
        self.assertNotEqual(expected, hashlib.md5(data).hexdigest())

    def test_context_derived_from_source_and_exact_candidate_required(self):
        chunk = self.plan["chunks"][0]
        response = FakeProvider().complete(request_body(chunk, "gpt-6-luna"))
        raw = decode_response(response)
        entries = validate_result(raw, chunk, self.plan["words"])
        self.assertEqual(entries[0]["before"], "she walked beside the")
        self.assertEqual(entries[0]["after"], "after the long journey she walked")
        raw["entries"][0]["english"] = "bank"
        with self.assertRaises(ValueError):
            validate_result(raw, chunk, self.plan["words"])
        # The study card shows the sentence as written; requests stay unchanged.
        raw["entries"][0]["english"] = "river"
        self.assertEqual(validate_result(raw, chunk, self.plan["words"])[0]["sentence"],
                         "She walked beside the river after the long journey.")
        self.assertNotIn("sentences", request_body(chunk, "gpt-6-luna")["input"])

    def test_contractions_not_candidates(self):
        self.book.write_text("Don't re-enter the reader's room. Flowers brighten every window.")
        candidates = plan_book(self.book)["chunks"][0]["candidates"]
        self.assertFalse({"Don", "enter", "reader"}.intersection(c["english"] for c in candidates))

    def test_partial_validation_keeps_exact_occurrences_only(self):
        chunk=self.plan['chunks'][0]
        result=decode_response(FakeProvider().complete(request_body(chunk,'gpt-6-luna')))
        good=result['entries'][0]
        bad={**good,'english':'rivers'}
        entries,rejected=validate_partial_result({'entries':[bad,good,good]},chunk,self.plan['words'])
        self.assertEqual(len(entries),1)
        self.assertEqual(entries[0]['word'],'river')
        self.assertEqual(len(rejected),2)
        with self.assertRaises(ValueError):
            validate_partial_result({'entries':[bad]},chunk,self.plan['words'])
        # More words than allowed: the passage is kept, the extras stay in English.
        entries,rejected=validate_partial_result({'entries':[good]*(chunk['max_entries']+1)},chunk,self.plan['words'])
        self.assertEqual(len(entries),1)
        self.assertEqual(len(rejected),chunk['max_entries'])

    def test_partial_receipt_reused_without_rebilling(self):
        class Partial(FakeProvider):
            def complete(self,body):
                response=super().complete(body)
                content=response['output'][0]['content'][0]
                value=json.loads(content['text'])
                value['entries'].append({**value['entries'][0],'english':'rivers'})
                content['text']=json.dumps(value)
                return response
        client=Partial()
        first=prepare(self.plan,self.root/'partial','gpt-6-luna',client,passage_numbers={0})
        second=prepare(self.plan,self.root/'partial','gpt-6-luna',client,passage_numbers={0})
        self.assertEqual(client.calls,1)
        self.assertIsNone(first['stopped_reason'])
        self.assertEqual(first['skipped_entries'],1)
        self.assertEqual(second['entries'],1)

    def test_resume_does_not_repeat_completed_requests(self):
        provider = FakeProvider()
        first = prepare(self.plan, self.root, "gpt-6-luna", provider, max_passages=1)
        self.assertFalse(first["complete"])
        self.assertEqual(provider.calls, 1)
        full = prepare(self.plan, self.root, "gpt-6-luna", provider)
        self.assertTrue(full["complete"])
        self.assertEqual(provider.calls, len(self.plan["chunks"]))
        again = prepare(self.plan, self.root, "gpt-6-luna", provider)
        self.assertEqual(again["new_requests"], 0)
        self.assertEqual(provider.calls, len(self.plan["chunks"]))
        self.assertEqual(Path(full["pack"]).stat().st_mode & 0o777, 0o600)

    def test_window_progress_counts_only_selected_passages_even_when_cached(self):
        provider=FakeProvider()
        prepare(self.plan,self.root,'gpt-6-luna',provider,passage_numbers={2})
        reports=[]
        prepare(self.plan,self.root,'gpt-6-luna',provider,passage_numbers={0,1},
                window_progress=lambda done,total:reports.append((done,total)))
        self.assertEqual(reports,[(0,2),(1,2),(2,2)])
        calls=provider.calls;reports.clear()
        prepare(self.plan,self.root,'gpt-6-luna',provider,passage_numbers={0,1},
                window_progress=lambda done,total:reports.append((done,total)))
        self.assertEqual(reports,[(0,2),(1,2),(2,2)])
        self.assertEqual(provider.calls,calls)

    def test_timeout_retains_reservation_and_never_blindly_retries(self):
        provider = FakeProvider("timeout")
        first = prepare(self.plan, self.root, "gpt-6.1-sol", provider)
        self.assertGreater(first["book_spend_estimate_or_reserved_usd"], 0)
        second = prepare(self.plan, self.root, "gpt-6.1-sol", provider)
        self.assertEqual(provider.calls, 1)
        self.assertEqual(first["book_spend_estimate_or_reserved_usd"], second["book_spend_estimate_or_reserved_usd"])

    def test_windows_preserve_later_cached_sections_when_pilot_stops(self):
        provider = FakeProvider()
        later = prepare(self.plan, self.root, "gpt-6-luna", provider, passage_numbers={2})
        self.assertEqual(later["prepared_passages"], 1)
        earlier = prepare(self.plan, self.root, "gpt-6-luna", provider,
                          passage_numbers={0, 1}, max_passages=1)
        self.assertEqual(earlier["prepared_passages"], 2)
        self.assertEqual(json.loads(Path(earlier["pack"]).read_text())["prepared_sections"], 2)
        self.assertEqual(provider.calls, 2)
        again = prepare(self.plan, self.root, "gpt-6-luna", provider, passage_numbers={0, 2})
        self.assertEqual(again["new_requests"], 0)
        self.assertEqual(again["prepared_passages"], 2)
        finished = prepare(self.plan, self.root, "gpt-6-luna", provider, passage_numbers={1})
        self.assertTrue(finished["complete"])
        self.assertEqual(provider.calls, 3)

    def test_pending_other_window_retains_reservation_without_blocking(self):
        failed = prepare(self.plan, self.root, "gpt-6-luna", FakeProvider("timeout"), passage_numbers={0})
        provider = FakeProvider()
        result = prepare(self.plan, self.root, "gpt-6-luna", provider, passage_numbers={2})
        self.assertEqual(provider.calls, 1)
        self.assertEqual(result["prepared_passages"], 1)
        self.assertIsNone(result["stopped_reason"])
        self.assertGreater(result["book_spend_estimate_or_reserved_usd"],
                           failed["book_spend_estimate_or_reserved_usd"])
        blocked = prepare(self.plan, self.root, "gpt-6-luna", provider, passage_numbers={0, 1})
        self.assertEqual(provider.calls, 1)
        self.assertEqual(blocked["prepared_passages"], 1)
        self.assertIn("no receipt", blocked["stopped_reason"])

    def test_sparse_allowance_and_window_estimate(self):
        sparse = plan_book(self.book, chunk_words=100, max_entries_per_passage=3)
        self.assertTrue(all(c["max_entries"] == 3 for c in sparse["chunks"]))
        cost = estimate(sparse, "gpt-6-luna", {1, 2})
        self.assertEqual(cost["passages"], 2)
        self.assertEqual(cost["maximum_prepared_occurrences"], 6)
        self.assertLess(cost["estimated_usd"][1], estimate(self.plan, "gpt-6-luna")["estimated_usd"][1])
        for invalid in (0, 81, True, 2.5):
            with self.assertRaises(ValueError):
                plan_book(self.book, max_entries_per_passage=invalid)

    def test_changed_allowance_does_not_overwrite_previous_pack(self):
        provider = FakeProvider()
        first = prepare(self.plan, self.root, "gpt-6-luna", provider, passage_numbers={2})
        original = Path(first["pack"]).read_bytes()
        sparse = plan_book(self.book, chunk_words=100, max_entries_per_passage=3)
        changed = prepare(sparse, self.root, "gpt-6-luna", provider, passage_numbers={0})
        self.assertNotEqual(first["pack"], changed["pack"])
        self.assertEqual(Path(first["pack"]).read_bytes(), original)

    def test_invalid_scope_never_calls_provider(self):
        provider = FakeProvider()
        for invalid in (set(), {-1}, {3}, {True}, {0.0}):
            with self.assertRaises(ValueError):
                prepare(self.plan, self.root, "gpt-6-luna", provider, passage_numbers=invalid)
        self.assertEqual(provider.calls, 0)

    def test_optional_limit_stops_before_request_and_covers_other_models(self):
        provider = FakeProvider()
        result = prepare(self.plan, self.root, "gpt-6-luna", provider, budget_usd=.0000001)
        self.assertEqual(provider.calls, 0)
        self.assertFalse(result["complete"])
        spent = prepare(self.plan, self.root, "gpt-6.1-sol", provider, max_passages=1)
        result = prepare(self.plan, self.root, "gpt-6-luna", provider,
                         budget_usd=spent["book_spend_estimate_or_reserved_usd"])
        self.assertEqual(result["new_requests"], 0)

    def test_invalid_and_refused_responses_remain_charged_and_are_not_retried(self):
        for mode in ("invalid", "refuse"):
            provider = FakeProvider(mode)
            root = self.root / mode
            result = prepare(self.plan, root, "gpt-6-luna", provider)
            self.assertFalse(result["complete"])
            self.assertEqual(result["entries"], 0)
            self.assertGreater(result["book_spend_estimate_or_reserved_usd"], 0)
            prepare(self.plan, root, "gpt-6-luna", provider)
            self.assertEqual(provider.calls, 1)

    def test_concurrent_job_refused(self):
        with book_lock(self.root / self.plan["book"]["sha256"]):
            with self.assertRaises(CloudError):
                prepare(self.plan, self.root, "gpt-6-luna", FakeProvider())

    def test_conflicting_same_context_is_removed(self):
        chunk = self.plan["chunks"][0]
        entries = validate_result(decode_response(FakeProvider().complete(request_body(chunk, "gpt-6-luna"))),
                                  chunk, self.plan["words"])
        changed = json.loads(json.dumps(entries))
        changed[0]["fr"]["text"] = "fleuve"
        pack = make_pack(self.plan, {"0": entries, "1": changed}, "fake", "fake")
        self.assertEqual(pack["entries"], [])
        self.assertEqual(pack["conflicting_contexts_skipped"], 1)

    def test_response_request_does_not_enable_tools_or_storage(self):
        body = request_body(self.plan["chunks"][0], "gpt-6.1-sol")
        self.assertFalse(body["store"])
        self.assertNotIn("tools", body)
        self.assertTrue(body["text"]["format"]["strict"])


if __name__ == "__main__":
    unittest.main()
