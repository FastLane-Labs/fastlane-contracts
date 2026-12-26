#!/usr/bin/env python3
"""Capture an atomic ShMonad v1.2 pre-upgrade snapshot from one block.

The snapshot is intentionally dependency-free and pins every storage read and
``eth_call`` to the same block used for the block header. It records the
transparent-proxy implementation/admin slots, governance, global accounting,
crank cursor, validator mappings, representative accounts, and one controlled
policy position.
"""

import argparse
import json
import pathlib
import sys


SCRIPT_DIR = pathlib.Path(__file__).resolve().parent
if str(SCRIPT_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPT_DIR))

from enumerate_zero_yield_holders import _encode_address_word, _rpc  # noqa: E402


IMPLEMENTATION_SLOT = "0x360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc"
ADMIN_SLOT = "0xb53127684a568b3173ae13b9f8a6016e243e63b6e8ee1178d6a717850b5d6103"

OWNER = "0x8da5cb5b"
BALANCE_OF = "0x70a08231"
TOTAL_SUPPLY = "0x18160ddd"
TOTAL_ASSETS = "0x01e1d114"
GLOBAL_STATUS = "0x424567eb"
GLOBAL_LIABILITIES = "0x79251e7e"
ADMIN_VALUES = "0x2c45d5dc"
NEXT_VALIDATOR = "0x44390e2f"
ACTIVE_VALIDATOR_COUNT = "0x37deea70"
LIST_ACTIVE_VALIDATORS = "0xd5dc7f75"
VALIDATOR_COINBASE = "0xd6b260ac"
GLOBAL_PENDING = "0xba749daf"
GLOBAL_CASH_FLOWS = "0x1884fbda"
WORKING_CAPITAL = "0x934c85d7"
ATOMIC_CAPITAL = "0x0fb6215a"
CURRENT_LIQUIDITY = "0xd813f074"
ZERO_YIELD_BALANCE = "0x1d07c5cf"
UNSTAKE_REQUEST = "0x64a6c194"
POLICY_COUNT = "0xde54d429"
POLICY = "0x6d738773"
POLICY_AGENTS = "0x6653bd41"
COMMITTED_BALANCE = "0xaff94332"
UNCOMMITTING_BALANCE = "0xbf39ed93"
CRANK = "0x9c16a9e8"
SAFE_OWNERS = "0xa0e67e2b"
SAFE_THRESHOLD = "0xe75235b8"
SAFE_NONCE = "0xaffed0e0"
STAKING_PRECOMPILE = "0x0000000000000000000000000000000000001000"
GET_VALIDATOR = "0x2b6d639a"
COINBASE_AUTH_ADDRESS = "0x7c359fe0"
COINBASE_VAL_ID = "0x7f4e7d7b"
COINBASE_SHMONAD = "0xae61ebe9"
COINBASE_PRIORITY_COMMISSION = "0x15f6194e"
COINBASE_MEV_COMMISSION = "0x9afefbbd"
COINBASE_COMMISSION_RECIPIENT = "0x9b296734"


def _validate_address(value, label="address"):
    if not isinstance(value, str) or not value.startswith("0x") or len(value) != 42:
        raise ValueError(f"invalid {label}: {value!r}")
    try:
        number = int(value[2:], 16)
    except ValueError as exc:
        raise ValueError(f"invalid {label}: {value!r}") from exc
    if number == 0:
        raise ValueError(f"{label} cannot be zero")
    return value


def _uint_word(value, bits=256):
    value = int(value)
    if value < 0 or value >= 2**bits:
        raise ValueError(f"value {value} does not fit uint{bits}")
    return f"{value:064x}"


def _int_word(value):
    value = int(value)
    if value < -(2**255) or value >= 2**255:
        raise ValueError("value does not fit int256")
    if value < 0:
        value = 2**256 + value
    return f"{value:064x}"


def _address_word(value):
    return _encode_address_word(_validate_address(value))


def _decode_words(encoded):
    encoded = encoded[2:] if encoded.startswith("0x") else encoded
    if len(encoded) % 64:
        raise ValueError(f"ABI result is not word-aligned: {len(encoded)} hex chars")
    return [int(encoded[index:index + 64], 16) for index in range(0, len(encoded), 64)]


def _decode_address_word(value):
    if isinstance(value, int):
        return "0x" + f"{value:064x}"[-40:]
    value = value[2:] if value.startswith("0x") else value
    return "0x" + value[-40:]


def _decode_dynamic_uint_array(encoded, head_index=0):
    words = _decode_words(encoded)
    if len(words) < head_index + 1:
        raise ValueError("unexpected dynamic-array ABI response")
    offset = words[head_index]
    if offset % 32:
        raise ValueError("dynamic-array ABI offset is not word-aligned")
    start = offset // 32
    if start >= len(words):
        raise ValueError("dynamic-array ABI offset is out of bounds")
    length = words[start]
    end = start + 1 + length
    if end > len(words):
        raise ValueError("dynamic-array ABI length mismatch")
    return words[start + 1:end]


def _decode_dynamic_address_array(encoded, head_index=0):
    return [
        _decode_address_word(value)
        for value in _decode_dynamic_uint_array(encoded, head_index)
    ]


def _call(rpc_url, to, data, block_tag, from_address=None):
    request = {"to": _validate_address(to, "call target"), "data": data}
    if from_address:
        request["from"] = _validate_address(from_address, "call sender")
    return _rpc(rpc_url, "eth_call", [request, block_tag])


def _call_words(rpc_url, to, data, block_tag, from_address=None):
    return _decode_words(_call(rpc_url, to, data, block_tag, from_address))


def _call_uint(rpc_url, to, data, block_tag):
    words = _call_words(rpc_url, to, data, block_tag)
    if len(words) != 1:
        raise ValueError(f"expected one ABI word, received {len(words)}")
    return words[0]


def _call_address(rpc_url, to, data, block_tag):
    return _decode_address_word(_call_uint(rpc_url, to, data, block_tag))


def _balance(rpc_url, account, block_tag):
    return int(_rpc(rpc_url, "eth_getBalance", [_validate_address(account), block_tag]), 16)


def _storage_address(rpc_url, contract, slot, block_tag):
    value = _rpc(rpc_url, "eth_getStorageAt", [_validate_address(contract), slot, block_tag])
    return _decode_address_word(value)


def _code_metadata(rpc_url, address, block_tag):
    code = _rpc(rpc_url, "eth_getCode", [_validate_address(address), block_tag])
    return {"address": address, "code_size_bytes": max(0, (len(code) - 2) // 2)}


def _account_snapshot(rpc_url, shmonad, account, block_tag):
    address_arg = _address_word(account)
    unstake = _call_words(rpc_url, shmonad, UNSTAKE_REQUEST + address_arg, block_tag)
    if len(unstake) != 2:
        raise ValueError("unexpected getUnstakeRequest response")
    return {
        "address": account,
        "native_balance_wei": str(_balance(rpc_url, account, block_tag)),
        "uncommitted_shmon_shares": str(_call_uint(rpc_url, shmonad, BALANCE_OF + address_arg, block_tag)),
        "zero_yield_balance_wei": str(
            _call_uint(rpc_url, shmonad, ZERO_YIELD_BALANCE + address_arg, block_tag)
        ),
        "traditional_unstake": {
            "amount_mon_wei": str(unstake[0]),
            "completion_epoch": unstake[1],
        },
    }


def capture_snapshot(args):
    shmonad = _validate_address(args.shmonad, "ShMonad")
    proxy_admin = _validate_address(args.proxy_admin, "ProxyAdmin")
    safe = _validate_address(args.safe, "Safe")
    deployer = _validate_address(args.deployer, "deployer")

    chain_id = int(_rpc(args.rpc_url, "eth_chainId", []), 16)
    if chain_id != args.chain_id:
        raise SystemExit(f"expected chain id {args.chain_id}, got {chain_id}")
    block_number = args.block
    if block_number is None:
        block_number = int(_rpc(args.rpc_url, "eth_blockNumber", []), 16)
    block_tag = hex(block_number)
    block = _rpc(args.rpc_url, "eth_getBlockByNumber", [block_tag, False])
    if not block:
        raise SystemExit(f"block {block_number} was not found")

    with pathlib.Path(args.validator_manifest).open() as fh:
        validator_manifest = json.load(fh)
    manifest_validators = validator_manifest.get("validators", [])
    manifest_ids = [int(item["validator_id"]) for item in manifest_validators]

    active_result = _call(args.rpc_url, shmonad, LIST_ACTIVE_VALIDATORS, block_tag)
    active_ids = _decode_dynamic_uint_array(active_result, 0)
    active_coinbases = _decode_dynamic_address_array(active_result, 1)
    active_count = _call_uint(args.rpc_url, shmonad, ACTIVE_VALIDATOR_COUNT, block_tag)
    if active_count != len(active_ids) or len(active_ids) != len(active_coinbases):
        raise SystemExit(f"active validator count mismatch: getter={active_count}, list={len(active_ids)}")
    if active_ids != manifest_ids:
        raise SystemExit(f"validator manifest order is stale: live={active_ids}, manifest={manifest_ids}")

    implementation = _storage_address(args.rpc_url, shmonad, IMPLEMENTATION_SLOT, block_tag)
    proxy_admin_slot = _storage_address(args.rpc_url, shmonad, ADMIN_SLOT, block_tag)
    if proxy_admin_slot.lower() != proxy_admin.lower():
        raise SystemExit(f"proxy admin slot mismatch: slot={proxy_admin_slot}, configured={proxy_admin}")

    owner = _call_address(args.rpc_url, shmonad, OWNER, block_tag)
    proxy_admin_owner = _call_address(args.rpc_url, proxy_admin, OWNER, block_tag)
    status = _call_words(args.rpc_url, shmonad, GLOBAL_STATUS + _int_word(0), block_tag)
    liabilities = _call_words(args.rpc_url, shmonad, GLOBAL_LIABILITIES, block_tag)
    admin_values = _call_words(args.rpc_url, shmonad, ADMIN_VALUES, block_tag)
    working = _call_words(args.rpc_url, shmonad, WORKING_CAPITAL, block_tag)
    atomic = _call_words(args.rpc_url, shmonad, ATOMIC_CAPITAL, block_tag)
    pending = _call_words(args.rpc_url, shmonad, GLOBAL_PENDING, block_tag)
    if len(status) != 2 or len(liabilities) != 3 or len(admin_values) != 6:
        raise ValueError("unexpected global getter response")

    cash_flows = {}
    for pointer in (-2, -1, 0):
        values = _call_words(
            args.rpc_url, shmonad, GLOBAL_CASH_FLOWS + _int_word(pointer), block_tag
        )
        cash_flows[str(pointer)] = {
            "queue_to_stake_wei": str(values[0]),
            "queue_for_unstake_wei": str(values[1]),
        }

    validators = []
    for validator_index, manifest_validator in enumerate(manifest_validators):
        validator_id = int(manifest_validator["validator_id"])
        staking_words = _call_words(
            args.rpc_url,
            STAKING_PRECOMPILE,
            GET_VALIDATOR + _uint_word(validator_id, 64),
            block_tag,
        )
        if len(staking_words) < 12:
            raise ValueError(f"staking precompile returned short validator data for {validator_id}")
        live_auth = _decode_address_word(staking_words[0])
        # The legacy v1.1 proxy exposes mappings through the parallel array from
        # listActiveValidators(); getValidatorCoinbase(uint64) is added by v1.2.
        coinbase = active_coinbases[validator_index]
        expected = manifest_validator.get("legacy_coinbase", {}).get("address")
        cached_auth = _call_address(
            args.rpc_url, coinbase, COINBASE_AUTH_ADDRESS, block_tag
        )
        coinbase_val_id = _call_uint(
            args.rpc_url, coinbase, COINBASE_VAL_ID, block_tag
        )
        coinbase_shmonad = _call_address(
            args.rpc_url, coinbase, COINBASE_SHMONAD, block_tag
        )
        coinbase_balance = _balance(args.rpc_url, coinbase, block_tag)
        validators.append({
            "validator_id": validator_id,
            "live_auth_address": live_auth,
            "manifest_auth_matches_live": live_auth.lower()
            == str(manifest_validator.get("live_auth_address", "")).lower(),
            "staking": {
                "flags": str(staking_words[1]),
                "execution_stake_wei": str(staking_words[2]),
                "execution_commission": str(staking_words[4]),
                "execution_unclaimed_rewards_wei": str(staking_words[5]),
                "consensus_stake_wei": str(staking_words[6]),
                "consensus_commission": str(staking_words[7]),
            },
            "mapped_coinbase": coinbase,
            "manifest_coinbase_matches": bool(expected and coinbase.lower() == expected.lower()),
            "legacy_coinbase": {
                "address": coinbase,
                "native_balance_wei": str(coinbase_balance),
                "funded": coinbase_balance > 0,
                "cached_auth_address": cached_auth,
                "cached_auth_matches_live": cached_auth.lower() == live_auth.lower(),
                "validator_id": coinbase_val_id,
                "shmonad": coinbase_shmonad,
                "mapping_verified": coinbase_val_id == validator_id
                and coinbase_shmonad.lower() == shmonad.lower(),
                "priority_commission_rate": str(_call_uint(
                    args.rpc_url, coinbase, COINBASE_PRIORITY_COMMISSION, block_tag
                )),
                "mev_commission_rate": str(_call_uint(
                    args.rpc_url, coinbase, COINBASE_MEV_COMMISSION, block_tag
                )),
                "commission_recipient": _call_address(
                    args.rpc_url, coinbase, COINBASE_COMMISSION_RECIPIENT, block_tag
                ),
            },
            "runtime_coinbase_target": manifest_validator.get("runtime_coinbase_target"),
            "runtime_target_verified": bool(manifest_validator.get("runtime_target_verified")),
        })

    safe_owners = _decode_dynamic_address_array(
        _call(args.rpc_url, safe, SAFE_OWNERS, block_tag)
    )
    safe_threshold = _call_uint(args.rpc_url, safe, SAFE_THRESHOLD, block_tag)
    safe_nonce = _call_uint(args.rpc_url, safe, SAFE_NONCE, block_tag)

    representative_accounts = [
        _account_snapshot(args.rpc_url, shmonad, account, block_tag)
        for account in args.representative_account
    ]
    zero_yield_sum = sum(int(item["zero_yield_balance_wei"]) for item in representative_accounts)

    policy_count = _call_uint(args.rpc_url, shmonad, POLICY_COUNT, block_tag)
    policy_words = _call_words(
        args.rpc_url, shmonad, POLICY + _uint_word(args.policy_id, 64), block_tag
    )
    policy_agents = _decode_dynamic_address_array(
        _call(args.rpc_url, shmonad, POLICY_AGENTS + _uint_word(args.policy_id, 64), block_tag)
    )
    policy_account_args = _uint_word(args.policy_id, 64) + _address_word(args.policy_account)
    committed = _call_uint(
        args.rpc_url, shmonad, COMMITTED_BALANCE + policy_account_args, block_tag
    )
    uncommitting = _call_uint(
        args.rpc_url, shmonad, UNCOMMITTING_BALANCE + policy_account_args, block_tag
    )

    crank_complete = bool(
        _call_uint(args.rpc_url, shmonad, CRANK, block_tag)
    )
    next_validator = _call_address(args.rpc_url, shmonad, NEXT_VALIDATOR, block_tag)

    snapshot = {
        "schema": "shmonad-v1.2-testnet-preupgrade-snapshot-v1",
        "release_commit": args.release_commit,
        "network": {
            "name": "monad-testnet",
            "chain_id": chain_id,
            "block_number": block_number,
            "block_hash": block["hash"],
            "timestamp": int(block["timestamp"], 16),
        },
        "contracts": {
            "shmonad_proxy": _code_metadata(args.rpc_url, shmonad, block_tag),
            "shmonad_implementation": _code_metadata(args.rpc_url, implementation, block_tag),
            "shmonad_proxy_admin": _code_metadata(args.rpc_url, proxy_admin, block_tag),
            "safe": _code_metadata(args.rpc_url, safe, block_tag),
            "eip1967": {
                "implementation_slot": IMPLEMENTATION_SLOT,
                "implementation": implementation,
                "admin_slot": ADMIN_SLOT,
                "admin": proxy_admin_slot,
            },
        },
        "governance": {
            "deployer": deployer,
            "shmonad_owner": owner,
            "proxy_admin_owner": proxy_admin_owner,
            "safe": safe,
            "safe_owners": safe_owners,
            "safe_threshold": safe_threshold,
            "safe_nonce": safe_nonce,
            "safe_native_balance_wei": str(_balance(args.rpc_url, safe, block_tag)),
        },
        "global": {
            "frozen": bool(status[0]),
            "closed": bool(status[1]),
            "crank_call_complete": crank_complete,
            "next_validator_to_crank": next_validator,
            "total_supply": str(_call_uint(args.rpc_url, shmonad, TOTAL_SUPPLY, block_tag)),
            "total_assets": str(_call_uint(args.rpc_url, shmonad, TOTAL_ASSETS, block_tag)),
            "liabilities": {
                "rewards_payable_wei": str(liabilities[0]),
                "redemptions_payable_wei": str(liabilities[1]),
                "total_zero_yield_payable_wei": str(liabilities[2]),
            },
            "admin_values": {
                "internal_epoch": admin_values[0],
                "target_liquidity_percentage": admin_values[1],
                "incentive_alignment_percentage": admin_values[2],
                "staking_commission": admin_values[3],
                "boost_commission_rate": admin_values[4],
                "total_zero_yield_payable_wei": str(admin_values[5]),
            },
            "working_capital": {
                "staked_amount_wei": str(working[0]),
                "reserved_amount_wei": str(working[1]),
            },
            "atomic_capital": {
                "allocated_amount_wei": str(atomic[0]),
                "distributed_amount_wei": str(atomic[1]),
                "current_liquidity_wei": str(
                    _call_uint(args.rpc_url, shmonad, CURRENT_LIQUIDITY, block_tag)
                ),
            },
            "global_pending": {
                "pending_staking_wei": str(pending[0]),
                "pending_unstaking_wei": str(pending[1]),
            },
            "global_cash_flows": cash_flows,
        },
        "validators": {
            "active_count": active_count,
            "active_ids_in_crank_order": active_ids,
            "runtime_targets_complete": all(item["runtime_target_verified"] for item in validators),
            "entries": validators,
        },
        "representative_accounts": representative_accounts,
        "representative_zero_yield_sum_wei": str(zero_yield_sum),
        "policy": {
            "policy_count": policy_count,
            "policy_id": args.policy_id,
            "escrow_duration_blocks": policy_words[0],
            "active": bool(policy_words[1]),
            "primary_agent": _decode_address_word(policy_words[2]),
            "agents": policy_agents,
            "account": args.policy_account,
            "committed_shares": str(committed),
            "uncommitting_shares": str(uncommitting),
        },
        "checks": {
            "release_commit_recorded": bool(args.release_commit),
            "shmonad_open": not bool(status[1]),
            "shmonad_not_frozen": not bool(status[0]),
            "crank_idle": next_validator.lower() == "0x0000000000000000000000000000000000000000",
            "safe_is_shmonad_owner": owner.lower() == safe.lower(),
            "safe_is_one_of_one": safe_threshold == 1 and len(safe_owners) == 1,
            "proxy_admin_matches_slot": proxy_admin_slot.lower() == proxy_admin.lower(),
            "validator_manifest_matches_live_order": active_ids == manifest_ids,
            "all_validator_coinbase_mappings_match": all(
                item["manifest_coinbase_matches"] for item in validators
            ),
            "all_validator_auth_addresses_match": all(
                item["manifest_auth_matches_live"] for item in validators
            ),
            "all_coinbase_cached_auth_matches_live": all(
                item["legacy_coinbase"]["cached_auth_matches_live"] for item in validators
            ),
            "all_coinbase_identity_checks_pass": all(
                item["legacy_coinbase"]["mapping_verified"] for item in validators
            ),
            "representative_zero_yield_reconciles": zero_yield_sum == liabilities[2],
            "traditional_unstake_present": any(
                int(item["traditional_unstake"]["amount_mon_wei"]) > 0
                for item in representative_accounts
            ),
            "policy_position_present": committed > 0,
            "atomic_liquidity_present": atomic[0] > 0,
            "runtime_targets_complete": all(item["runtime_target_verified"] for item in validators),
        },
    }
    return snapshot


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--rpc-url", required=True)
    parser.add_argument("--chain-id", type=int, default=10143)
    parser.add_argument("--block", type=int, help="Snapshot block; defaults to latest")
    parser.add_argument("--release-commit", required=True)
    parser.add_argument("--shmonad", required=True)
    parser.add_argument("--proxy-admin", required=True)
    parser.add_argument("--safe", required=True)
    parser.add_argument("--deployer", required=True)
    parser.add_argument("--validator-manifest", required=True)
    parser.add_argument("--representative-account", action="append", required=True)
    parser.add_argument("--policy-id", type=int, required=True)
    parser.add_argument("--policy-account", required=True)
    parser.add_argument("--out", required=True)
    args = parser.parse_args()

    snapshot = capture_snapshot(args)
    output = pathlib.Path(args.out)
    output.parent.mkdir(parents=True, exist_ok=True)
    with output.open("w") as fh:
        json.dump(snapshot, fh, indent=2)
        fh.write("\n")
    print(
        f"wrote {output}: block {snapshot['network']['block_number']}, "
        f"{snapshot['validators']['active_count']} validators"
    )


if __name__ == "__main__":
    main()
