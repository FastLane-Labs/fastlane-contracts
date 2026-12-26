import importlib.util
import pathlib
import unittest


SCRIPT_PATH = pathlib.Path(__file__).resolve().parents[2] / "script" / "shmonad" / "generate_v1_2_coinbase_config_restoration.py"
SPEC = importlib.util.spec_from_file_location("generate_v1_2_coinbase_config_restoration", SCRIPT_PATH)
restoration = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(restoration)


AUTH = "0x1111111111111111111111111111111111111111"
OLD = "0x2222222222222222222222222222222222222222"
NEW = "0x3333333333333333333333333333333333333333"
RECIPIENT = "0x4444444444444444444444444444444444444444"


def _inputs(priority="5", mev="10", recipient=RECIPIENT, observed=None):
    manifest = {
        "validators": [{
            "validator_id": 38,
            "live_auth_address": AUTH,
            "legacy_coinbase": {
                "address": OLD,
                "priority_commission_rate": priority,
                "mev_commission_rate": mev,
                "commission_recipient": recipient,
            },
        }],
    }
    preview = {
        "validators": [{
            "validator_id": 38,
            "new_coinbase": NEW,
            "config_imported": False,
            "post_migration_config": observed or {
                "priority_commission_rate": "0",
                "mev_commission_rate": "0",
                "donation_rate": "0",
                "commission_recipient": AUTH,
            },
        }],
    }
    return manifest, preview


class CoinbaseConfigRestorationTest(unittest.TestCase):
    def test_generates_only_differing_auth_calls(self):
        manifest, preview = _inputs()
        plan = restoration.generate_restoration_plan(manifest, preview)
        actions = plan["validators"][0]["required_transactions"]
        self.assertEqual([item["method"] for item in actions], [
            "updatePriorityCommissionRate",
            "updateMEVCommissionRate",
            "updateCommissionRecipient",
        ])
        self.assertTrue(all(item["from"] == AUTH for item in actions))
        self.assertEqual(plan["summary"]["transaction_count"], 3)
        self.assertFalse(plan["summary"]["ready"])

    def test_no_actions_when_fallback_matches(self):
        observed = {
            "priority_commission_rate": "5",
            "mev_commission_rate": "10",
            "donation_rate": "0",
            "commission_recipient": RECIPIENT,
        }
        manifest, preview = _inputs(observed=observed)
        plan = restoration.generate_restoration_plan(manifest, preview)
        self.assertTrue(plan["validators"][0]["settings_already_match"])
        self.assertEqual(plan["summary"]["transaction_count"], 0)

    def test_lowers_observed_donation_before_priority(self):
        observed = {
            "priority_commission_rate": "1",
            "mev_commission_rate": "10",
            "donation_rate": "20",
            "commission_recipient": RECIPIENT,
        }
        manifest, preview = _inputs(priority="999999999999999999", observed=observed)
        plan = restoration.generate_restoration_plan(manifest, preview)
        methods = [item["method"] for item in plan["validators"][0]["required_transactions"]]
        self.assertEqual(methods[:2], ["updateShMonadDonationRate", "updatePriorityCommissionRate"])

    def test_rejects_invalid_expected_rates(self):
        manifest, preview = _inputs(priority=str(restoration.SCALE + 1))
        with self.assertRaisesRegex(ValueError, "invalid commission"):
            restoration.generate_restoration_plan(manifest, preview)


if __name__ == "__main__":
    unittest.main()
