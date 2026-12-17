"""python3 -m preparation.cli BOOK [--live] [--max-passages 1]."""
import argparse
import json
import os
from pathlib import Path

from .cloud import OpenAI, prepare
from .credentials import openai_key
from .pack import PRICES, estimate, plan_book

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description="Estimate or prepare offline French/Mandarin/Spanish exposure for KOReader.")
    parser.add_argument("book", type=Path)
    parser.add_argument("--model", choices=PRICES, default="gpt-6-luna")
    parser.add_argument("--live", action="store_true", help="Send passages to OpenAI using the configured API key.")
    parser.add_argument("--language", choices=("fr", "zh", "es", "both", "all"), default="both")
    parser.add_argument("--max-passages", type=int, help="Prepare a small pilot; resume later without repeating completed requests.")
    parser.add_argument("--budget", type=float, help="Optional estimated per-book USD limit, including earlier model runs.")
    parser.add_argument("--start-passage", type=int, default=0, help="First passage in the read-ahead window (zero-based, 400 words each).")
    parser.add_argument("--window-passages", type=int, default=4, help="Read-ahead window size; default 4 passages, about 1,600 source words.")
    parser.add_argument("--word-allowance", type=int, default=8, help="Maximum translated occurrences per 400-word passage; default 8.")
    parser.add_argument("--whole-book", action="store_true", help="Explicitly prepare all passages instead of a read-ahead window.")
    args = parser.parse_args()
    try:
        plan = plan_book(args.book, max_entries_per_passage=args.word_allowance)
        languages = ("fr", "zh", "es") if args.language == "all" else (("fr", "zh") if args.language == "both" else (args.language,))
        if args.start_passage < 0 or args.start_passage >= len(plan["chunks"]) or args.window_passages < 1:
            raise ValueError("Choose an existing start passage and a positive window size.")
        if args.whole_book and args.start_passage:
            raise ValueError("Whole-book mode cannot be combined with a nonzero start passage.")
        selected = None if args.whole_book else set(range(args.start_passage,
            min(len(plan["chunks"]), args.start_passage + args.window_passages)))
        if not args.live:
            print(json.dumps({"book": plan["book"]["title"], "words": plan["book"]["word_count"],
                "network_requests": 0, "scope": "whole book" if selected is None else "read-ahead window",
                "selected_passages": sorted(selected) if selected is not None else "all",
                "estimates": [estimate(plan, m, selected,languages) for m in PRICES]}, indent=2))
            return
        key = openai_key(ROOT)
        result = prepare(plan, ROOT / "local" / "translations", args.model, OpenAI(key),
                         args.budget, args.max_passages,
                         report=lambda n, total: print(f"Prepared {n}/{total} book passages", flush=True),
                         passage_numbers=selected,languages=languages)
        print(json.dumps(result, indent=2))
    except (ValueError, OSError, RuntimeError) as exc:
        parser.exit(1, str(exc) + "\n")


if __name__ == "__main__":
    main()
