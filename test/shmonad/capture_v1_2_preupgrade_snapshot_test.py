import importlib.util
import pathlib
import sys
import unittest


SCRIPT_PATH = pathlib.Path(__file__).resolve().parents[2] / "script" / "shmonad" / "capture_v1_2_preupgrade_snapshot.py"
sys.path.insert(0, str(SCRIPT_PATH.parent))
SPEC = importlib.util.spec_from_file_location("capture_v1_2_preupgrade_snapshot", SCRIPT_PATH)
snapshot = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(snapshot)


class CaptureV12PreupgradeSnapshotTest(unittest.TestCase):
    def test_signed_word_encoding(self):
        self.assertEqual(snapshot._int_word(0), f"{0:064x}")
        self.assertEqual(snapshot._int_word(-1), "f" * 64)
        self.assertEqual(snapshot._int_word(-2), "f" * 63 + "e")

    def test_dynamic_uint_array_decode(self):
        encoded = "0x" + f"{32:064x}" + f"{3:064x}" + f"{38:064x}" + f"{122:064x}" + f"{47:064x}"
        self.assertEqual(snapshot._decode_dynamic_uint_array(encoded), [38, 122, 47])

    def test_dynamic_address_array_decode(self):
        alice = "0x1111111111111111111111111111111111111111"
        bob = "0x2222222222222222222222222222222222222222"
        encoded = "0x" + f"{32:064x}" + f"{2:064x}" + alice[2:].rjust(64, "0") + bob[2:].rjust(64, "0")
        self.assertEqual(snapshot._decode_dynamic_address_array(encoded), [alice, bob])

    def test_two_dynamic_arrays_decode(self):
        ids = [38, 122]
        coinbases = [
            "0x1111111111111111111111111111111111111111",
            "0x2222222222222222222222222222222222222222",
        ]
        first_offset = 64
        first = f"{len(ids):064x}" + "".join(f"{value:064x}" for value in ids)
        second_offset = first_offset + len(first) // 2
        second = f"{len(coinbases):064x}" + "".join(
            value[2:].rjust(64, "0") for value in coinbases
        )
        encoded = "0x" + f"{first_offset:064x}" + f"{second_offset:064x}" + first + second
        self.assertEqual(snapshot._decode_dynamic_uint_array(encoded, 0), ids)
        self.assertEqual(snapshot._decode_dynamic_address_array(encoded, 1), coinbases)

    def test_eip1967_slots_are_canonical(self):
        self.assertEqual(
            snapshot.IMPLEMENTATION_SLOT,
            "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc",
        )
        self.assertEqual(
            snapshot.ADMIN_SLOT,
            "0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103",
        )


if __name__ == "__main__":
    unittest.main()
