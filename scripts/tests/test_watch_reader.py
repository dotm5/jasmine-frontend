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

    def test_hybrid_reuse_and_frame(self):
        row = watch_reader.parse("event=page page=23 factor=4 mode=prefetch status=ok engine=Cache "
                                 "native_us=77177 compute_us=0 ready_us=196352 queue_us=22 "
                                 "passes=0 tiles=0 model=DS gpu=NIS gpu_us=77071 format=RGBA "
                                 "hit2=1 hit4=0 cache_bytes=140247040 blocks=0 color=0")
        self.assertEqual((row["hit2"], row["hit4"], row["gpu_us"]), ("1", "0", "77071"))
        self.assertEqual(row["engine"], "Cache")
        frame = watch_reader.parse("event=frame page=23 mode=visible publish_us=14805 since_request_us=1099037")
        self.assertEqual(frame["publish_us"], "14805")
        self.assertIsNone(watch_reader.parse("event=frame page=23"))
        self.assertIsNone(watch_reader.parse("event=timing raster_us=500"))

    def test_direct_texture_and_warm_origin(self):
        warm = watch_reader.parse("event=warm origin=detail device=npu mask=3 warm_us=501000")
        self.assertEqual((warm['origin'], warm['device']), ('detail', 'npu'))
        row = watch_reader.parse("event=page page=1 factor=4 mode=visible status=ok engine=HTP "
                                 "native_us=100 compute_us=10 ready_us=222 queue_us=8 "
                                 "passes=1 tiles=24 direct=1 surface_us=52 copy_us=0")
        self.assertEqual((row['direct'], row['surface_us'], row['copy_us']), ('1','52','0'))

    def test_gpu_import_is_independent_of_window_or_memfd(self):
        e = ('event=page page=22 factor=4 mode=visible status=ok engine=HTP '
             'native_us=100 compute_us=10 ready_us=222 queue_us=8 passes=1 tiles=48 ')
        for value in ('0','1'):
            row = watch_reader.parse(e + 'direct=1 shared=0 gpu_shared=' + value)
            self.assertEqual((row['direct'],row['shared'],row['gpu_shared']),('1','0',value))
        self.assertEqual(watch_reader.parse(e)['gpu_shared'], '')

    def test_transfer_and_preparation(self):
        warm = watch_reader.parse("event=warm mask=3 disk=1 warm_us=430110")
        self.assertEqual((warm["mask"], warm["disk"], warm["warm_us"]), ("3", "1", "430110"))
        self.assertIsNone(watch_reader.parse("event=warm mask=3"))
        row = watch_reader.parse("event=page page=1 factor=4 mode=visible status=ok engine=HTP "
                                 "native_us=1000 compute_us=200 ready_us=5300 queue_us=80 "
                                 "passes=1 tiles=24 focused=1 read_us=500 copy_us=600 upload_us=1120 shared=1")
        self.assertEqual((row["focused"],row["copy_us"],row["upload_us"]), ("1","600","1120"))

    def test_parallel_job_keeps_lock_and_order_waits(self):
        row = watch_reader.parse("event=page page=2 factor=4 mode=visible status=ok engine=HTP "
                                 "native_us=168020 compute_us=70000 ready_us=301000 queue_us=35010 "
                                 "passes=1 tiles=24 paired=1 npu_wait_us=18000 gpu_wait_us=1000 order_us=15900")
        self.assertEqual((row["paired"], row["gpu_wait_us"], row["npu_wait_us"], row["order_us"]),
                         ("1", "1000", "18000", "15900"))

    def test_unrelated_and_truncated_lines_are_dropped(self):
        self.assertIsNone(watch_reader.parse("unrelated log message"))
        self.assertIsNone(watch_reader.parse("event=page page=1 mode=visible status=ok"))
