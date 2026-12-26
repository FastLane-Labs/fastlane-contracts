#!/usr/bin/env python3
"""Refresh a ShMonad v1.2 validator manifest from a pinned pre-upgrade snapshot."""

import argparse
import copy
import datetime
import json
import pathlib


def refresh_manifest(manifest, snapshot):
    refreshed = copy.deepcopy(manifest)
    network = snapshot["network"]
    governance = snapshot["governance"]
    snapshot_entries = {
        int(entry["validator_id"]): entry
        for entry in snapshot["validators"]["entries"]
    }
    manifest_ids = [int(entry["validator_id"]) for entry in refreshed["validators"]]
    if manifest_ids != snapshot["validators"]["active_ids_in_crank_order"]:
        raise ValueError("validator manifest order does not match the pinned snapshot")

    refreshed["network"].update({
        "name": network["name"],
        "chain_id": network["chain_id"],
        "snapshot_block": network["block_number"],
        "snapshot_block_hash": network["block_hash"],
        "snapshot_time_utc": datetime.datetime.fromtimestamp(
            network["timestamp"], datetime.timezone.utc
        ).isoformat().replace("+00:00", "Z"),
    })
    refreshed["governance"].update({
        "shmonad_owner": governance["shmonad_owner"],
        "safe_threshold": governance["safe_threshold"],
        "safe_owners": governance["safe_owners"],
        "safe_nonce_at_snapshot": governance["safe_nonce"],
    })

    for validator in refreshed["validators"]:
        validator_id = int(validator["validator_id"])
        source = snapshot_entries[validator_id]
        legacy_source = source["legacy_coinbase"]
        previous_code_hash = validator.get("legacy_coinbase", {}).get("code_hash")
        validator["live_auth_address"] = source["live_auth_address"]
        validator["staking"] = copy.deepcopy(source["staking"])
        validator["legacy_coinbase"] = {
            "address": legacy_source["address"],
            "balance_wei": legacy_source["native_balance_wei"],
            "funded": legacy_source["funded"],
            "code_hash": previous_code_hash,
            "cached_auth_address": legacy_source["cached_auth_address"],
            "cached_auth_matches_live": legacy_source["cached_auth_matches_live"],
            "validator_id": str(legacy_source["validator_id"]),
            "shmonad": legacy_source["shmonad"],
            "mapping_verified": legacy_source["mapping_verified"],
            "priority_commission_rate": legacy_source["priority_commission_rate"],
            "mev_commission_rate": legacy_source["mev_commission_rate"],
            "commission_recipient": legacy_source["commission_recipient"],
        }

    validators = refreshed["validators"]
    nonzero_config = [
        int(entry["validator_id"])
        for entry in validators
        if int(entry["legacy_coinbase"]["priority_commission_rate"]) > 0
        or int(entry["legacy_coinbase"]["mev_commission_rate"]) > 0
    ]
    custom_recipient = [
        int(entry["validator_id"])
        for entry in validators
        if entry["legacy_coinbase"]["commission_recipient"].lower()
        != entry["live_auth_address"].lower()
    ]
    refreshed["summary"] = {
        "active_validator_count": len(validators),
        "minimum_rehearsal_validator_count": refreshed["summary"].get(
            "minimum_rehearsal_validator_count", 5
        ),
        "mapping_verified_count": sum(
            bool(entry["legacy_coinbase"]["mapping_verified"]) for entry in validators
        ),
        "funded_legacy_coinbase_count": sum(
            bool(entry["legacy_coinbase"]["funded"]) for entry in validators
        ),
        "cached_auth_matches_live_count": sum(
            bool(entry["legacy_coinbase"]["cached_auth_matches_live"]) for entry in validators
        ),
        "runtime_target_verified_count": sum(
            bool(entry.get("runtime_target_verified")) for entry in validators
        ),
        "runtime_targets_complete": all(
            bool(entry.get("runtime_target_verified")) and entry.get("runtime_coinbase_target")
            for entry in validators
        ),
        "migration_auth_restoration_required_count": sum(
            bool(entry.get("migration_auth_restoration_required")) for entry in validators
        ),
        "migration_auth_signer_ready_count": sum(
            bool(entry.get("migration_auth_restoration_required"))
            and bool(entry.get("migration_auth_signer_ready"))
            for entry in validators
        ),
        "fork_predicted_isolated_seed_eligible_count": sum(
            entry.get("isolated_seed_eligible") is True for entry in validators
        ),
        "fork_predicted_isolated_seed_ineligible_validator_ids": [
            int(entry["validator_id"])
            for entry in validators
            if entry.get("isolated_seed_eligible") is False
        ],
        "validators_with_nonzero_or_custom_commission_config": nonzero_config,
        "validators_with_custom_commission_recipient": custom_recipient,
    }
    return refreshed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", required=True)
    parser.add_argument("--snapshot", required=True)
    parser.add_argument("--out", help="Defaults to overwriting --manifest")
    args = parser.parse_args()

    manifest_path = pathlib.Path(args.manifest)
    snapshot_path = pathlib.Path(args.snapshot)
    with manifest_path.open() as fh:
        manifest = json.load(fh)
    with snapshot_path.open() as fh:
        snapshot = json.load(fh)
    refreshed = refresh_manifest(manifest, snapshot)
    output_path = pathlib.Path(args.out) if args.out else manifest_path
    output_path.parent.mkdir(parents=True, exist_ok=True)
    with output_path.open("w") as fh:
        json.dump(refreshed, fh, indent=2)
        fh.write("\n")
    print(
        f"wrote {output_path}: block {refreshed['network']['snapshot_block']}, "
        f"{refreshed['summary']['funded_legacy_coinbase_count']} funded coinbases"
    )


if __name__ == "__main__":
    main()
