import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import watch_reader


class ReaderTraceTest(unittest.TestCase):
    def test_page_and_cache_events(self):
        row = watch_reader.parse("event=page page=8 factor=4 mode=prefetch status=ok engine=HTP "
                                 "native_us=453654 compute_us=207634 ready_us=481049 queue_us=1500 "
                                 "passes=2 tiles=350")
        self.assertEqual(row["engine"], "HTP")
        self.assertEqual(row["page"], "8")
        self.assertEqual(row["passes"], "2")
        self.assertEqual(watch_reader.parse("event=cache_hit page=8")["event"], "cache_hit")
        self.assertEqual(watch_reader.parse("event=pace mode=skip page=28")["mode"], "skip")

    def test_unrelated_and_truncated_lines_are_dropped(self):
        self.assertIsNone(watch_reader.parse("unrelated log message"))
        self.assertIsNone(watch_reader.parse("event=page page=1 mode=visible status=ok"))
