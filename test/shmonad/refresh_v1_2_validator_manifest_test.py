import importlib.util
import pathlib
import unittest


SCRIPT_PATH = pathlib.Path(__file__).resolve().parents[2] / "script" / "shmonad" / "refresh_v1_2_validator_manifest.py"
SPEC = importlib.util.spec_from_file_location("refresh_v1_2_validator_manifest", SCRIPT_PATH)
refresh = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(refresh)


class RefreshV12ValidatorManifestTest(unittest.TestCase):
    def test_refreshes_pinned_fields_and_preserves_runtime_target(self):
        manifest = {
            "network": {},
            "governance": {},
            "summary": {"minimum_rehearsal_validator_count": 5},
            "validators": [{
                "validator_id": 38,
                "live_auth_address": "0x1111111111111111111111111111111111111111",
                "legacy_coinbase": {"code_hash": "0xabc"},
                "runtime_coinbase_target": "0x4444444444444444444444444444444444444444",
                "runtime_target_verified": True,
                "migration_auth_restoration_required": True,
                "migration_auth_signer_ready": False,
                "isolated_seed_eligible": True,
            }],
        }
        snapshot = {
            "network": {
                "name": "monad-testnet",
                "chain_id": 10143,
                "block_number": 123,
                "block_hash": "0xdef",
                "timestamp": 0,
            },
            "governance": {
                "shmonad_owner": "0x2222222222222222222222222222222222222222",
                "safe_threshold": 1,
                "safe_owners": ["0x3333333333333333333333333333333333333333"],
                "safe_nonce": 4,
            },
            "validators": {
                "active_ids_in_crank_order": [38],
                "entries": [{
                    "validator_id": 38,
                    "live_auth_address": "0x1111111111111111111111111111111111111111",
                    "staking": {"flags": "0"},
                    "legacy_coinbase": {
                        "address": "0x5555555555555555555555555555555555555555",
                        "native_balance_wei": "0",
                        "funded": False,
                        "cached_auth_address": "0x1111111111111111111111111111111111111111",
                        "cached_auth_matches_live": True,
                        "validator_id": 38,
                        "shmonad": "0x6666666666666666666666666666666666666666",
                        "mapping_verified": True,
                        "priority_commission_rate": "1",
                        "mev_commission_rate": "2",
                        "commission_recipient": "0x1111111111111111111111111111111111111111",
                    },
                }],
            },
        }
        result = refresh.refresh_manifest(manifest, snapshot)
        self.assertEqual(result["network"]["snapshot_block"], 123)
        self.assertEqual(result["governance"]["safe_nonce_at_snapshot"], 4)
        self.assertEqual(result["summary"]["funded_legacy_coinbase_count"], 0)
        self.assertTrue(result["summary"]["runtime_targets_complete"])
        self.assertEqual(result["summary"]["fork_predicted_isolated_seed_eligible_count"], 1)
        self.assertEqual(result["summary"]["migration_auth_restoration_required_count"], 1)
        self.assertEqual(result["summary"]["migration_auth_signer_ready_count"], 0)
        self.assertEqual(
            result["validators"][0]["runtime_coinbase_target"],
            "0x4444444444444444444444444444444444444444",
        )
        self.assertEqual(result["validators"][0]["legacy_coinbase"]["code_hash"], "0xabc")


if __name__ == "__main__":
    unittest.main()
