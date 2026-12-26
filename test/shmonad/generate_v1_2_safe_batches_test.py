import importlib.util
import json
import pathlib
import tempfile
import unittest


SCRIPT_PATH = pathlib.Path(__file__).resolve().parents[2] / "script" / "shmonad" / "generate_v1_2_safe_batches.py"
SPEC = importlib.util.spec_from_file_location("generate_v1_2_safe_batches", SCRIPT_PATH)
safe_batches = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(safe_batches)


SHMONAD = "0x282BdDFF5e58793AcAb65438b257Dbd15A8745C9"
SAFE = "0xbB8EbBb9d6c4c5b94DB20ff37e61115BedD28719"


def _manifest(runtime_verified=True):
    validators = []
    for validator_id in (38, 122, 47):
        validators.append({
            "validator_id": validator_id,
            "legacy_coinbase": {"address": f"0x{validator_id:040x}"},
            "runtime_coinbase_target": f"0x{validator_id + 1000:040x}" if runtime_verified else None,
            "runtime_target_verified": runtime_verified,
            "migration_auth_restoration_required": False,
            "migration_auth_signer_ready": True,
            "isolated_seed_eligible": True,
        })
    return {
        "governance": {"shmonad_owner": SAFE},
        "validators": validators,
    }


class GenerateV12SafeBatchesTest(unittest.TestCase):
    def test_static_calldata_encoding(self):
        self.assertEqual(
            safe_batches.encode_update_coinbase(38),
            "0x0c017712" + f"{38:064x}",
        )
        self.assertEqual(
            safe_batches.encode_process_legacy_coinbase("0x1111111111111111111111111111111111111111"),
            "0x41638da9" + ("1" * 40).rjust(64, "0"),
        )
        self.assertEqual(
            safe_batches.encode_set_closed_status(False),
            "0xc2006eaa" + f"{0:064x}",
        )
        self.assertEqual(
            safe_batches.encode_deposit_isolated(38, 10**18, SAFE),
            "0xa69749eb" + f"{38:064x}" + f"{10**18:064x}" + SAFE[2:].lower().rjust(64, "0"),
        )

    def test_migration_requires_verified_runtime_targets(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            manifest_path = pathlib.Path(temp_dir) / "validators.json"
            manifest_path.write_text(json.dumps(_manifest(runtime_verified=False)))
            with self.assertRaisesRegex(ValueError, "unverified"):
                safe_batches.generate_migration_batches(
                    manifest_path, SHMONAD, 10143, pathlib.Path(temp_dir) / "migration.json"
                )

    def test_migration_writes_bounded_reviewed_batches(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            manifest_path = pathlib.Path(temp_dir) / "validators.json"
            manifest_path.write_text(json.dumps(_manifest()))
            plan_path, batch_paths, plan = safe_batches.generate_migration_batches(
                manifest_path,
                SHMONAD,
                10143,
                pathlib.Path(temp_dir) / "migration.json",
                batch_size=2,
                created_at=123,
            )
            self.assertTrue(plan_path.exists())
            self.assertEqual(len(batch_paths), 2)
            self.assertFalse(plan["draft"])
            self.assertEqual(plan["validator_count"], 3)
            first = json.loads(batch_paths[0].read_text())
            self.assertEqual(first["createdAt"], 123)
            self.assertEqual(len(first["transactions"]), 2)
            self.assertEqual(
                first["transactions"][0]["data"],
                safe_batches.encode_update_coinbase(38),
            )

    def test_migration_requires_needed_auth_restoration_signer(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            manifest = _manifest()
            manifest["validators"][0]["migration_auth_restoration_required"] = True
            manifest["validators"][0]["migration_auth_signer_ready"] = False
            manifest_path = pathlib.Path(temp_dir) / "validators.json"
            manifest_path.write_text(json.dumps(manifest))
            with self.assertRaisesRegex(ValueError, "auth restoration"):
                safe_batches.generate_migration_batches(
                    manifest_path, SHMONAD, 10143, pathlib.Path(temp_dir) / "migration.json"
                )

    def test_draft_migration_is_visibly_marked(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            manifest_path = pathlib.Path(temp_dir) / "validators.json"
            manifest_path.write_text(json.dumps(_manifest(runtime_verified=False)))
            _, batch_paths, plan = safe_batches.generate_migration_batches(
                manifest_path,
                SHMONAD,
                10143,
                pathlib.Path(temp_dir) / "migration.json",
                allow_unverified_runtime_targets=True,
                created_at=123,
            )
            self.assertTrue(plan["draft"])
            first = json.loads(batch_paths[0].read_text())
            self.assertTrue(first["meta"]["name"].startswith("DRAFT - "))

    def test_migration_can_generate_staged_validator_subset(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            manifest_path = pathlib.Path(temp_dir) / "validators.json"
            manifest_path.write_text(json.dumps(_manifest()))
            _, batch_paths, plan = safe_batches.generate_migration_batches(
                manifest_path,
                SHMONAD,
                10143,
                pathlib.Path(temp_dir) / "migration.json",
                selected_validator_ids=[47, 38],
                created_at=123,
            )
            self.assertEqual(plan["selected_validator_ids"], [38, 47])
            self.assertEqual(plan["excluded_validator_ids"], [122])
            self.assertEqual(len(batch_paths), 1)
            batch = json.loads(batch_paths[0].read_text())
            self.assertEqual(
                [tx["contractInputsValues"]["validatorId"] for tx in batch["transactions"]],
                ["38", "47"],
            )

    def test_reopen_occurs_only_in_first_seed_batch(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            manifest_path = pathlib.Path(temp_dir) / "validators.json"
            manifest_path.write_text(json.dumps(_manifest()))
            _, batch_paths, plan = safe_batches.generate_reopen_seed_batches(
                manifest_path,
                SHMONAD,
                SAFE,
                10143,
                pathlib.Path(temp_dir) / "seed.json",
                validators_per_batch=2,
                created_at=123,
            )
            self.assertEqual(plan["total_seed_value_wei"], str(3 * 10**18))
            first = json.loads(batch_paths[0].read_text())
            second = json.loads(batch_paths[1].read_text())
            self.assertEqual(first["transactions"][0]["data"], safe_batches.encode_set_closed_status(False))
            self.assertEqual(len(first["transactions"]), 3)
            self.assertEqual(len(second["transactions"]), 1)
            self.assertFalse(any(
                tx["data"].startswith(safe_batches.SET_CLOSED_STATUS_SELECTOR)
                for tx in second["transactions"]
            ))

    def test_already_open_seed_batches_never_change_closed_status(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            manifest_path = pathlib.Path(temp_dir) / "validators.json"
            manifest_path.write_text(json.dumps(_manifest()))
            _, batch_paths, plan = safe_batches.generate_reopen_seed_batches(
                manifest_path,
                SHMONAD,
                SAFE,
                10143,
                pathlib.Path(temp_dir) / "seed.json",
                validators_per_batch=2,
                created_at=123,
                include_reopen=False,
            )
            self.assertEqual(plan["workflow"], "isolated-seed-already-open")
            self.assertFalse(plan["includes_reopen"])
            for batch_path in batch_paths:
                batch = json.loads(batch_path.read_text())
                self.assertFalse(any(
                    tx["data"].startswith(safe_batches.SET_CLOSED_STATUS_SELECTOR)
                    for tx in batch["transactions"]
                ))

    def test_seed_batches_exclude_ineligible_validators(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            manifest = _manifest()
            manifest["validators"][1]["isolated_seed_eligible"] = False
            manifest_path = pathlib.Path(temp_dir) / "validators.json"
            manifest_path.write_text(json.dumps(manifest))
            _, batch_paths, plan = safe_batches.generate_reopen_seed_batches(
                manifest_path,
                SHMONAD,
                SAFE,
                10143,
                pathlib.Path(temp_dir) / "seed.json",
                include_reopen=False,
                created_at=123,
            )
            self.assertEqual(plan["validator_count"], 2)
            self.assertEqual(plan["excluded_validator_ids"], [122])
            transactions = [
                tx
                for path in batch_paths
                for tx in json.loads(path.read_text())["transactions"]
            ]
            self.assertFalse(any(
                tx["contractInputsValues"]["validatorId"] == "122"
                for tx in transactions
            ))

    def test_seed_batches_require_explicit_eligibility(self):
        with tempfile.TemporaryDirectory() as temp_dir:
            manifest = _manifest()
            del manifest["validators"][0]["isolated_seed_eligible"]
            manifest_path = pathlib.Path(temp_dir) / "validators.json"
            manifest_path.write_text(json.dumps(manifest))
            with self.assertRaisesRegex(ValueError, "eligibility"):
                safe_batches.generate_reopen_seed_batches(
                    manifest_path,
                    SHMONAD,
                    SAFE,
                    10143,
                    pathlib.Path(temp_dir) / "seed.json",
                    include_reopen=False,
                )

    def test_residual_deduplicates_case_insensitively(self):
        coinbase = "0x1111111111111111111111111111111111111111"
        with tempfile.TemporaryDirectory() as temp_dir:
            path, payload = safe_batches.generate_residual_batch(
                [coinbase, coinbase.upper().replace("0X", "0x")],
                SHMONAD,
                10143,
                pathlib.Path(temp_dir) / "residual.json",
                created_at=123,
                draft=True,
            )
            self.assertTrue(path.exists())
            self.assertEqual(len(payload["transactions"]), 1)
            self.assertTrue(payload["meta"]["name"].startswith("DRAFT - "))


if __name__ == "__main__":
    unittest.main()
