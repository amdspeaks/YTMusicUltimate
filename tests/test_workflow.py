import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZipFile

from tools.dev import prepare, replacements
from tools.report import summarize


class WorkflowTests(unittest.TestCase):
    def test_missing_activation_v20(self):
        result = summarize("+64.07  Outgoing in background\n+73.53  After overlap #6 2 / 1566\n"
                           "+73.53  Queue / index #6 5 / 1")
        self.assertIn("No activation", result)
        self.assertIn("Queue / index #6", result)

    def test_recovery_v21(self):
        result = summarize("+53.03  Outgoing in background\n+53.73  Recover missing clip switch\n"
                           "+53.75  Post-fade activation")
        self.assertIn("Recover missing", result)
        self.assertNotIn("No activation", result)

    def test_off_v22(self):
        result = summarize("+64.04  Off, refresh queue\n+225.26  Playable data #3\n"
                           "+225.26  Armed 8.00\n+225.26  Rejected")
        self.assertIn("Armed 8", result)
        self.assertIn("since disabling", result)

    def test_invalid_artifact(self):
        with self.assertRaises(ValueError):
            prepare(bytes(32))
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / "test.zip"
            with ZipFile(path, "w") as z:
                z.writestr("YTMUltimate/YTMusicUltimate.bundle/../unexpected", "invalid")
            with self.assertRaisesRegex(ValueError, "Unexpected file"):
                replacements(path)
