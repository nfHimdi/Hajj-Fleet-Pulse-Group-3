"""Unit tests only: no live simulator or database is contacted."""
import sys
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ingest import ingester as m


class RunAssignmentTests(unittest.TestCase):
    history = {100000: 5, 200000: 6}

    def row(self, st, dt, mode="dt"):
        return m.position_row({"bId": 123, "st": st, "dt": dt, "lt": 21.4,
                               "ln": 39.8, "sp": 15, "ang": 90}, self.history, mode)

    def test_normal_both_modes(self):
        for clock in ("dt", "st"):
            self.assertEqual(self.row(240500, 240000, clock)[7:9], (6, 200000))

    def test_negative_skew_local(self):
        self.assertEqual(self.row(240500, 150000, "st")[7:9], (6, 200000))

    def test_negative_skew_official_rule(self):
        self.assertEqual(self.row(240500, 150000)[7:9], (5, 100000))

    def test_positive_skew(self):
        self.assertEqual(self.row(170500, 260000, "st")[7:9], (5, 100000))
        self.assertEqual(self.row(170500, 260000, "dt")[7:9], (6, 200000))

    def test_late_and_out_of_order_within_run(self):
        for dt in (220000, 205000, 218000):
            self.assertEqual(self.row(250000, dt, "st")[7:9], (6, 200000))

    def test_missing_selected_clock_not_guessed(self):
        self.assertEqual(self.row(None, 240000, "st")[7:9], (None, None))
        self.assertEqual(self.row(240500, None, "dt")[7:9], (None, None))

    def test_boundary_and_repeated_run_number(self):
        self.assertEqual(m.run_for(300000, {100000: 6, 300000: 6}), (6, 300000))
        self.assertEqual(m.run_for(99999, self.history), (None, None))

    def test_payload_and_clock_preserved(self):
        original = {"bId": 123, "st": 240500, "dt": 150000, "lt": None, "custom": 5}
        row = m.position_row(original, self.history, "st")
        self.assertEqual(row[1:3], (240500, 150000))
        self.assertIsNone(row[3])
        self.assertEqual(row[9].obj, original)
        self.assertEqual(row[10], "st")

    def test_cli_default_and_override(self):
        with patch.object(sys, "argv", ["ingester.py"]):
            self.assertEqual(m.arguments().run_clock, "dt")
        with patch.object(sys, "argv", ["ingester.py", "--run-clock", "st"]):
            self.assertEqual(m.arguments().run_clock, "st")

    def test_reconciliation_scopes_both_modes_and_protects_legacy(self):
        db, session = MagicMock(), MagicMock()
        db.execute.return_value.rowcount = 2
        session.get.return_value.json.return_value = {
            "runs": 6, "windowStart": 200000, "speedFactor": 10}
        history = {100000: 5, 300000: 7}
        m.poll_status(db, session, "url", {}, history)
        updates = [c.args for c in db.execute.call_args_list if "UPDATE raw.position" in c.args[0]]
        self.assertEqual(len(updates), 2)
        for (query, params), clock in zip(updates, ("dt", "st")):
            self.assertIn("run_assignment_clock = %s", query)
            self.assertIn(f"{clock} >= %s", query)
            self.assertIn(f"{clock} < %s", query)
            self.assertEqual(params, (6, 200000, clock, 200000, 6, 200000, 300000))
        self.assertEqual(history[200000], 6)
        db.reset_mock()
        m.poll_status(db, session, "url", {}, history)
        self.assertEqual(db.execute.call_count, 1)

    def test_flush_copy_and_audit(self):
        db = MagicMock()
        cur = db.cursor.return_value.__enter__.return_value
        copy = cur.copy.return_value.__enter__.return_value
        a = {"bId": 123, "st": 240500, "dt": 150000}
        batch = [a, a.copy()]
        self.assertEqual(m.flush(db, batch, self.history, "st"), 2)
        self.assertEqual(copy.write_row.call_count, 2)
        self.assertEqual(copy.write_row.call_args.args[0][7:9], (6, 200000))
        self.assertIn("run_assignment_clock", cur.copy.call_args.args[0])
        cur.execute.assert_called_once_with(m.AUDIT_SQL, (2, 240500, 240500))
        self.assertEqual(batch, [])

    def test_failed_copy_keeps_pending(self):
        db = MagicMock()
        copy = db.cursor.return_value.__enter__.return_value.copy.return_value.__enter__.return_value
        copy.write_row.side_effect = RuntimeError("test failure")
        batch = [{"bId": 123, "st": 240500, "dt": 150000}]
        with self.assertRaises(RuntimeError):
            m.flush(db, batch, self.history, "st")
        self.assertEqual(len(batch), 1)


if __name__ == "__main__":
    unittest.main(verbosity=2)
