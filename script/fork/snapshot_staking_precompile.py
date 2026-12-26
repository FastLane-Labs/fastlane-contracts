#!/usr/bin/env python3

import json
import os
import sys
import time
from dataclasses import dataclass
from typing import Any, Dict, List, Tuple

import urllib.error
import urllib.request
from concurrent.futures import ThreadPoolExecutor, as_completed


PRECOMPILE_ADDRESS = "0x0000000000000000000000000000000000001000"
DEFAULT_MULTICALL3_ADDRESS = "0xcA11bde05977b3631167028862bE2a173976CA11"
DEFAULT_RPC_USER_AGENT = "fastlane-contracts-snapshot/1.0"

# Selectors from Monad docs:
# - getEpoch()                           : 0x757991a8
# - getValidator(uint64)                 : 0x2b6d639a
# - getDelegator(uint64,address)         : 0x573c1ce0
# - getWithdrawalRequest(uint64,address,uint8): 0x56fa2045
SELECTOR_GET_EPOCH = bytes.fromhex("757991a8")
SELECTOR_GET_VALIDATOR = bytes.fromhex("2b6d639a")
SELECTOR_GET_DELEGATOR = bytes.fromhex("573c1ce0")
SELECTOR_GET_WITHDRAWAL_REQUEST = bytes.fromhex("56fa2045")
SELECTOR_MULTICALL3_AGGREGATE3 = bytes.fromhex("82ad56cb")  # aggregate3((address,bool,bytes)[])


def _die(msg: str) -> None:
    # IMPORTANT: Foundry's `vm.ffi` treats any stderr output as a failure condition.
    # Keep all error reporting on stdout and exit non-zero.
    print(msg)
    sys.exit(1)


def _hex_to_bytes0x(s: str) -> bytes:
    if not s.startswith("0x"):
        _die(f"expected 0x-hex string, got: {s}")
    s2 = s[2:]
    if len(s2) % 2 != 0:
        s2 = "0" + s2
    return bytes.fromhex(s2)


def _pad32(b: bytes) -> bytes:
    if len(b) > 32:
        _die("internal error: >32 bytes")
    return b + (b"\x00" * (32 - len(b)))


def _u256(n: int) -> bytes:
    if n < 0 or n >= 1 << 256:
        _die(f"uint256 out of range: {n}")
    return n.to_bytes(32, "big")


def _u64(n: int) -> bytes:
    if n < 0 or n >= 1 << 64:
        _die(f"uint64 out of range: {n}")
    return _u256(n)


def _bool(v: bool) -> bytes:
    return _u256(1 if v else 0)


def _addr(a: str) -> bytes:
    b = _hex_to_bytes0x(a)
    if len(b) != 20:
        _die(f"address must be 20 bytes: {a}")
    # ABI address is left-padded to 32 bytes (12 leading zeros + 20-byte address).
    return (b"\x00" * 12) + b


def _encode_bytes(b: bytes) -> bytes:
    return _u256(len(b)) + _pad32(b) if len(b) <= 32 else _u256(len(b)) + b + (b"\x00" * ((32 - (len(b) % 32)) % 32))


def _is_hex_address(s: str) -> bool:
    if not s.startswith("0x"):
        return False
    return len(s) == 42


def _parse_val_ids(val_ids_csv: str) -> List[int]:
    if val_ids_csv.strip() == "":
        return []
    out: List[int] = []
    for part in val_ids_csv.split(","):
        p = part.strip()
        if p == "":
            continue
        out.append(int(p, 0))
    return out


def _parse_withdraw_pairs(pairs_csv: str) -> List[Tuple[int, int]]:
    # Format: "valId:withdrawId,valId:withdrawId"
    if pairs_csv.strip() == "":
        return []
    out: List[Tuple[int, int]] = []
    seen = set()
    for part in pairs_csv.split(","):
        p = part.strip()
        if p == "":
            continue
        if ":" not in p:
            _die(f"invalid withdraw_pairs entry (expected valId:withdrawId): {p}")
        a, b = p.split(":", 1)
        vid = int(a.strip(), 0)
        wid = int(b.strip(), 0)
        if vid < 0 or vid >= 1 << 64:
            _die(f"withdraw_pairs valId out of range: {vid}")
        if wid < 1 or wid > 255:
            _die(f"withdraw_pairs withdrawalId out of range [1,255]: {wid}")
        key = (vid, wid)
        if key in seen:
            continue
        seen.add(key)
        out.append(key)
    return out


def _rpc_headers() -> Dict[str, str]:
    # Some providers/WAF rules reject Python default requests without an explicit User-Agent.
    user_agent = os.environ.get("SNAPSHOT_RPC_USER_AGENT", "").strip()
    if user_agent == "":
        user_agent = DEFAULT_RPC_USER_AGENT

    return {
        "Content-Type": "application/json",
        "Accept": "application/json",
        "User-Agent": user_agent,
    }


def _rpc_single(rpc_url: str, call: Dict[str, Any]) -> Dict[str, Any]:
    headers = _rpc_headers()
    data = json.dumps(call).encode("utf-8")
    req = urllib.request.Request(rpc_url, data=data, headers=headers, method="POST")
    last_err: str = ""
    for attempt in range(5):
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                body = resp.read()
            result = json.loads(body.decode("utf-8"))
            if not isinstance(result, dict):
                _die(f"expected JSON-RPC object, got: {type(result)}")
            return result
        except urllib.error.HTTPError as e:
            last_err = f"rpc http error: {e.code} {e.reason}"
        except Exception as e:
            last_err = f"rpc error: {e}"

        time.sleep(0.2 * (2 ** attempt))

    _die(last_err)
    return {}


def _rpc_batch(rpc_url: str, calls: List[Dict[str, Any]]) -> List[Dict[str, Any]]:
    headers = _rpc_headers()
    data = json.dumps(calls).encode("utf-8")
    req = urllib.request.Request(rpc_url, data=data, headers=headers, method="POST")
    last_err: str = ""
    for attempt in range(5):
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                body = resp.read()
            results = json.loads(body.decode("utf-8"))
            if not isinstance(results, list):
                # Some RPCs don't support batch; fall back to single-call mode.
                if len(calls) == 1 and isinstance(results, dict):
                    return [results]
                single_results = [_rpc_single(rpc_url, call) for call in calls]
                single_results.sort(key=lambda x: x.get("id", 0))
                return single_results
            results.sort(key=lambda x: x.get("id", 0))
            return results
        except urllib.error.HTTPError as e:
            # Avoid printing huge HTML (Cloudflare 520 pages) into Foundry output.
            last_err = f"rpc http error: {e.code} {e.reason}"
        except Exception as e:
            last_err = f"rpc error: {e}"

        # backoff: 0.2s, 0.4s, 0.8s, 1.6s, 3.2s
        time.sleep(0.2 * (2 ** attempt))

    _die(last_err)

    if not isinstance(results, list):
        _die(f"expected JSON-RPC batch list, got: {type(results)}")
    results.sort(key=lambda x: x.get("id", 0))
    return results


def _eth_get_code(address: str, block_hex: str, call_id: int) -> Dict[str, Any]:
    return {"jsonrpc": "2.0", "id": call_id, "method": "eth_getCode", "params": [address, block_hex]}


def _eth_call(to: str, data: bytes, block_hex: str, call_id: int) -> Dict[str, Any]:
    return {
        "jsonrpc": "2.0",
        "id": call_id,
        "method": "eth_call",
        "params": [
            {"to": to, "data": "0x" + data.hex()},
            block_hex,
        ],
    }


def _word(data: bytes, idx: int) -> int:
    start = idx * 32
    end = start + 32
    if end > len(data):
        _die("ABI decode out of bounds")
    return int.from_bytes(data[start:end], "big")


def _word_bytes(data: bytes, idx: int) -> bytes:
    start = idx * 32
    end = start + 32
    if end > len(data):
        _die("ABI decode out of bounds")
    return data[start:end]


def _decode_address_word(word32: bytes) -> str:
    return "0x" + word32[12:].hex()


def _decode_bytes_at(data: bytes, offset: int) -> bytes:
    if offset + 32 > len(data):
        _die("ABI dynamic offset out of bounds")
    length = int.from_bytes(data[offset : offset + 32], "big")
    start = offset + 32
    end = start + length
    if end > len(data):
        _die("ABI dynamic length out of bounds")
    return data[start:end]


@dataclass
class ValidatorSeed:
    valId: int
    authAddress: str
    consensusStake: int
    consensusCommission: int
    snapshotStake: int
    snapshotCommission: int
    executionAccumulator: int
    executionUnclaimedRewards: int
    secpPubkey: bytes
    blsPubkey: bytes


@dataclass
class DelegatorSeed:
    valId: int
    delegator: str
    stake: int
    lastAccumulator: int
    rewards: int
    deltaStake: int
    nextDeltaStake: int
    deltaEpoch: int
    nextDeltaEpoch: int


@dataclass
class WithdrawalSeed:
    valId: int
    delegator: str
    withdrawalId: int
    amount: int
    accumulator: int
    epoch: int


def _encode_validator_seed(seed: ValidatorSeed) -> bytes:
    # tuple layout (static head has 10 words + 2 offsets for bytes)
    static_words: List[bytes] = [
        _u64(seed.valId),
        _addr(seed.authAddress),
        _u256(seed.consensusStake),
        _u256(seed.consensusCommission),
        _u256(seed.snapshotStake),
        _u256(seed.snapshotCommission),
        _u256(seed.executionAccumulator),
        _u256(seed.executionUnclaimedRewards),
    ]

    # offsets are from start of tuple encoding
    head_size = 10 * 32  # 8 static words + 2 offsets
    secp_enc = _encode_bytes(seed.secpPubkey)
    bls_enc = _encode_bytes(seed.blsPubkey)

    offset_secp = head_size
    offset_bls = head_size + len(secp_enc)

    head = b"".join(static_words + [_u256(offset_secp), _u256(offset_bls)])
    return head + secp_enc + bls_enc


def _encode_delegator_seed(seed: DelegatorSeed) -> bytes:
    # all-static tuple: 10 words
    return b"".join(
        [
            _u64(seed.valId),
            _addr(seed.delegator),
            _u256(seed.stake),
            _u256(seed.lastAccumulator),
            _u256(seed.rewards),
            _u256(seed.deltaStake),
            _u256(seed.nextDeltaStake),
            _u64(seed.deltaEpoch),
            _u64(seed.nextDeltaEpoch),
        ]
    )


def _encode_withdrawal_seed(seed: WithdrawalSeed) -> bytes:
    # all-static tuple: 6 words
    return b"".join(
        [
            _u64(seed.valId),
            _addr(seed.delegator),
            _u256(seed.withdrawalId),
            _u256(seed.amount),
            _u256(seed.accumulator),
            _u64(seed.epoch),
        ]
    )


def _encode_dynamic_array_static(items: List[bytes]) -> bytes:
    # ABI encoding for T[] where T is a static type: len + concatenated elements.
    return _u256(len(items)) + b"".join(items)


def _encode_dynamic_array_dynamic(items: List[bytes]) -> bytes:
    # ABI encoding for T[] where T is a dynamic type: len + offsets + concatenated element encodings.
    n = len(items)
    # NOTE: Offsets in a dynamic array are relative to the start of the array data *after* the length word.
    # Example (bytes[] with 1 element): length=1, offset0=0x20, then element data at 0x40.
    head_size = n * 32
    offsets: List[bytes] = []
    tail = b""
    cur = head_size
    for item in items:
        offsets.append(_u256(cur))
        tail += item
        cur += len(item)
    return _u256(n) + b"".join(offsets) + tail


def _encode_snapshot(
    epoch: int,
    in_delay: bool,
    validators: List[ValidatorSeed],
    delegators: List[DelegatorSeed],
    withdrawals: List[WithdrawalSeed],
) -> bytes:
    # abi.encode(uint64,bool,ValidatorSeed[],DelegatorSeed[],WithdrawalSeed[])
    # head: 5 words (epoch, in_delay, offset_validators, offset_delegators, offset_withdrawals)
    head_size = 5 * 32

    # ValidatorSeed contains dynamic bytes, so ValidatorSeed[] is an array of dynamic elements (needs offsets).
    validators_enc = _encode_dynamic_array_dynamic([_encode_validator_seed(v) for v in validators])
    # DelegatorSeed is all-static, so DelegatorSeed[] can be encoded as concatenated elements.
    delegators_enc = _encode_dynamic_array_static([_encode_delegator_seed(d) for d in delegators])
    withdrawals_enc = _encode_dynamic_array_static([_encode_withdrawal_seed(w) for w in withdrawals])

    offset_validators = head_size
    offset_delegators = head_size + len(validators_enc)
    offset_withdrawals = head_size + len(validators_enc) + len(delegators_enc)

    head = b"".join(
        [
            _u64(epoch),
            _bool(in_delay),
            _u256(offset_validators),
            _u256(offset_delegators),
            _u256(offset_withdrawals),
        ]
    )
    return head + validators_enc + delegators_enc + withdrawals_enc


def _build_get_epoch() -> bytes:
    return SELECTOR_GET_EPOCH


def _build_get_validator(val_id: int) -> bytes:
    return SELECTOR_GET_VALIDATOR + _u64(val_id)


def _build_get_delegator(val_id: int, delegator: str) -> bytes:
    return SELECTOR_GET_DELEGATOR + _u64(val_id) + _addr(delegator)


def _build_get_withdrawal_request(val_id: int, delegator: str, withdraw_id: int) -> bytes:
    return SELECTOR_GET_WITHDRAWAL_REQUEST + _u64(val_id) + _addr(delegator) + _u256(withdraw_id)


def _encode_multicall3_call3(target: str, allow_failure: bool, call_data: bytes) -> bytes:
    # ABI encode: (address target, bool allowFailure, bytes callData)
    head_size = 3 * 32
    call_data_enc = _encode_bytes(call_data)
    return b"".join([_addr(target), _bool(allow_failure), _u256(head_size)]) + call_data_enc


def _build_multicall3_aggregate3(calls: List[Tuple[str, bool, bytes]]) -> bytes:
    # calldata for aggregate3((address,bool,bytes)[] calls)
    elems = [_encode_multicall3_call3(t, af, cd) for (t, af, cd) in calls]
    array_enc = _encode_dynamic_array_dynamic(elems)
    return SELECTOR_MULTICALL3_AGGREGATE3 + _u256(32) + array_enc


def _decode_multicall3_aggregate3_return(data: bytes) -> List[Tuple[bool, bytes]]:
    # Returns ABI: Result[] where Result = (bool success, bytes returnData)
    if len(data) < 32:
        _die("multicall3 returned short data")
    array_offset = _word(data, 0)
    if array_offset + 32 > len(data):
        _die("multicall3 return offset out of bounds")

    n = int.from_bytes(data[array_offset : array_offset + 32], "big")
    head = array_offset + 32
    if head + (n * 32) > len(data):
        _die("multicall3 return array head out of bounds")

    out: List[Tuple[bool, bytes]] = []
    for i in range(n):
        rel = int.from_bytes(data[head + (i * 32) : head + (i * 32) + 32], "big")
        elem = head + rel
        if elem + 64 > len(data):
            _die("multicall3 return element out of bounds")
        success = int.from_bytes(data[elem : elem + 32], "big") != 0
        bytes_rel = int.from_bytes(data[elem + 32 : elem + 64], "big")
        bytes_off = elem + bytes_rel
        if bytes_off + 32 > len(data):
            _die("multicall3 return bytes offset out of bounds")
        blen = int.from_bytes(data[bytes_off : bytes_off + 32], "big")
        bstart = bytes_off + 32
        bend = bstart + blen
        if bend > len(data):
            _die("multicall3 return bytes length out of bounds")
        out.append((success, data[bstart:bend]))
    return out


def main() -> None:
    if len(sys.argv) < 4:
        _die(
            "usage: snapshot_staking_precompile.py <rpc_url> <block_number|latest> <shmonad_address> [val_ids_csv] [withdraw_id_max] [withdraw_pairs_csv]"
        )

    rpc_url = sys.argv[1].strip()
    block_arg = sys.argv[2].strip()
    shmonad = sys.argv[3].strip()
    val_ids_csv = sys.argv[4].strip() if len(sys.argv) >= 5 else ""
    withdraw_id_max_arg = sys.argv[5].strip() if len(sys.argv) >= 6 else ""
    withdraw_pairs_csv = sys.argv[6].strip() if len(sys.argv) >= 7 else ""

    if rpc_url == "":
        _die("rpc_url cannot be empty")
    if block_arg == "":
        _die("block_number cannot be empty")
    if not _is_hex_address(shmonad):
        _die(f"invalid shmonad address: {shmonad}")

    val_ids = _parse_val_ids(val_ids_csv)
    withdraw_id_max = 0
    if withdraw_id_max_arg != "":
        withdraw_id_max = int(withdraw_id_max_arg, 0)
        if withdraw_id_max < 0 or withdraw_id_max > 255:
            _die("withdraw_id_max must be in [0,255]")

    withdraw_pairs = _parse_withdraw_pairs(withdraw_pairs_csv)

    if block_arg.lower() == "latest":
        block_hex = "latest"
    else:
        block_num = int(block_arg, 0)
        if block_num < 0:
            _die("block_number must be non-negative")
        block_hex = hex(block_num)

    # Optional optimization: execute many precompile reads inside one `eth_call` to Multicall3.
    # This is enabled by default because it minimizes RPC request count and tends to be more robust against
    # per-call overhead on shared providers. Disable via `SNAPSHOT_USE_MULTICALL3=0`.
    use_multicall = os.environ.get("SNAPSHOT_USE_MULTICALL3", "1").strip() not in ("0", "false", "FALSE", "no", "NO")
    multicall3_address = os.environ.get("SNAPSHOT_MULTICALL3_ADDRESS", DEFAULT_MULTICALL3_ADDRESS).strip()
    if not _is_hex_address(multicall3_address):
        _die(f"invalid multicall3 address: {multicall3_address}")

    if use_multicall:
        # Disable multicall automatically if it's not deployed at this block.
        code_results = _rpc_batch(rpc_url, [_eth_get_code(multicall3_address, block_hex, 1)])
        code_resp = code_results[0] if code_results else None
        code_hex = code_resp.get("result", "0x") if isinstance(code_resp, dict) else "0x"
        if not isinstance(code_hex, str) or code_hex == "0x" or code_hex == "0x0":
            use_multicall = False

    # 1) Get epoch in its own call (fast + avoids huge batch failure hiding the root cause).
    epoch_results = _rpc_batch(rpc_url, [_eth_call(PRECOMPILE_ADDRESS, _build_get_epoch(), block_hex, 1)])
    epoch_resp = epoch_results[0] if epoch_results else None
    if not epoch_resp or "result" not in epoch_resp:
        _die("missing getEpoch response")
    epoch_data = _hex_to_bytes0x(epoch_resp["result"])
    if len(epoch_data) < 64:
        _die("getEpoch returned short data")
    epoch = _word(epoch_data, 0) & ((1 << 64) - 1)
    in_delay = _word(epoch_data, 1) != 0

    # 2) Fetch validators/delegators in parallel batches.
    # Each valId needs 2 eth_calls; we batch by N validatorIds to keep requests smaller.
    batch_size = 20
    try:
        env_bs = int(os.environ.get("SNAPSHOT_VALIDATOR_BATCH_SIZE", ""), 10)
        if env_bs > 0:
            batch_size = env_bs
    except Exception:
        batch_size = 20

    def fetch_chunk(chunk: List[int]) -> Dict[int, Tuple[bytes, bytes]]:
        out: Dict[int, Tuple[bytes, bytes]] = {}

        if use_multicall:
            subcalls: List[Tuple[str, bool, bytes]] = []
            for vid in chunk:
                subcalls.append((PRECOMPILE_ADDRESS, True, _build_get_validator(vid)))
                subcalls.append((PRECOMPILE_ADDRESS, True, _build_get_delegator(vid, shmonad)))

            data = _build_multicall3_aggregate3(subcalls)
            results = _rpc_batch(rpc_url, [_eth_call(multicall3_address, data, block_hex, 1)])
            resp = results[0] if results else None
            if not resp or "result" not in resp:
                _die("missing multicall3 response for validator chunk")
            decoded = _decode_multicall3_aggregate3_return(_hex_to_bytes0x(resp["result"]))
            if len(decoded) != len(subcalls):
                _die("multicall3 returned unexpected validator result length")

            idx = 0
            for vid in chunk:
                ok_v, v_bytes = decoded[idx]; idx += 1
                ok_d, d_bytes = decoded[idx]; idx += 1
                if not ok_v:
                    _die(f"multicall3 getValidator failed for valId={vid}")
                if not ok_d:
                    _die(f"multicall3 getDelegator failed for valId={vid}")
                out[vid] = (v_bytes, d_bytes)
            return out

        calls: List[Dict[str, Any]] = []
        cid = 1
        for vid in chunk:
            calls.append(_eth_call(PRECOMPILE_ADDRESS, _build_get_validator(vid), block_hex, cid))
            cid += 1
            calls.append(_eth_call(PRECOMPILE_ADDRESS, _build_get_delegator(vid, shmonad), block_hex, cid))
            cid += 1
        results = _rpc_batch(rpc_url, calls)
        by_id: Dict[int, Dict[str, Any]] = {int(r.get("id", 0)): r for r in results}
        rid = 1
        for vid in chunk:
            v_resp = by_id.get(rid); rid += 1
            d_resp = by_id.get(rid); rid += 1
            if not v_resp or "result" not in v_resp:
                _die(f"missing getValidator response for valId={vid}")
            if not d_resp or "result" not in d_resp:
                _die(f"missing getDelegator response for valId={vid}")
            out[vid] = (_hex_to_bytes0x(v_resp["result"]), _hex_to_bytes0x(d_resp["result"]))
        return out

    chunks: List[List[int]] = [val_ids[i : i + batch_size] for i in range(0, len(val_ids), batch_size)]
    raw_map: Dict[int, Tuple[bytes, bytes]] = {}
    if chunks:
        with ThreadPoolExecutor(max_workers=min(8, len(chunks))) as ex:
            futs = [ex.submit(fetch_chunk, ch) for ch in chunks]
            for fut in as_completed(futs):
                raw_map.update(fut.result())

    validators_out: List[ValidatorSeed] = []
    delegators_out: List[DelegatorSeed] = []
    withdrawals_out: List[WithdrawalSeed] = []

    for val_id in val_ids:
        v_bytes, d_bytes = raw_map.get(val_id, (b"", b""))
        if not v_bytes or not d_bytes:
            _die(f"missing chunk result for valId={val_id}")
        # 12-head words expected (with 2 dynamic offsets at the end)
        if len(v_bytes) < 32 * 12:
            _die(f"getValidator returned short data for valId={val_id}")

        auth_address = _decode_address_word(_word_bytes(v_bytes, 0))
        execution_accumulator = _word(v_bytes, 3)
        execution_unclaimed = _word(v_bytes, 5)
        consensus_stake = _word(v_bytes, 6)
        consensus_commission = _word(v_bytes, 7)
        snapshot_stake = _word(v_bytes, 8)
        snapshot_commission = _word(v_bytes, 9)

        secp_offset = _word(v_bytes, 10)
        bls_offset = _word(v_bytes, 11)
        secp_pub = b""
        bls_pub = b""
        # Best-effort pubkey extraction; allow empty/invalid offsets.
        try:
            if secp_offset != 0:
                secp_pub = _decode_bytes_at(v_bytes, secp_offset)
            if bls_offset != 0:
                bls_pub = _decode_bytes_at(v_bytes, bls_offset)
        except Exception:
            secp_pub = b""
            bls_pub = b""

        validators_out.append(
            ValidatorSeed(
                valId=val_id,
                authAddress=auth_address,
                consensusStake=consensus_stake,
                consensusCommission=consensus_commission,
                snapshotStake=snapshot_stake,
                snapshotCommission=snapshot_commission,
                executionAccumulator=execution_accumulator,
                executionUnclaimedRewards=execution_unclaimed,
                secpPubkey=secp_pub,
                blsPubkey=bls_pub,
            )
        )

        if len(d_bytes) < 32 * 7:
            _die(f"getDelegator returned short data for valId={val_id}")

        stake = _word(d_bytes, 0)
        last_acc = _word(d_bytes, 1)
        rewards = _word(d_bytes, 2)
        delta_stake = _word(d_bytes, 3)
        next_delta_stake = _word(d_bytes, 4)
        delta_epoch = _word(d_bytes, 5) & ((1 << 64) - 1)
        next_delta_epoch = _word(d_bytes, 6) & ((1 << 64) - 1)

        delegators_out.append(
            DelegatorSeed(
                valId=val_id,
                delegator=shmonad,
                stake=stake,
                lastAccumulator=last_acc,
                rewards=rewards,
                deltaStake=delta_stake,
                nextDeltaStake=next_delta_stake,
                deltaEpoch=delta_epoch,
                nextDeltaEpoch=next_delta_epoch,
            )
        )

    # 3) Fetch withdrawal requests.
    # Priority:
    #  - If withdraw_pairs_csv is provided, fetch exactly those (preferred; minimizes RPC).
    #  - Else if withdraw_id_max > 0, do bounded scanning per validator in [1..withdraw_id_max].
    pairs: List[Tuple[int, int]] = []
    if withdraw_pairs:
        pairs = withdraw_pairs
    elif withdraw_id_max > 0 and val_ids:
        for vid in val_ids:
            for wid in range(1, withdraw_id_max + 1):
                pairs.append((vid, wid))

    if pairs:

        max_calls = 60
        try:
            env_mc = int(os.environ.get("SNAPSHOT_WITHDRAWAL_MAX_CALLS", ""), 10)
            if env_mc > 0:
                max_calls = env_mc
        except Exception:
            max_calls = 60

        def fetch_withdraw_chunk(chunk: List[Tuple[int, int]]) -> List[WithdrawalSeed]:
            out_local: List[WithdrawalSeed] = []

            if use_multicall:
                subcalls: List[Tuple[str, bool, bytes]] = []
                for (vid, wid) in chunk:
                    subcalls.append((PRECOMPILE_ADDRESS, True, _build_get_withdrawal_request(vid, shmonad, wid)))
                data = _build_multicall3_aggregate3(subcalls)
                results = _rpc_batch(rpc_url, [_eth_call(multicall3_address, data, block_hex, 1)])
                resp = results[0] if results else None
                if not resp or "result" not in resp:
                    _die("missing multicall3 response for withdrawal chunk")
                decoded = _decode_multicall3_aggregate3_return(_hex_to_bytes0x(resp["result"]))
                if len(decoded) != len(subcalls):
                    _die("multicall3 returned unexpected withdrawal result length")

                for ((vid, wid), (ok, raw_bytes)) in zip(chunk, decoded):
                    if not ok:
                        continue
                    if len(raw_bytes) < 96:
                        continue
                    amount = _word(raw_bytes, 0)
                    acc = _word(raw_bytes, 1)
                    wepoch = _word(raw_bytes, 2) & ((1 << 64) - 1)
                    if amount == 0 and acc == 0 and wepoch == 0:
                        continue
                    out_local.append(
                        WithdrawalSeed(
                            valId=vid,
                            delegator=shmonad,
                            withdrawalId=wid,
                            amount=amount,
                            accumulator=acc,
                            epoch=wepoch,
                        )
                    )

                return out_local

            # Fallback: JSON-RPC batching.
            calls: List[Dict[str, Any]] = []
            cid = 1
            for (vid, wid) in chunk:
                calls.append(_eth_call(PRECOMPILE_ADDRESS, _build_get_withdrawal_request(vid, shmonad, wid), block_hex, cid))
                cid += 1
            results = _rpc_batch(rpc_url, calls)
            by_id: Dict[int, Dict[str, Any]] = {int(r.get("id", 0)): r for r in results}
            rid = 1
            for (vid, wid) in chunk:
                resp = by_id.get(rid)
                rid += 1
                # Missing / error / revert -> treat as empty withdrawal slot.
                if not resp or "result" not in resp:
                    continue
                raw = resp["result"]
                if not isinstance(raw, str) or not raw.startswith("0x"):
                    continue
                data = _hex_to_bytes0x(raw)
                if len(data) < 96:
                    continue
                amount = _word(data, 0)
                acc = _word(data, 1)
                wepoch = _word(data, 2) & ((1 << 64) - 1)
                if amount == 0 and acc == 0 and wepoch == 0:
                    continue
                out_local.append(
                    WithdrawalSeed(
                        valId=vid,
                        delegator=shmonad,
                        withdrawalId=wid,
                        amount=amount,
                        accumulator=acc,
                        epoch=wepoch,
                    )
                )
            return out_local

        withdraw_chunks: List[List[Tuple[int, int]]] = [pairs[i : i + max_calls] for i in range(0, len(pairs), max_calls)]
        if withdraw_chunks:
            with ThreadPoolExecutor(max_workers=min(8, len(withdraw_chunks))) as ex:
                futs = [ex.submit(fetch_withdraw_chunk, ch) for ch in withdraw_chunks]
                for fut in as_completed(futs):
                    withdrawals_out.extend(fut.result())

    out = _encode_snapshot(
        epoch=epoch,
        in_delay=in_delay,
        validators=validators_out,
        delegators=delegators_out,
        withdrawals=withdrawals_out,
    )
    # IMPORTANT: Emit as `0x...` hex. Foundry's `vm.ffi` hex-decodes stdout into raw bytes.
    sys.stdout.write("0x" + out.hex())


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except Exception as e:
        _die(f"unhandled error: {e}")
