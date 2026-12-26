#!/usr/bin/env python3
"""
Enumerate legacy zero-yield (hMON) holders on a live ShMonad deployment.

Why this exists
---------------

Before v1.2, zero-yield balances live in `s_zeroYieldBalances` on ShMonad with
no ERC-20 surface. After v1.2 ships, every legacy holder needs a one-time
`Transfer(address(0), holder, balance)` event so wallets and indexers discover
their hMON balance. `HolisticMON.activate(account)` emits exactly that event
([HolisticMON.sol#L101-L115](../../src/shmonad/HolisticMON.sol#L101)). Untouched
holders auto-activate on their first transfer, but indexers seeing them
beforehand will under-report — so the upgrade plan calls for an explicit sweep.

This script discovers every account that ever held a zero-yield balance,
filters to those with a non-zero balance now, and emits a JSON manifest plus
optional Safe Transaction Builder-formatted files using activate(address[]).
The file format is for review convenience: activation is permissionless and
the encoded transactions may be submitted by any funded address.

Usage
-----

    export MONAD_RPC_URL=https://...   # archive endpoint required for full history
    python3 script/shmonad/enumerate_zero_yield_holders.py \\
        --network mainnet \\
        --from-block <deployment_block> \\
        --out legacy_hmon_holders.json \\
        --safe-batch legacy_hmon_activate_safe.json \\
        --hmon 0x<HolisticMON proxy address> \\
        --activation-batch-size 250

After executing one or more generated activation transactions, reconcile completion with:

    python3 script/shmonad/enumerate_zero_yield_holders.py \\
        --rpc-url $MONAD_RPC_URL \\
        --reconcile-plan legacy_hmon_activate_safe-plan.json

Run with `--help` for every flag.

The default chunk size of 100 fits the conservative limits exposed by public
Monad RPCs. Pass `--chunk-size` higher when using an archive provider with a
larger `eth_getLogs` window.
"""

import argparse
import concurrent.futures
import json
import os
import pathlib
import sys
import time
import urllib.error
import urllib.request


# Operational ShMonad proxy defaults. Override with --shmonad for forks,
# rehearsals, or if production addresses are rotated.
SHMONAD_MAINNET_PROXY = "0x1B68626dCa36c7fE922fD2d55E4f631d962dE19c"
SHMONAD_TESTNET_PROXY = "0x282BdDFF5e58793AcAb65438b257Dbd15A8745C9"

# Constant `OWNER_COMMISSION_ACCOUNT` from src/shmonad/Constants.sol. Owner
# commissions accrue to this synthetic address rather than through the deposit
# event path, so it is included as a discovery seed.
OWNER_COMMISSION_ACCOUNT = "0x1111111111111111111111111111111111111111"

# keccak256("DepositToZeroYieldTranche(address,address,uint256)")
DEPOSIT_TOPIC = "0x74fa4be68bbca443c265c9cbcea4341640d9c00fb07d700fb8c7ab34e666fc2b"
# keccak256("ZeroYieldBalanceConvertedToShares(address,address,uint256,uint256)")
CONVERT_TOPIC = "0x2189dd61ba10a76e3348bbca899b71e3e23de0828ef127051ae8c506eda66f33"
# keccak256("Transfer(address,address,uint256)")
TRANSFER_TOPIC = "0xddf252ad1be2c89b69c2b068fc378daa952ba7f163c4a11628f55a4df523b3ef"
ZERO_ADDRESS = "0x0000000000000000000000000000000000000000"

# bytes4(keccak256("balanceOfZeroYieldTranche(address)")) — confirmed via cast sig.
BALANCE_OF_ZY_SELECTOR = "0x1d07c5cf"
# bytes4(keccak256("globalLiabilities()"))
GLOBAL_LIABILITIES_SELECTOR = "0x79251e7e"
# bytes4(keccak256("activate(address[])"))
ACTIVATE_BATCH_SELECTOR = "0x5293840d"
# bytes4(keccak256("isActivated(address)"))
IS_ACTIVATED_SELECTOR = "0xc9faa7c5"

DEFAULT_ACTIVATION_BATCH_SIZE = 250


class RPCError(RuntimeError):
    pass


def _rpc(rpc_url, method, params, retries=6, backoff=2):
    """POST a JSON-RPC request and return the parsed `result` field.

    Retries on transient transport errors with exponential backoff. RPC errors
    (HTTP 200 with an `error` body) bubble up immediately because the upstream
    call was actually evaluated and we want the operator to see it.
    """
    payload = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}).encode()
    last_exc = None
    for attempt in range(retries):
        req = urllib.request.Request(
            rpc_url,
            data=payload,
            headers={"Content-Type": "application/json", "User-Agent": "shmonad-v1.2-rollout/1.0"},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                body = json.loads(resp.read().decode())
        except (urllib.error.URLError, TimeoutError) as exc:
            last_exc = exc
            time.sleep(backoff ** attempt)
            continue

        if "error" in body:
            raise RPCError(f"{method} failed: {body['error']}")
        return body["result"]

    raise RPCError(f"{method} failed after {retries} attempts: {last_exc}")


def _rpc_batch(rpc_url, calls, retries=6, backoff=2):
    """POST an ordered JSON-RPC batch and return results in call order."""
    payload = json.dumps([
        {"jsonrpc": "2.0", "id": index, "method": method, "params": params}
        for index, (method, params) in enumerate(calls)
    ]).encode()
    last_exc = None
    for attempt in range(retries):
        req = urllib.request.Request(
            rpc_url,
            data=payload,
            headers={"Content-Type": "application/json", "User-Agent": "shmonad-v1.2-rollout/1.0"},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                body = json.loads(resp.read().decode())
        except (urllib.error.URLError, TimeoutError) as exc:
            last_exc = exc
            time.sleep(backoff ** attempt)
            continue

        if not isinstance(body, list):
            raise RPCError(f"JSON-RPC batch returned a non-list response: {body}")
        responses = {int(item["id"]): item for item in body}
        results = []
        for index in range(len(calls)):
            item = responses.get(index)
            if item is None:
                raise RPCError(f"JSON-RPC batch omitted response id {index}")
            if "error" in item:
                raise RPCError(f"JSON-RPC batch call {index} failed: {item['error']}")
            results.append(item["result"])
        return results

    raise RPCError(f"JSON-RPC batch failed after {retries} attempts: {last_exc}")


def _post_json(url, payload, retries=6, backoff=2):
    """POST JSON to a non-RPC endpoint and return the decoded response."""
    encoded = json.dumps(payload).encode()
    last_exc = None
    for attempt in range(retries):
        req = urllib.request.Request(
            url,
            data=encoded,
            headers={"Content-Type": "application/json", "User-Agent": "shmonad-v1.2-rollout/1.0"},
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=30) as resp:
                body = json.loads(resp.read().decode())
        except (urllib.error.URLError, TimeoutError) as exc:
            last_exc = exc
            time.sleep(backoff ** attempt)
            continue

        if body.get("errors"):
            raise RPCError(f"GraphQL request failed: {body['errors']}")
        return body

    raise RPCError(f"GraphQL request failed after {retries} attempts: {last_exc}")


def _to_hex(value):
    if isinstance(value, str) and value.startswith("0x"):
        return value
    return hex(int(value))


def _topic_to_address(topic):
    return "0x" + topic[-40:].lower()


def _format_int(amount, decimals=18):
    whole, frac = divmod(amount, 10 ** decimals)
    return f"{whole}.{frac:0{decimals}d}".rstrip("0").rstrip(".")


def _resolve_network(args):
    if args.shmonad:
        return args.shmonad
    network = (args.network or "mainnet").lower()
    if network == "mainnet":
        return SHMONAD_MAINNET_PROXY
    if network == "testnet":
        return SHMONAD_TESTNET_PROXY
    raise SystemExit(f"unknown --network {args.network!r}; pass --shmonad to override")


def _fetch_logs(rpc_url, address, topic, start_block, end_block):
    return _rpc(rpc_url, "eth_getLogs", [{
        "address": address,
        "topics": [topic],
        "fromBlock": _to_hex(start_block),
        "toBlock": _to_hex(end_block),
    }])


def discover_candidates(
    rpc_url, shmonad, from_block, to_block, chunk_size, verbose, workers=1, rpc_batch_size=1
):
    """Walk DepositToZeroYieldTranche / ZeroYieldBalanceConvertedToShares logs.

    Returns the union of every receiver and `from` address ever observed in
    the two events, plus OWNER_COMMISSION_ACCOUNT. This is intentionally a
    superset: it stays correct even if event indexing semantics change later.
    The current-balance filter in `verify_balances` removes accounts that have
    since drained.
    """
    seeds = {OWNER_COMMISSION_ACCOUNT.lower()}
    queries = []
    cursor = from_block
    while cursor <= to_block:
        window_end = min(cursor + chunk_size - 1, to_block)
        for topic, label, owner_index in (
            (DEPOSIT_TOPIC, "Deposit", 2),
            (CONVERT_TOPIC, "Convert", 1),
        ):
            queries.append((cursor, window_end, topic, label, owner_index))
        cursor = window_end + 1

    def fetch(query_batch):
        if len(query_batch) == 1:
            query = query_batch[0]
            start, end, topic, _label, _owner_index = query
            return [(query, _fetch_logs(rpc_url, shmonad, topic, start, end))]
        calls = []
        for start, end, topic, _label, _owner_index in query_batch:
            calls.append(("eth_getLogs", [{
                "address": shmonad,
                "topics": [topic],
                "fromBlock": _to_hex(start),
                "toBlock": _to_hex(end),
            }]))
        return list(zip(query_batch, _rpc_batch(rpc_url, calls)))

    query_batches = [
        queries[index:index + rpc_batch_size]
        for index in range(0, len(queries), rpc_batch_size)
    ]

    if workers == 1:
        results = map(fetch, query_batches)
    else:
        executor = concurrent.futures.ThreadPoolExecutor(max_workers=workers)
        results = executor.map(fetch, query_batches)

    try:
        for batch_results in results:
            for (cursor, window_end, _topic, label, owner_index), logs in batch_results:
                for entry in logs:
                    topics = entry.get("topics", [])
                    if len(topics) <= owner_index:
                        continue
                    seeds.add(_topic_to_address(topics[owner_index]))
                if verbose and logs:
                    print(
                        f"  [{label}] {cursor}-{window_end}: +{len(logs)} logs "
                        f"(total seeds={len(seeds)})",
                        file=sys.stderr,
                    )
    finally:
        if workers != 1:
            executor.shutdown(wait=True)

    return sorted(seeds)


def discover_candidates_from_envio(graphql_url, chain_id, hmon, to_block, verbose, page_size=1000):
    """Discover legacy candidate addresses from the event-only Envio deployment.

    This is a history-discovery optimization only. The resulting candidates are
    still balance-checked through fixed-block RPC calls and must sum exactly to
    ShMonad's onchain `totalZeroYieldPayable` liability before a manifest is
    accepted. The query excludes the high-volume owner-commission deposit rows;
    their reserved receiver is included explicitly as a seed. It also includes
    non-mint hMON transfer participants; mint recipients already come from the
    ShMonad zero-yield events or the explicit owner-commission seed.
    """
    metadata_query = """
      query($chainId:Int!) {
        chain_metadata(where:{chain_id:{_eq:$chainId}}) {
          latest_processed_block
          start_block
        }
      }
    """
    metadata_body = _post_json(graphql_url, {
        "query": metadata_query,
        "variables": {"chainId": chain_id},
    })
    metadata_rows = metadata_body.get("data", {}).get("chain_metadata", [])
    if len(metadata_rows) != 1:
        raise RPCError(f"expected one chain_metadata row for chain {chain_id}, got {metadata_rows}")
    metadata = metadata_rows[0]
    latest_processed = int(metadata["latest_processed_block"])
    if latest_processed < to_block:
        raise RPCError(
            f"event indexer is behind manifest block: processed={latest_processed}, required={to_block}"
        )

    zero_yield_event_query = """
      query($chainId:Int!, $eventName:String!, $offset:Int!, $ownerCommission:String!) {
        ShMonadZeroYieldEvent(
          where:{
            chainId:{_eq:$chainId},
            eventName:{_eq:$eventName},
            _or:[
              {receiver:{_is_null:true}},
              {receiver:{_neq:$ownerCommission}}
            ]
          },
          limit:1000,
          offset:$offset,
          order_by:[{blockNumber:asc},{logIndex:asc}]
        ) {
          receiver
          from
        }
      }
    """
    seeds = {OWNER_COMMISSION_ACCOUNT.lower()}
    zero_yield_row_count = 0
    for event_name in ("DepositToZeroYieldTranche", "ZeroYieldBalanceConvertedToShares"):
        offset = 0
        while True:
            body = _post_json(graphql_url, {
                "query": zero_yield_event_query,
                "variables": {
                    "chainId": chain_id,
                    "eventName": event_name,
                    "offset": offset,
                    "ownerCommission": OWNER_COMMISSION_ACCOUNT.lower(),
                },
            })
            rows = body.get("data", {}).get("ShMonadZeroYieldEvent", [])
            for row in rows:
                account = row.get("receiver") if event_name == "DepositToZeroYieldTranche" else row.get("from")
                if account:
                    seeds.add(account.lower())
            zero_yield_row_count += len(rows)
            if verbose:
                print(
                    f"  [Envio {event_name}] offset={offset}: {len(rows)} rows "
                    f"(total seeds={len(seeds)})",
                    file=sys.stderr,
                )
            if len(rows) < page_size:
                break
            offset += page_size

    hmon_transfer_query = """
      query($chainId:Int!, $hmon:String!, $zero:String!, $offset:Int!) {
        HMonTransferEvent(
          where:{
            chainId:{_eq:$chainId},
            hmon:{_eq:$hmon},
            from:{_neq:$zero}
          },
          limit:1000,
          offset:$offset,
          order_by:[{blockNumber:asc},{logIndex:asc}]
        ) {
          from
          to
        }
      }
    """
    hmon_transfer_row_count = 0
    offset = 0
    while True:
        body = _post_json(graphql_url, {
            "query": hmon_transfer_query,
            "variables": {
                "chainId": chain_id,
                "hmon": hmon.lower(),
                "zero": ZERO_ADDRESS,
                "offset": offset,
            },
        })
        rows = body.get("data", {}).get("HMonTransferEvent", [])
        for row in rows:
            for account in (row.get("from"), row.get("to")):
                if account and account.lower() != ZERO_ADDRESS:
                    seeds.add(account.lower())
        hmon_transfer_row_count += len(rows)
        if verbose:
            print(
                f"  [Envio hMON Transfer] offset={offset}: {len(rows)} rows "
                f"(total seeds={len(seeds)})",
                file=sys.stderr,
            )
        if len(rows) < page_size:
            break
        offset += page_size

    return sorted(seeds), {
        "type": "envio_graphql_event_candidates",
        "graphql_url": graphql_url,
        "chain_id": chain_id,
        "indexer_start_block": int(metadata["start_block"]),
        "indexer_latest_processed_block": latest_processed,
        "zero_yield_event_rows_scanned": zero_yield_row_count,
        "hmon_transfer_rows_scanned": hmon_transfer_row_count,
        "event_rows_scanned": zero_yield_row_count + hmon_transfer_row_count,
    }


def discover_hmon_transfer_candidates(
    rpc_url, hmon, from_block, to_block, chunk_size, verbose, workers=1, rpc_batch_size=1
):
    """Include hMON transfer participants observed after the token exists.

    Final activation scans may run after some hMON transfers or fresh zero-yield
    deposits have already happened. Those accounts are discoverable from hMON
    `Transfer` logs even if they never appeared in the legacy ShMonad event set.
    """
    seeds = set()
    queries = []
    cursor = from_block
    while cursor <= to_block:
        window_end = min(cursor + chunk_size - 1, to_block)
        queries.append((cursor, window_end))
        cursor = window_end + 1

    def fetch(query_batch):
        if len(query_batch) == 1:
            query = query_batch[0]
            start, end = query
            return [(query, _fetch_logs(rpc_url, hmon, TRANSFER_TOPIC, start, end))]
        calls = []
        for start, end in query_batch:
            calls.append(("eth_getLogs", [{
                "address": hmon,
                "topics": [TRANSFER_TOPIC],
                "fromBlock": _to_hex(start),
                "toBlock": _to_hex(end),
            }]))
        return list(zip(query_batch, _rpc_batch(rpc_url, calls)))

    query_batches = [
        queries[index:index + rpc_batch_size]
        for index in range(0, len(queries), rpc_batch_size)
    ]

    if workers == 1:
        results = map(fetch, query_batches)
    else:
        executor = concurrent.futures.ThreadPoolExecutor(max_workers=workers)
        results = executor.map(fetch, query_batches)

    try:
        for batch_results in results:
            for (cursor, window_end), logs in batch_results:
                for entry in logs:
                    topics = entry.get("topics", [])
                    if len(topics) < 3:
                        continue
                    for topic in topics[1:3]:
                        account = _topic_to_address(topic)
                        if account != ZERO_ADDRESS:
                            seeds.add(account)
                if verbose and logs:
                    print(
                        f"  [hMON Transfer] {cursor}-{window_end}: +{len(logs)} logs "
                        f"(transfer seeds={len(seeds)})",
                        file=sys.stderr,
                    )
    finally:
        if workers != 1:
            executor.shutdown(wait=True)

    return sorted(seeds)


def discover_combined_candidates(
    rpc_url, shmonad, hmon, from_block, to_block, chunk_size, verbose, workers=1, rpc_batch_size=1
):
    """Scan both contracts with one ordered JSON-RPC batch per group of block windows."""
    seeds = {OWNER_COMMISSION_ACCOUNT.lower()}
    queries = []
    cursor = from_block
    while cursor <= to_block:
        window_end = min(cursor + chunk_size - 1, to_block)
        queries.append((cursor, window_end))
        cursor = window_end + 1

    def fetch(query_batch):
        calls = []
        for start, end in query_batch:
            calls.append(("eth_getLogs", [{
                "address": shmonad,
                "topics": [[DEPOSIT_TOPIC, CONVERT_TOPIC]],
                "fromBlock": _to_hex(start),
                "toBlock": _to_hex(end),
            }]))
            calls.append(("eth_getLogs", [{
                "address": hmon,
                "topics": [TRANSFER_TOPIC],
                "fromBlock": _to_hex(start),
                "toBlock": _to_hex(end),
            }]))
        results = _rpc_batch(rpc_url, calls)
        grouped_results = [
            results[index * 2] + results[index * 2 + 1]
            for index in range(len(query_batch))
        ]
        return list(zip(query_batch, grouped_results))

    query_batches = [
        queries[index:index + rpc_batch_size]
        for index in range(0, len(queries), rpc_batch_size)
    ]
    if workers == 1:
        results = map(fetch, query_batches)
    else:
        executor = concurrent.futures.ThreadPoolExecutor(max_workers=workers)
        results = executor.map(fetch, query_batches)

    try:
        for batch_results in results:
            for (cursor, window_end), logs in batch_results:
                for entry in logs:
                    topics = entry.get("topics", [])
                    if not topics:
                        continue
                    address = entry.get("address", "").lower()
                    topic = topics[0].lower()
                    if address == shmonad and topic == DEPOSIT_TOPIC and len(topics) > 2:
                        seeds.add(_topic_to_address(topics[2]))
                    elif address == shmonad and topic == CONVERT_TOPIC and len(topics) > 1:
                        seeds.add(_topic_to_address(topics[1]))
                    elif address == hmon and topic == TRANSFER_TOPIC and len(topics) > 2:
                        for address_topic in topics[1:3]:
                            account = _topic_to_address(address_topic)
                            if account != ZERO_ADDRESS:
                                seeds.add(account)
                if verbose and logs:
                    print(
                        f"  [combined discovery] {cursor}-{window_end}: +{len(logs)} logs "
                        f"(total seeds={len(seeds)})",
                        file=sys.stderr,
                    )
    finally:
        if workers != 1:
            executor.shutdown(wait=True)

    return sorted(seeds)


def verify_balances(rpc_url, shmonad, candidates, balance_block, verbose, rpc_batch_size=1):
    """For each discovered address, fetch the current zero-yield balance.

    eth_call with the `balanceOfZeroYieldTranche(address)` selector is the
    cheapest way to do this; we call it one address at a time so each result
    is auditable in isolation. The call is pinned to the same `to_block` used
    for log discovery so the manifest can reconcile exactly against onchain
    liabilities at that block. For O(10^4) candidates this is the right
    tradeoff over multicall to keep the script dependency-free.
    """
    holders = []
    for cursor in range(0, len(candidates), rpc_batch_size):
        accounts = candidates[cursor:cursor + rpc_batch_size]
        calls = []
        for account in accounts:
            padded = account[2:].rjust(64, "0")
            calls.append(("eth_call", [
                {"to": shmonad, "data": BALANCE_OF_ZY_SELECTOR + padded},
                balance_block,
            ]))
        results = _rpc_batch(rpc_url, calls) if len(calls) > 1 else [_rpc(rpc_url, *calls[0])]
        for account, result in zip(accounts, results):
            balance = int(result, 16)
            if balance > 0:
                holders.append({
                    "address": account,
                    "balance_wei": str(balance),
                    "balance_mon": _format_int(balance),
                })
        verified_count = cursor + len(accounts)
        if verbose and (verified_count % 250 == 0 or verified_count == len(candidates)):
            print(
                f"  verified {verified_count}/{len(candidates)} candidates ({len(holders)} active holders)",
                file=sys.stderr,
            )
    return holders


def _decode_uint256_word(result, index):
    encoded = result[2:] if result.startswith("0x") else result
    start = index * 64
    end = start + 64
    if len(encoded) < end:
        raise RPCError(f"ABI response too short for word {index}: {result}")
    return int(encoded[start:end], 16)


def fetch_total_zero_yield_payable(rpc_url, shmonad, balance_block):
    """Read the canonical zero-yield liability at the manifest block."""
    result = _rpc(rpc_url, "eth_call", [{"to": shmonad, "data": GLOBAL_LIABILITIES_SELECTOR}, balance_block])
    return _decode_uint256_word(result, 2)


def require_total_reconciles(total_wei, total_zero_yield_payable, balance_block):
    if total_wei == total_zero_yield_payable:
        return
    raise SystemExit(
        "holder manifest total does not match totalZeroYieldPayable at block "
        f"{balance_block}: holders={total_wei} liability={total_zero_yield_payable}"
    )


def _encode_address_word(account):
    encoded = account[2:] if account.startswith("0x") else account
    if len(encoded) != 40:
        raise ValueError(f"invalid address: {account}")
    try:
        int(encoded, 16)
    except ValueError as exc:
        raise ValueError(f"invalid address: {account}") from exc
    return encoded.lower().rjust(64, "0")


def encode_activate_batch(accounts):
    """ABI-encode activate(address[]) without external dependencies."""
    offset_word = f"{32:064x}"
    length_word = f"{len(accounts):064x}"
    address_words = "".join(_encode_address_word(account) for account in accounts)
    return ACTIVATE_BATCH_SELECTOR + offset_word + length_word + address_words


def build_activation_batches(holders, addresses_per_batch):
    """Split holders into activate(address[]) calls of operator-selected size."""
    if addresses_per_batch <= 0:
        raise ValueError("addresses_per_batch must be positive")

    batches = []
    for cursor in range(0, len(holders), addresses_per_batch):
        batch_holders = holders[cursor : cursor + addresses_per_batch]
        accounts = [holder["address"] for holder in batch_holders]
        batches.append({
            "holder_start_index": cursor + 1,
            "holder_end_index": cursor + len(batch_holders),
            "holder_count": len(batch_holders),
            "total_balance_wei": str(sum(int(holder["balance_wei"]) for holder in batch_holders)),
            "accounts": accounts,
        })

    return batches


def _safe_output_paths(batch_path, batch_count):
    base = pathlib.Path(batch_path)
    suffix = base.suffix or ".json"
    stem = base.stem if base.suffix else base.name
    plan_path = base.with_name(f"{stem}-plan.json")
    width = max(3, len(str(batch_count)))
    batch_paths = [
        base.with_name(f"{stem}-{index:0{width}d}-of-{batch_count:0{width}d}{suffix}")
        for index in range(1, batch_count + 1)
    ]
    return plan_path, batch_paths


def write_safe_batches(
    holders,
    hmon_address,
    chain_id,
    batch_path,
    addresses_per_batch,
    source_manifest=None,
):
    """Emit numbered Safe-formatted activation files plus a reconciliation plan."""
    batches = build_activation_batches(holders, addresses_per_batch)
    plan_path, batch_paths = _safe_output_paths(batch_path, len(batches))
    plan_path.parent.mkdir(parents=True, exist_ok=True)
    created_at = int(time.time() * 1000)

    for index, (batch, output_path) in enumerate(zip(batches, batch_paths), start=1):
        accounts = batch["accounts"]
        transaction = {
            "to": hmon_address,
            "value": "0",
            "data": encode_activate_batch(accounts),
            "operation": 0,
            "contractMethod": {
                "name": "activate",
                "inputs": [{"name": "accounts", "type": "address[]", "internalType": "address[]"}],
                "payable": False,
            },
            "contractInputsValues": {"accounts": "[" + ",".join(accounts) + "]"},
        }
        metadata = {
            "name": f"ShMonad v1.2 - hMON activation {index}/{len(batches)}",
            "description": f"Activates {len(accounts)} legacy hMON holders.",
            "txBuilderVersion": "1.16.5",
        }

        safe_batch = {
            "version": "1.0",
            "chainId": str(chain_id),
            "createdAt": created_at,
            "meta": metadata,
            "transactions": [transaction],
        }
        with output_path.open("w") as fh:
            json.dump(safe_batch, fh, indent=2)
        batch["batch_index"] = index
        batch["artifact"] = str(output_path)

    plan = {
        "version": "1.0",
        "created_at": created_at,
        "chain_id": chain_id,
        "hmon": hmon_address,
        "source_manifest": source_manifest,
        "holder_count": len(holders),
        "total_balance_wei": str(sum(int(holder["balance_wei"]) for holder in holders)),
        "batch_count": len(batches),
        "addresses_per_batch": addresses_per_batch,
        "batches": batches,
    }
    with plan_path.open("w") as fh:
        json.dump(plan, fh, indent=2)
    return plan_path, batch_paths, plan


def fetch_is_activated(rpc_url, hmon_address, account, block="latest"):
    data = IS_ACTIVATED_SELECTOR + _encode_address_word(account)
    result = _rpc(rpc_url, "eth_call", [{"to": hmon_address, "data": data}, block])
    return int(result, 16) != 0


def _default_reconciliation_path(plan_path, batch_index=None):
    path = pathlib.Path(plan_path)
    stem = path.stem[:-5] if path.stem.endswith("-plan") else path.stem
    batch_suffix = f"-batch-{batch_index:03d}" if batch_index is not None else ""
    return path.with_name(f"{stem}{batch_suffix}-reconciliation.json")


def reconcile_activation_plan(rpc_url, plan_path, output_path=None, verbose=True, batch_index=None):
    """Check isActivated(account) and report completion for each generated batch."""
    plan_path = pathlib.Path(plan_path)
    with plan_path.open() as fh:
        plan = json.load(fh)

    hmon_address = plan["hmon"]
    block = _rpc(rpc_url, "eth_blockNumber", [])
    batches_to_check = plan["batches"]
    if batch_index is not None:
        batches_to_check = [batch for batch in plan["batches"] if batch["batch_index"] == batch_index]
        if not batches_to_check:
            raise SystemExit(f"activation plan has no batch {batch_index}")

    reconciled_batches = []
    total_activated = 0
    total_pending = 0

    for batch in batches_to_check:
        pending_accounts = []
        for account in batch["accounts"]:
            if fetch_is_activated(rpc_url, hmon_address, account, block):
                total_activated += 1
            else:
                total_pending += 1
                pending_accounts.append(account)

        activated_count = batch["holder_count"] - len(pending_accounts)
        reconciled = {
            "batch_index": batch["batch_index"],
            "artifact": batch["artifact"],
            "holder_count": batch["holder_count"],
            "activated_count": activated_count,
            "pending_count": len(pending_accounts),
            "complete": len(pending_accounts) == 0,
            "pending_accounts": pending_accounts,
        }
        reconciled_batches.append(reconciled)
        if verbose:
            status = "complete" if reconciled["complete"] else "pending"
            print(
                f"  batch {batch['batch_index']}/{plan['batch_count']}: {status} "
                f"({activated_count}/{batch['holder_count']} activated)",
                file=sys.stderr,
            )

    reconciliation = {
        "version": "1.0",
        "source_plan": str(plan_path),
        "hmon": hmon_address,
        "checked_at_block": int(block, 16),
        "scope": "all" if batch_index is None else f"batch-{batch_index}",
        "planned_holder_count": plan["holder_count"],
        "holder_count": sum(batch["holder_count"] for batch in batches_to_check),
        "activated_count": total_activated,
        "pending_count": total_pending,
        "complete": total_pending == 0,
        "batches": reconciled_batches,
    }
    output_path = (
        pathlib.Path(output_path)
        if output_path
        else _default_reconciliation_path(plan_path, batch_index)
    )
    output_path.parent.mkdir(parents=True, exist_ok=True)
    with output_path.open("w") as fh:
        json.dump(reconciliation, fh, indent=2)
    return output_path, reconciliation


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--rpc-url", default=os.environ.get("MONAD_RPC_URL"),
                        help="JSON-RPC endpoint (or set MONAD_RPC_URL). Archive node required for full history.")
    parser.add_argument("--network", choices=["mainnet", "testnet"], default="mainnet",
                        help="ShMonad deployment to scan when --shmonad is not provided.")
    parser.add_argument("--shmonad", help="Override ShMonad proxy address.")
    parser.add_argument("--from-block", type=int,
                        help="First block to scan. Use the ShMonad proxy deployment block for full coverage.")
    parser.add_argument("--to-block", type=int,
                        help="Last block to scan. Defaults to the latest block on the RPC.")
    parser.add_argument("--chunk-size", type=int, default=100,
                        help="Block window per eth_getLogs call. Default 100 fits public RPC limits.")
    parser.add_argument("--workers", type=int, default=1,
                        help="Concurrent eth_getLogs requests. Default 1 preserves serial scanning.")
    parser.add_argument("--rpc-batch-size", type=int, default=1,
                        help="Block windows per JSON-RPC HTTP batch. Default 1 preserves serial window scans.")
    parser.add_argument("--candidate-graphql-url",
                        help=("Use a caught-up event-only Envio GraphQL endpoint for historical candidate discovery; "
                              "fixed-block balances and liability reconciliation still use --rpc-url."))
    parser.add_argument("--out", default="legacy_hmon_holders.json",
                        help="Output JSON manifest of holders with non-zero balances.")
    parser.add_argument("--safe-batch",
                        help=("Output prefix for numbered Safe-formatted activate(address[]) JSON files and a plan "
                              "file; any funded address may submit the calls."))
    parser.add_argument("--hmon", help="HolisticMON proxy address. Required when emitting --safe-batch.")
    parser.add_argument("--chain-id", type=int, help="Chain id for Safe batch metadata. Defaults from RPC.")
    parser.add_argument("--activation-batch-size", type=int, default=DEFAULT_ACTIVATION_BATCH_SIZE,
                        help="Addresses per activate(address[]) array; the final array may have fewer. Default: 250.")
    parser.add_argument("--reconcile-plan",
                        help="Skip discovery and check isActivated(account) for every batch in this plan JSON.")
    parser.add_argument("--reconcile-batch", type=int,
                        help="With --reconcile-plan, check only this one-based batch index.")
    parser.add_argument("--reconciliation-out",
                        help="Reconciliation JSON path. Defaults next to --reconcile-plan.")
    parser.add_argument("--quiet", action="store_true", help="Suppress progress output.")
    args = parser.parse_args()

    if not args.rpc_url:
        parser.error("--rpc-url or MONAD_RPC_URL is required")
    verbose = not args.quiet

    if args.reconcile_plan:
        output_path, reconciliation = reconcile_activation_plan(
            args.rpc_url,
            args.reconcile_plan,
            args.reconciliation_out,
            verbose,
            args.reconcile_batch,
        )
        if verbose:
            print(
                f"Wrote {output_path}: {reconciliation['activated_count']}/{reconciliation['holder_count']} "
                "holders activated",
                file=sys.stderr,
            )
        if not reconciliation["complete"]:
            raise SystemExit(2)
        return

    if args.reconcile_batch is not None:
        parser.error("--reconcile-batch requires --reconcile-plan")
    if args.from_block is None:
        parser.error("--from-block is required unless --reconcile-plan is used")
    if args.safe_batch and not args.hmon:
        parser.error("--hmon is required when --safe-batch is set")
    if args.candidate_graphql_url and not args.hmon:
        parser.error("--hmon is required when --candidate-graphql-url is set")
    if args.activation_batch_size <= 0:
        parser.error("--activation-batch-size must be positive")
    if args.workers <= 0:
        parser.error("--workers must be positive")
    if args.rpc_batch_size <= 0:
        parser.error("--rpc-batch-size must be positive")

    shmonad = _resolve_network(args).lower()

    if args.to_block is None:
        latest = int(_rpc(args.rpc_url, "eth_blockNumber", []), 16)
        args.to_block = latest

    chain_id = args.chain_id
    if (args.safe_batch or args.candidate_graphql_url) and chain_id is None:
        chain_id = int(_rpc(args.rpc_url, "eth_chainId", []), 16)

    if verbose:
        print(f"Scanning ShMonad {shmonad} for legacy zero-yield holders", file=sys.stderr)
        print(f"  blocks {args.from_block}..{args.to_block} (chunk={args.chunk_size})", file=sys.stderr)

    candidate_source = {
        "type": "archive_rpc_logs",
        "from_block": args.from_block,
        "to_block": args.to_block,
    }
    if args.candidate_graphql_url:
        candidates, candidate_source = discover_candidates_from_envio(
            args.candidate_graphql_url,
            chain_id,
            args.hmon.lower(),
            args.to_block,
            verbose,
        )
    elif args.hmon:
        candidates = discover_combined_candidates(
            args.rpc_url,
            shmonad,
            args.hmon.lower(),
            args.from_block,
            args.to_block,
            args.chunk_size,
            verbose,
            args.workers,
            args.rpc_batch_size,
        )
    else:
        candidates = discover_candidates(
            args.rpc_url,
            shmonad,
            args.from_block,
            args.to_block,
            args.chunk_size,
            verbose,
            args.workers,
            args.rpc_batch_size,
        )
    if verbose:
        print(f"Found {len(candidates)} unique candidate addresses; verifying balances...", file=sys.stderr)

    balance_block = _to_hex(args.to_block)
    holders = verify_balances(
        args.rpc_url,
        shmonad,
        candidates,
        balance_block,
        verbose,
        args.rpc_batch_size,
    )
    holders.sort(key=lambda h: int(h["balance_wei"]), reverse=True)

    total_wei = sum(int(h["balance_wei"]) for h in holders)
    total_zero_yield_payable = fetch_total_zero_yield_payable(args.rpc_url, shmonad, balance_block)
    require_total_reconciles(total_wei, total_zero_yield_payable, args.to_block)
    manifest = {
        "shmonad": shmonad,
        "from_block": args.from_block,
        "to_block": args.to_block,
        "balance_block": args.to_block,
        "candidate_source": candidate_source,
        "candidates_scanned": len(candidates),
        "holder_count": len(holders),
        "total_balance_wei": str(total_wei),
        "total_balance_mon": _format_int(total_wei),
        "total_zero_yield_payable_wei": str(total_zero_yield_payable),
        "reconciles_total_zero_yield_payable": True,
        "holders": holders,
    }
    with open(args.out, "w") as fh:
        json.dump(manifest, fh, indent=2)

    if verbose:
        print(f"Wrote {args.out}: {len(holders)} holders, total {manifest['total_balance_mon']} MON", file=sys.stderr)

    if args.safe_batch:
        plan_path, batch_paths, activation_plan = write_safe_batches(
            holders,
            args.hmon,
            chain_id,
            args.safe_batch,
            args.activation_batch_size,
            args.out,
        )
        if verbose:
            print(
                f"Wrote activation plan {plan_path}: {activation_plan['batch_count']} Safe-formatted permissionless files, "
                f"{len(holders)} holders",
                file=sys.stderr,
            )
            for batch_path in batch_paths:
                print(f"  {batch_path}", file=sys.stderr)


if __name__ == "__main__":
    main()
