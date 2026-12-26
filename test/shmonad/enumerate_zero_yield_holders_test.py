import importlib.util
import json
import pathlib
import tempfile
import unittest


SCRIPT_PATH = pathlib.Path(__file__).resolve().parents[2] / "script" / "shmonad" / "enumerate_zero_yield_holders.py"
SPEC = importlib.util.spec_from_file_location("enumerate_zero_yield_holders", SCRIPT_PATH)
enumerate_zero_yield_holders = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(enumerate_zero_yield_holders)


def _encode_words(*values):
    return "0x" + "".join(f"{value:064x}" for value in values)


def _topic_address(account):
    return "0x" + account[2:].rjust(64, "0")


class EnumerateZeroYieldHoldersTest(unittest.TestCase):
    def test_encode_activate_batch_calldata(self):
        alice = "0x1111111111111111111111111111111111111111"
        bob = "0x2222222222222222222222222222222222222222"

        encoded = enumerate_zero_yield_holders.encode_activate_batch([alice, bob])

        expected = (
            "0x5293840d"
            + f"{32:064x}"
            + f"{2:064x}"
            + alice[2:].rjust(64, "0")
            + bob[2:].rjust(64, "0")
        )
        self.assertEqual(encoded, expected)

    def test_build_activation_batches_uses_address_count(self):
        holders = [
            {"address": f"0x{index:040x}", "balance_wei": str(index)}
            for index in range(1, 6)
        ]

        batches = enumerate_zero_yield_holders.build_activation_batches(holders, 2)

        self.assertEqual([batch["holder_count"] for batch in batches], [2, 2, 1])
        self.assertEqual(batches[0]["accounts"], [holders[0]["address"], holders[1]["address"]])
        self.assertEqual(batches[2]["accounts"], [holders[4]["address"]])

    def test_write_safe_batches_emits_numbered_array_calls_and_plan(self):
        holders = [
            {"address": f"0x{index:040x}", "balance_wei": str(index)}
            for index in range(1, 6)
        ]

        with tempfile.TemporaryDirectory() as temp_dir:
            prefix = pathlib.Path(temp_dir) / "activate.json"
            plan_path, batch_paths, plan = enumerate_zero_yield_holders.write_safe_batches(
                holders,
                "0x8888888888888888888888888888888888888888",
                143,
                prefix,
                addresses_per_batch=2,
                source_manifest="holders.json",
            )

            self.assertEqual(plan_path.name, "activate-plan.json")
            self.assertEqual([path.name for path in batch_paths], [
                "activate-001-of-003.json",
                "activate-002-of-003.json",
                "activate-003-of-003.json",
            ])
            self.assertEqual(plan["batch_count"], 3)
            self.assertEqual(plan["holder_count"], 5)
            self.assertEqual(plan["addresses_per_batch"], 2)

            with batch_paths[0].open() as fh:
                safe_batch = json.load(fh)
            self.assertEqual(len(safe_batch["transactions"]), 1)
            transaction = safe_batch["transactions"][0]
            self.assertTrue(transaction["data"].startswith(enumerate_zero_yield_holders.ACTIVATE_BATCH_SELECTOR))
            self.assertEqual(
                transaction["contractInputsValues"]["accounts"],
                f"[{holders[0]['address']},{holders[1]['address']}]",
            )

    def test_reconcile_activation_plan_reports_each_batch(self):
        alice = "0x1111111111111111111111111111111111111111"
        bob = "0x2222222222222222222222222222222222222222"
        carol = "0x3333333333333333333333333333333333333333"
        plan = {
            "hmon": "0x8888888888888888888888888888888888888888",
            "holder_count": 3,
            "batch_count": 2,
            "batches": [
                {"batch_index": 1, "artifact": "batch-1.json", "holder_count": 1, "accounts": [alice]},
                {"batch_index": 2, "artifact": "batch-2.json", "holder_count": 2, "accounts": [bob, carol]},
            ],
        }

        def fake_rpc(rpc_url, method, params):
            if method == "eth_blockNumber":
                return "0x1234"
            self.assertEqual(method, "eth_call")
            account = "0x" + params[0]["data"][-40:]
            return _encode_words(0 if account == bob else 1)

        original_rpc = enumerate_zero_yield_holders._rpc
        try:
            enumerate_zero_yield_holders._rpc = fake_rpc
            with tempfile.TemporaryDirectory() as temp_dir:
                plan_path = pathlib.Path(temp_dir) / "activate-plan.json"
                output_path = pathlib.Path(temp_dir) / "reconciliation.json"
                with plan_path.open("w") as fh:
                    json.dump(plan, fh)

                written_path, reconciliation = enumerate_zero_yield_holders.reconcile_activation_plan(
                    "http://rpc", plan_path, output_path, False
                )
                batch_path, batch_reconciliation = enumerate_zero_yield_holders.reconcile_activation_plan(
                    "http://rpc", plan_path, verbose=False, batch_index=1
                )
        finally:
            enumerate_zero_yield_holders._rpc = original_rpc

        self.assertEqual(written_path, output_path)
        self.assertFalse(reconciliation["complete"])
        self.assertEqual(reconciliation["activated_count"], 2)
        self.assertEqual(reconciliation["pending_count"], 1)
        self.assertTrue(reconciliation["batches"][0]["complete"])
        self.assertFalse(reconciliation["batches"][1]["complete"])
        self.assertEqual(reconciliation["batches"][1]["pending_accounts"], [bob])
        self.assertEqual(batch_path.name, "activate-batch-001-reconciliation.json")
        self.assertEqual(batch_reconciliation["scope"], "batch-1")
        self.assertEqual(batch_reconciliation["holder_count"], 1)
        self.assertTrue(batch_reconciliation["complete"])

    def test_discover_hmon_transfer_candidates_includes_transfer_participants(self):
        alice = "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        bob = "0xbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        hmon = "0xcccccccccccccccccccccccccccccccccccccccc"

        def fake_rpc(rpc_url, method, params):
            self.assertEqual(method, "eth_getLogs")
            self.assertEqual(params[0]["address"], hmon)
            return [{
                "topics": [
                    enumerate_zero_yield_holders.TRANSFER_TOPIC,
                    _topic_address(enumerate_zero_yield_holders.ZERO_ADDRESS),
                    _topic_address(alice),
                ]
            }, {
                "topics": [
                    enumerate_zero_yield_holders.TRANSFER_TOPIC,
                    _topic_address(alice),
                    _topic_address(bob),
                ]
            }]

        original_rpc = enumerate_zero_yield_holders._rpc
        try:
            enumerate_zero_yield_holders._rpc = fake_rpc
            candidates = enumerate_zero_yield_holders.discover_hmon_transfer_candidates(
                "http://rpc", hmon, 1, 1, 100, False
            )
        finally:
            enumerate_zero_yield_holders._rpc = original_rpc

        self.assertEqual(candidates, [alice, bob])

    def test_discover_combined_candidates_scans_both_contracts_and_all_topics(self):
        alice = "0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        bob = "0xbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
        carol = "0xcccccccccccccccccccccccccccccccccccccccc"
        shmonad = "0xdddddddddddddddddddddddddddddddddddddddd"
        hmon = "0xeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"

        def fake_rpc_batch(rpc_url, calls):
            self.assertEqual(rpc_url, "http://rpc")
            self.assertEqual(len(calls), 4)
            for index, (method, params) in enumerate(calls):
                self.assertEqual(method, "eth_getLogs")
                if index % 2 == 0:
                    self.assertEqual(params[0]["address"], shmonad)
                    self.assertEqual(
                        params[0]["topics"][0],
                        [
                            enumerate_zero_yield_holders.DEPOSIT_TOPIC,
                            enumerate_zero_yield_holders.CONVERT_TOPIC,
                        ],
                    )
                else:
                    self.assertEqual(params[0]["address"], hmon)
                    self.assertEqual(params[0]["topics"], [enumerate_zero_yield_holders.TRANSFER_TOPIC])
            return [[{
                "address": shmonad,
                "topics": [
                    enumerate_zero_yield_holders.DEPOSIT_TOPIC,
                    _topic_address(bob),
                    _topic_address(alice),
                ]
            }], [{
                "address": hmon,
                "topics": [
                    enumerate_zero_yield_holders.TRANSFER_TOPIC,
                    _topic_address(enumerate_zero_yield_holders.ZERO_ADDRESS),
                    _topic_address(bob),
                ]
            }], [{
                "address": shmonad,
                "topics": [
                    enumerate_zero_yield_holders.CONVERT_TOPIC,
                    _topic_address(carol),
                ]
            }], []]

        original_rpc_batch = enumerate_zero_yield_holders._rpc_batch
        try:
            enumerate_zero_yield_holders._rpc_batch = fake_rpc_batch
            candidates = enumerate_zero_yield_holders.discover_combined_candidates(
                "http://rpc", shmonad, hmon, 1, 101, 100, False, workers=1, rpc_batch_size=2
            )
        finally:
            enumerate_zero_yield_holders._rpc_batch = original_rpc_batch

        self.assertEqual(
            candidates,
            sorted([
                enumerate_zero_yield_holders.OWNER_COMMISSION_ACCOUNT,
                alice,
                bob,
                carol,
            ]),
        )

    def test_fetch_total_zero_yield_payable_decodes_global_liabilities(self):
        calls = []

        def fake_rpc(rpc_url, method, params):
            calls.append((rpc_url, method, params))
            return _encode_words(11, 22, 33)

        original_rpc = enumerate_zero_yield_holders._rpc
        try:
            enumerate_zero_yield_holders._rpc = fake_rpc
            total = enumerate_zero_yield_holders.fetch_total_zero_yield_payable(
                "http://rpc", "0xabc0000000000000000000000000000000000000", "0x1234"
            )
        finally:
            enumerate_zero_yield_holders._rpc = original_rpc

        self.assertEqual(total, 33)
        self.assertEqual(calls[0][1], "eth_call")
        self.assertEqual(calls[0][2][0]["data"], enumerate_zero_yield_holders.GLOBAL_LIABILITIES_SELECTOR)
        self.assertEqual(calls[0][2][1], "0x1234")

    def test_require_total_reconciles_rejects_stale_manifest(self):
        with self.assertRaises(SystemExit) as raised:
            enumerate_zero_yield_holders.require_total_reconciles(100, 101, 12345)

        self.assertIn("holder manifest total does not match", str(raised.exception))


if __name__ == "__main__":
    unittest.main()
