#!/usr/bin/env python3
"""Generate ShMonad v1.2 Safe Transaction Builder batches.

This fills the operational tooling gap called out by the v1.2 runbook. It is
offline by design: operators review the generated calldata and then simulate
the files against the intended chain before signing them.

Supported workflows:

* ``migrate``: ``updateCoinbaseForExistingValidator(uint64)`` in bounded batches.
* ``residual``: ``processCoinbaseByAuth(address)`` for legacy coinbase addresses.
* ``reopen-seed``: reopen ShMonad once, then seed isolated positions in batches.
* ``seed``: seed isolated positions while ShMonad is already open (the testnet rehearsal path).

The seed workflows are optional Safe packaging. Only ``setClosedStatus(false)``
requires the ShMonad owner; ``depositIsolated`` is permissionless and its decoded
calls may instead be submitted by any funded address with the Safe as receiver.

Migration output is strict by default and requires every selected validator's
``runtime_target_verified`` flag to be true. ``--allow-unverified-runtime-targets``
exists only for producing visibly marked draft artifacts before operator review.
"""

import argparse
import json
import pathlib
import time


UPDATE_COINBASE_SELECTOR = "0x0c017712"
PROCESS_COINBASE_ADDRESS_SELECTOR = "0x41638da9"
SET_CLOSED_STATUS_SELECTOR = "0xc2006eaa"
DEPOSIT_ISOLATED_SELECTOR = "0xa69749eb"

DEFAULT_CHAIN_ID = 10143
DEFAULT_SEED_WEI = 10**18
TX_BUILDER_VERSION = "1.16.5"


def _validate_address(value, label="address"):
    if not isinstance(value, str) or not value.startswith("0x") or len(value) != 42:
        raise ValueError(f"invalid {label}: {value!r}")
    try:
        int(value[2:], 16)
    except ValueError as exc:
        raise ValueError(f"invalid {label}: {value!r}") from exc
    if int(value[2:], 16) == 0:
        raise ValueError(f"{label} cannot be zero")
    return value


def _encode_uint(value, bits=256):
    value = int(value)
    if value < 0 or value >= 2**bits:
        raise ValueError(f"value {value} does not fit uint{bits}")
    return f"{value:064x}"


def _encode_address(value):
    return _validate_address(value)[2:].lower().rjust(64, "0")


def encode_update_coinbase(validator_id):
    return UPDATE_COINBASE_SELECTOR + _encode_uint(validator_id, 64)


def encode_process_legacy_coinbase(coinbase):
    return PROCESS_COINBASE_ADDRESS_SELECTOR + _encode_address(coinbase)


def encode_set_closed_status(is_closed):
    return SET_CLOSED_STATUS_SELECTOR + _encode_uint(1 if is_closed else 0, 8)


def encode_deposit_isolated(validator_id, assets, receiver):
    return (
        DEPOSIT_ISOLATED_SELECTOR
        + _encode_uint(validator_id, 64)
        + _encode_uint(assets)
        + _encode_address(receiver)
    )


def _transaction(to, value, data, name, inputs, input_values, payable=False):
    return {
        "to": _validate_address(to, "transaction target"),
        "value": str(value),
        "data": data,
        "operation": 0,
        "contractMethod": {
            "name": name,
            "inputs": inputs,
            "payable": payable,
        },
        "contractInputsValues": {key: str(value) for key, value in input_values.items()},
    }


def _safe_file(chain_id, name, description, transactions, created_at=None):
    if int(chain_id) <= 0:
        raise ValueError("chain id must be positive")
    if not transactions:
        raise ValueError("Safe batch cannot be empty")
    return {
        "version": "1.0",
        "chainId": str(chain_id),
        "createdAt": int(created_at if created_at is not None else time.time() * 1000),
        "meta": {
            "name": name,
            "description": description,
            "txBuilderVersion": TX_BUILDER_VERSION,
        },
        "transactions": transactions,
    }


def _load_manifest(path):
    with pathlib.Path(path).open() as fh:
        manifest = json.load(fh)
    validators = manifest.get("validators")
    if not isinstance(validators, list) or not validators:
        raise ValueError("validator manifest has no validators")
    seen = set()
    for validator in validators:
        validator_id = int(validator["validator_id"])
        if validator_id <= 0 or validator_id >= 2**64:
            raise ValueError(f"invalid validator id: {validator_id}")
        if validator_id in seen:
            raise ValueError(f"duplicate validator id: {validator_id}")
        seen.add(validator_id)
    return manifest, validators


def _chunks(items, size):
    if size <= 0:
        raise ValueError("batch size must be positive")
    return [items[index:index + size] for index in range(0, len(items), size)]


def _numbered_paths(prefix, count):
    prefix = pathlib.Path(prefix)
    suffix = prefix.suffix or ".json"
    stem = prefix.stem if prefix.suffix else prefix.name
    width = max(3, len(str(count)))
    plan_path = prefix.with_name(f"{stem}-plan.json")
    batch_paths = [
        prefix.with_name(f"{stem}-{index:0{width}d}-of-{count:0{width}d}{suffix}")
        for index in range(1, count + 1)
    ]
    return plan_path, batch_paths


def _write_json(path, payload):
    path = pathlib.Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w") as fh:
        json.dump(payload, fh, indent=2)
        fh.write("\n")
    return path


def generate_migration_batches(
    manifest_path,
    shmonad,
    chain_id,
    output_prefix,
    batch_size=3,
    allow_unverified_runtime_targets=False,
    created_at=None,
    selected_validator_ids=None,
):
    shmonad = _validate_address(shmonad, "ShMonad")
    manifest, all_validators = _load_manifest(manifest_path)
    selected_ids = None
    if selected_validator_ids:
        selected_ids = {int(value) for value in selected_validator_ids}
        available_ids = {int(item["validator_id"]) for item in all_validators}
        unknown_ids = sorted(selected_ids - available_ids)
        if unknown_ids:
            joined = ", ".join(str(value) for value in unknown_ids)
            raise ValueError(f"selected validators are not present in the manifest: {joined}")
        validators = [
            item for item in all_validators
            if int(item["validator_id"]) in selected_ids
        ]
    else:
        validators = all_validators
    unverified = [
        int(item["validator_id"])
        for item in validators
        if not item.get("runtime_target_verified") or not item.get("runtime_coinbase_target")
    ]
    auth_unready = [
        int(item["validator_id"])
        for item in validators
        if item.get("migration_auth_restoration_required")
        and not item.get("migration_auth_signer_ready")
    ]
    if not allow_unverified_runtime_targets:
        if unverified:
            joined = ", ".join(str(value) for value in unverified)
            raise ValueError(f"runtime coinbase targets are unverified for validators: {joined}")
        if auth_unready:
            joined = ", ".join(str(value) for value in auth_unready)
            raise ValueError(f"migration auth restoration signers are not ready for validators: {joined}")

    batches = _chunks(validators, batch_size)
    plan_path, batch_paths = _numbered_paths(output_prefix, len(batches))
    plan_batches = []
    draft = bool(unverified or auth_unready)

    for batch_index, (batch, batch_path) in enumerate(zip(batches, batch_paths), start=1):
        transactions = []
        entries = []
        for validator in batch:
            validator_id = int(validator["validator_id"])
            transactions.append(_transaction(
                shmonad,
                0,
                encode_update_coinbase(validator_id),
                "updateCoinbaseForExistingValidator",
                [{"name": "validatorId", "type": "uint64", "internalType": "uint64"}],
                {"validatorId": validator_id},
            ))
            entries.append({
                "validator_id": validator_id,
                "legacy_coinbase": validator.get("legacy_coinbase", {}).get("address"),
                "runtime_coinbase_target": validator.get("runtime_coinbase_target"),
                "runtime_target_verified": bool(validator.get("runtime_target_verified")),
                "migration_auth_restoration_required": bool(
                    validator.get("migration_auth_restoration_required")
                ),
                "migration_auth_signer_ready": bool(validator.get("migration_auth_signer_ready")),
            })

        marker = "DRAFT - " if draft else ""
        payload = _safe_file(
            chain_id,
            f"{marker}ShMonad v1.2 coinbase migration {batch_index}/{len(batches)}",
            f"{marker}Migrates {len(batch)} validator coinbases; execute only while the crank cursor is idle.",
            transactions,
            created_at,
        )
        _write_json(batch_path, payload)
        plan_batches.append({
            "batch_index": batch_index,
            "artifact": str(batch_path),
            "validator_count": len(batch),
            "validators": entries,
        })

    plan = {
        "version": "1.0",
        "workflow": "coinbase-migration",
        "chain_id": int(chain_id),
        "shmonad": shmonad,
        "safe": manifest.get("governance", {}).get("shmonad_owner"),
        "source_manifest": str(manifest_path),
        "draft": draft,
        "operator_review_required": draft,
        "unverified_runtime_target_validator_ids": unverified,
        "unready_migration_auth_validator_ids": auth_unready,
        "batch_count": len(batches),
        "validator_count": len(validators),
        "selected_validator_ids": [int(item["validator_id"]) for item in validators],
        "excluded_validator_ids": [
            int(item["validator_id"])
            for item in all_validators
            if item not in validators
        ],
        "batches": plan_batches,
    }
    _write_json(plan_path, plan)
    return plan_path, batch_paths, plan


def generate_residual_batch(
    coinbases, shmonad, chain_id, output_path, created_at=None, draft=False
):
    shmonad = _validate_address(shmonad, "ShMonad")
    normalized = []
    seen = set()
    for coinbase in coinbases:
        coinbase = _validate_address(coinbase, "legacy coinbase")
        if coinbase.lower() in seen:
            continue
        seen.add(coinbase.lower())
        normalized.append(coinbase)
    if not normalized:
        raise ValueError("at least one legacy coinbase is required")

    transactions = [
        _transaction(
            shmonad,
            0,
            encode_process_legacy_coinbase(coinbase),
            "processCoinbaseByAuth",
            [{"name": "coinbase", "type": "address", "internalType": "address"}],
            {"coinbase": coinbase},
        )
        for coinbase in normalized
    ]
    payload = _safe_file(
        chain_id,
        f"{'DRAFT - ' if draft else ''}ShMonad v1.2 legacy coinbase residual settlement",
        (
            f"{'DRAFT - refresh balances after migration. ' if draft else ''}"
            f"Processes {len(normalized)} reviewed legacy coinbase addresses."
        ),
        transactions,
        created_at,
    )
    return _write_json(output_path, payload), payload


def generate_reopen_seed_batches(
    manifest_path,
    shmonad,
    safe,
    chain_id,
    output_prefix,
    seed_assets=DEFAULT_SEED_WEI,
    validators_per_batch=5,
    created_at=None,
    include_reopen=True,
):
    shmonad = _validate_address(shmonad, "ShMonad")
    safe = _validate_address(safe, "Safe")
    seed_assets = int(seed_assets)
    if seed_assets < DEFAULT_SEED_WEI:
        raise ValueError("isolated seed must be at least 1 MON per validator")
    manifest, all_validators = _load_manifest(manifest_path)
    unknown_eligibility = [
        int(item["validator_id"])
        for item in all_validators
        if "isolated_seed_eligible" not in item
    ]
    if unknown_eligibility:
        joined = ", ".join(str(value) for value in unknown_eligibility)
        raise ValueError(
            "isolated seed eligibility must be explicitly refreshed for validators: " + joined
        )
    validators = [item for item in all_validators if item["isolated_seed_eligible"] is True]
    excluded_validator_ids = [
        int(item["validator_id"])
        for item in all_validators
        if item["isolated_seed_eligible"] is not True
    ]
    minimum_count = int(manifest.get("summary", {}).get("minimum_rehearsal_validator_count", 1))
    if len(validators) < minimum_count:
        raise ValueError(
            f"only {len(validators)} validators are eligible for isolated seeding; "
            f"minimum is {minimum_count}"
        )
    batches = _chunks(validators, validators_per_batch)
    plan_path, batch_paths = _numbered_paths(output_prefix, len(batches))
    plan_batches = []

    for batch_index, (batch, batch_path) in enumerate(zip(batches, batch_paths), start=1):
        transactions = []
        if batch_index == 1 and include_reopen:
            transactions.append(_transaction(
                shmonad,
                0,
                encode_set_closed_status(False),
                "setClosedStatus",
                [{"name": "isClosed", "type": "bool", "internalType": "bool"}],
                {"isClosed": "false"},
            ))
        validator_ids = []
        for validator in batch:
            validator_id = int(validator["validator_id"])
            validator_ids.append(validator_id)
            transactions.append(_transaction(
                shmonad,
                seed_assets,
                encode_deposit_isolated(validator_id, seed_assets, safe),
                "depositIsolated",
                [
                    {"name": "validatorId", "type": "uint64", "internalType": "uint64"},
                    {"name": "assets", "type": "uint256", "internalType": "uint256"},
                    {"name": "receiver", "type": "address", "internalType": "address"},
                ],
                {"validatorId": validator_id, "assets": seed_assets, "receiver": safe},
                payable=True,
            ))

        if include_reopen:
            name = f"ShMonad v1.2 reopen and isolated seeds {batch_index}/{len(batches)}"
            description = (
                "Reopens ShMonad and seeds the first validator batch."
                if batch_index == 1
                else "Seeds the next validator batch after ShMonad is open."
            )
        else:
            name = f"ShMonad v1.2 isolated seeds (already open) {batch_index}/{len(batches)}"
            description = "Seeds validators while ShMonad remains open; contains no close/reopen operation."

        payload = _safe_file(chain_id, name, description, transactions, created_at)
        _write_json(batch_path, payload)
        plan_batches.append({
            "batch_index": batch_index,
            "artifact": str(batch_path),
            "includes_reopen": bool(include_reopen and batch_index == 1),
            "validator_ids": validator_ids,
            "seed_value_wei": str(seed_assets * len(validator_ids)),
        })

    plan = {
        "version": "1.0",
        "workflow": "reopen-isolated-seed" if include_reopen else "isolated-seed-already-open",
        "chain_id": int(chain_id),
        "shmonad": shmonad,
        "safe": safe,
        "source_manifest": str(manifest_path),
        "seed_assets_per_validator_wei": str(seed_assets),
        "validator_count": len(validators),
        "excluded_validator_ids": excluded_validator_ids,
        "eligibility_revalidation_required": True,
        "eligibility_revalidation_timing": (
            "After the three-epoch observation window and immediately before transaction signing/execution"
        ),
        "total_seed_value_wei": str(seed_assets * len(validators)),
        "requires_shmonad_open": True,
        "seed_deposit_requires_safe": False,
        "safe_is_vshare_receiver": True,
        "includes_reopen": bool(include_reopen),
        "batch_count": len(batches),
        "batches": plan_batches,
    }
    _write_json(plan_path, plan)
    return plan_path, batch_paths, plan


def _add_common(parser):
    parser.add_argument("--shmonad", required=True, help="ShMonad proxy address")
    parser.add_argument("--chain-id", type=int, default=DEFAULT_CHAIN_ID)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="workflow", required=True)

    migrate = subparsers.add_parser("migrate", help="Generate validator coinbase migration batches")
    _add_common(migrate)
    migrate.add_argument("--manifest", required=True)
    migrate.add_argument("--out-prefix", required=True)
    migrate.add_argument("--batch-size", type=int, default=3)
    migrate.add_argument("--allow-unverified-runtime-targets", action="store_true")
    migrate.add_argument(
        "--validator-id",
        action="append",
        type=int,
        help="Repeat to generate a staged subset while preserving manifest order",
    )

    residual = subparsers.add_parser("residual", help="Generate legacy residual settlement batch")
    _add_common(residual)
    residual.add_argument("--coinbase", action="append", required=True)
    residual.add_argument("--out", required=True)
    residual.add_argument("--draft", action="store_true")

    def add_seed_args(seed_parser):
        _add_common(seed_parser)
        seed_parser.add_argument("--manifest", required=True)
        seed_parser.add_argument("--safe", required=True)
        seed_parser.add_argument("--out-prefix", required=True)
        seed_parser.add_argument("--seed-assets", type=int, default=DEFAULT_SEED_WEI)
        seed_parser.add_argument("--validators-per-batch", type=int, default=5)

    reopen_seed = subparsers.add_parser("reopen-seed", help="Generate reopen and isolated seed batches")
    add_seed_args(reopen_seed)
    open_seed = subparsers.add_parser("seed", help="Generate seed-only batches for an already-open ShMonad")
    add_seed_args(open_seed)

    args = parser.parse_args()
    if args.workflow == "migrate":
        plan_path, batch_paths, plan = generate_migration_batches(
            args.manifest,
            args.shmonad,
            args.chain_id,
            args.out_prefix,
            args.batch_size,
            args.allow_unverified_runtime_targets,
            selected_validator_ids=args.validator_id,
        )
        print(f"wrote {plan_path}: {plan['validator_count']} validators in {plan['batch_count']} batches")
        for path in batch_paths:
            print(path)
    elif args.workflow == "residual":
        output_path, payload = generate_residual_batch(
            args.coinbase, args.shmonad, args.chain_id, args.out, draft=args.draft
        )
        print(f"wrote {output_path}: {len(payload['transactions'])} residual calls")
    else:
        plan_path, batch_paths, plan = generate_reopen_seed_batches(
            args.manifest,
            args.shmonad,
            args.safe,
            args.chain_id,
            args.out_prefix,
            args.seed_assets,
            args.validators_per_batch,
            include_reopen=args.workflow == "reopen-seed",
        )
        print(f"wrote {plan_path}: {plan['validator_count']} seeds in {plan['batch_count']} batches")
        for path in batch_paths:
            print(path)


if __name__ == "__main__":
    main()
