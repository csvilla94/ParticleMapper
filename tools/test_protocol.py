#!/usr/bin/env python3
"""Protocol tests: test vectors, and a real loopback session (test sender → fake receiver) that
pairs with a PIN, reconnects with the stored token, and checks the H.264 stream decodes.

    python3 -m unittest tools/test_protocol.py -v
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import pm_protocol as P  # noqa: E402
import make_test_vectors  # noqa: E402

VECTORS = os.path.join(os.path.dirname(HERE), "protocol", "test-vectors.json")


class Vectors(unittest.TestCase):
    def test_file_matches_reference(self):
        with open(VECTORS) as f:
            self.assertEqual(json.load(f), json.loads(json.dumps(make_test_vectors.build())))

    def test_clock_sync_picks_lowest_rtt(self):
        v = make_test_vectors.build()["clockSync"]
        c = P.ClockSync()
        for s in v["samples"]:
            c.add(*s)
        self.assertEqual(c.rtt_us, v["expectedRttUs"])
        self.assertEqual(c.offset_us, v["expectedOffsetUs"])

    def test_token_roundtrip(self):
        p = make_test_vectors.build()["pairing"]
        key = bytes.fromhex(p["pinKey"])
        self.assertEqual(P.unwrap_token(key, bytes.fromhex(p["wrappedToken"])).hex(), p["token"])

    def test_wrong_pin_gives_different_proof(self):
        p = make_test_vectors.build()["pairing"]
        key = P.pin_key("654321", bytes.fromhex(p["nonceS"]), bytes.fromhex(p["nonceR"]))
        self.assertNotEqual(P.pin_receiver_proof(key, p["deviceId"]).hex(), p["pinReceiverProof"])


@unittest.skipUnless(shutil.which("ffmpeg"), "needs ffmpeg")
class Loopback(unittest.TestCase):
    def run_pair(self, tmp, port, pin_for_sender, frames=90, extra=()):
        sender = subprocess.Popen(
            [sys.executable, os.path.join(HERE, "pm_testsender.py"), "--port", str(port), "--once",
             "--size", "640x360", "--fps", "30", "--bitrate", "1500", "--frames", str(frames),
             "--state", os.path.join(tmp, "studio.json"), "--quiet", *extra]
            + (["--pin", pin_for_sender] if pin_for_sender else []),
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        time.sleep(0.8)
        dump = os.path.join(tmp, f"dump{port}.h264")
        recv = subprocess.run(
            [sys.executable, os.path.join(HERE, "pm_fakereceiver.py"), "127.0.0.1", "--port", str(port),
             "--fixed-pin", "424242", "--state", os.path.join(tmp, "recv.json"), "--quiet",
             "--expect-frames", str(frames - 5), "--dump", dump, "--device-id", "loopback-dev"],
            capture_output=True, text=True, timeout=60)
        sender_out, _ = sender.communicate(timeout=15)
        lines = recv.stdout.strip().splitlines()
        try:
            summary = json.loads(lines[-1]) if lines else {}
        except ValueError:
            summary = {}
        return recv.returncode, summary, dump, sender_out

    def test_pin_then_token_then_decodable(self):
        with tempfile.TemporaryDirectory() as tmp:
            code, s, dump, log = self.run_pair(tmp, 47911, "424242")
            self.assertEqual(code, 0, (s, log))
            self.assertEqual(s["auth"], "pin")
            self.assertEqual(s["errors"], [])
            # second connection: no PIN given to the sender, so only the stored token can work
            code, s2, dump2, log2 = self.run_pair(tmp, 47912, None)
            self.assertEqual(code, 0, (s2, log2))
            self.assertEqual(s2["auth"], "token")
            # the dumped stream must decode
            if shutil.which("ffprobe"):
                out = subprocess.run(["ffprobe", "-v", "error", "-count_frames", "-select_streams", "v:0",
                                      "-show_entries", "stream=nb_read_frames,width,height", "-of", "json", dump2],
                                     capture_output=True, text=True).stdout
                st = json.loads(out)["streams"][0]
                self.assertEqual((st["width"], st["height"]), (640, 360))
                self.assertGreaterEqual(int(st["nb_read_frames"]), 85)

    def test_wrong_pin_is_refused(self):
        with tempfile.TemporaryDirectory() as tmp:
            code, s, _, log = self.run_pair(tmp, 47913, "000000")
            self.assertEqual(code, 2)


if __name__ == "__main__":
    unittest.main()
