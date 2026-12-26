#!/usr/bin/env python3
"""Generate operator-auth restoration calldata for v1.2 coinbase migrations.

The v1.2 coinbase initializer deliberately falls back to the live staking
commission and auth address when any legacy configuration getter is missing.
This tool compares a fork/live migration preview with the pinned legacy
manifest and emits the direct transactions required to restore any differing
settings. These calls are *not* Safe calls: each must be sent by the validator's
live staking auth address.
"""

import argparse
import json
import pathlib


SCALE = 10**18
UPDATE_PRIORITY_SELECTOR = "0x33c2c2c1"
UPDATE_MEV_SELECTOR = "0xcaefb7df"
UPDATE_DONATION_SELECTOR = "0x1056c7fe"
UPDATE_RECIPIENT_SELECTOR = "0x3f3b061a"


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


def _uint(value):
    value = int(value)
    if value < 0 or value >= 2**256:
        raise ValueError(f"invalid uint256 value: {value}")
    return f"{value:064x}"


def _address(value):
    return _validate_address(value)[2:].lower().rjust(64, "0")


def _action(sender, target, method, argument, selector, argument_type):
    encoded = _uint(argument) if argument_type == "uint256" else _address(argument)
    return {
        "from": _validate_address(sender, "live auth sender"),
        "to": _validate_address(target, "new coinbase"),
        "value": "0",
        "data": selector + encoded,
        "method": method,
        "argument_type": argument_type,
        "argument": str(argument),
        "authorization": "live staking auth address only",
    }


def generate_restoration_plan(manifest, migration_preview, chain_id=10143):
    validators = manifest.get("validators", [])
    previews = {
        int(entry["validator_id"]): entry
        for entry in migration_preview.get("validators", [])
    }
    if not validators:
        raise ValueError("validator manifest has no validators")

    entries = []
    total_actions = 0
    validators_requiring_actions = []
    for validator in validators:
        validator_id = int(validator["validator_id"])
        if validator_id not in previews:
            raise ValueError(f"migration preview is missing validator {validator_id}")
        preview = previews[validator_id]
        legacy = validator["legacy_coinbase"]
        observed = preview["post_migration_config"]
        auth = _validate_address(validator["live_auth_address"], "live auth address")
        target = _validate_address(preview["new_coinbase"], "new coinbase")

        expected = {
            "priority_commission_rate": str(legacy["priority_commission_rate"]),
            "mev_commission_rate": str(legacy["mev_commission_rate"]),
            # Deployed testnet legacy coinbases do not expose a donation getter.
            # They predate the donation setting, so the operational target is zero.
            "donation_rate": str(legacy.get("donation_rate", "0")),
            "commission_recipient": _validate_address(
                legacy["commission_recipient"], "legacy commission recipient"
            ),
        }
        normalized_observed = {
            "priority_commission_rate": str(observed["priority_commission_rate"]),
            "mev_commission_rate": str(observed["mev_commission_rate"]),
            "donation_rate": str(observed["donation_rate"]),
            "commission_recipient": _validate_address(
                observed["commission_recipient"], "observed commission recipient"
            ),
        }
        expected_priority = int(expected["priority_commission_rate"])
        expected_mev = int(expected["mev_commission_rate"])
        expected_donation = int(expected["donation_rate"])
        if expected_priority > SCALE or expected_mev > SCALE:
            raise ValueError(f"validator {validator_id} has an invalid commission rate")
        if expected_priority + expected_donation > SCALE:
            raise ValueError(f"validator {validator_id} has an invalid priority/donation sum")

        actions = []
        observed_donation = int(normalized_observed["donation_rate"])
        # Lower donation first if necessary so a priority-rate restoration cannot
        # be blocked by the combined-rate invariant.
        if observed_donation != 0 and observed_donation != expected_donation:
            actions.append(_action(
                auth, target, "updateShMonadDonationRate", 0,
                UPDATE_DONATION_SELECTOR, "uint256"
            ))
            observed_donation = 0
        if int(normalized_observed["priority_commission_rate"]) != expected_priority:
            actions.append(_action(
                auth, target, "updatePriorityCommissionRate", expected_priority,
                UPDATE_PRIORITY_SELECTOR, "uint256"
            ))
        if observed_donation != expected_donation:
            actions.append(_action(
                auth, target, "updateShMonadDonationRate", expected_donation,
                UPDATE_DONATION_SELECTOR, "uint256"
            ))
        if int(normalized_observed["mev_commission_rate"]) != expected_mev:
            actions.append(_action(
                auth, target, "updateMEVCommissionRate", expected_mev,
                UPDATE_MEV_SELECTOR, "uint256"
            ))
        if normalized_observed["commission_recipient"].lower() != expected["commission_recipient"].lower():
            actions.append(_action(
                auth, target, "updateCommissionRecipient", expected["commission_recipient"],
                UPDATE_RECIPIENT_SELECTOR, "address"
            ))

        if actions:
            validators_requiring_actions.append(validator_id)
        total_actions += len(actions)
        entries.append({
            "validator_id": validator_id,
            "live_auth_address": auth,
            "legacy_coinbase": _validate_address(legacy["address"], "legacy coinbase"),
            "new_coinbase": target,
            "config_imported": bool(preview.get("config_imported")),
            "expected_config": expected,
            "expected_donation_rate_source": (
                "legacy manifest" if "donation_rate" in legacy
                else "zero: deployed legacy testnet ABI has no donation-rate setting"
            ),
            "post_migration_config": normalized_observed,
            "settings_already_match": not actions,
            "required_transactions": actions,
            "auth_signer_confirmed_ready": False,
            "verification_required_after_execution": [
                "getPriorityCommissionRate()",
                "getMEVCommissionRate()",
                "getShMonadDonationRate()",
                "getCommissionRecipient()",
            ],
        })

    return {
        "schema": "shmonad-v1.2-coinbase-config-restoration-plan/v1",
        "chain_id": int(chain_id),
        "source_manifest": migration_preview.get("source_manifest"),
        "source_migration_preview": migration_preview.get("artifact"),
        "draft": True,
        "execution_model": (
            "Direct transactions from each validator's live staking auth address; "
            "the ShMonad owner Safe is not authorized to execute these setters."
        ),
        "hard_stop": (
            "Do not route production revenue to a migrated coinbase until any required "
            "transactions are executed and all four getters match expected_config."
        ),
        "summary": {
            "validator_count": len(entries),
            "config_import_failure_count": sum(not entry["config_imported"] for entry in entries),
            "validators_requiring_actions": validators_requiring_actions,
            "validator_action_count": len(validators_requiring_actions),
            "transaction_count": total_actions,
            "auth_signers_confirmed_ready_count": 0,
            "ready": False,
        },
        "validators": entries,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", required=True)
    parser.add_argument("--migration-preview", required=True)
    parser.add_argument("--out", required=True)
    parser.add_argument("--chain-id", type=int, default=10143)
    args = parser.parse_args()

    manifest_path = pathlib.Path(args.manifest)
    preview_path = pathlib.Path(args.migration_preview)
    with manifest_path.open() as fh:
        manifest = json.load(fh)
    with preview_path.open() as fh:
        preview = json.load(fh)
    preview["source_manifest"] = str(manifest_path)
    preview["artifact"] = str(preview_path)
    plan = generate_restoration_plan(manifest, preview, args.chain_id)
    output = pathlib.Path(args.out)
    output.parent.mkdir(parents=True, exist_ok=True)
    with output.open("w") as fh:
        json.dump(plan, fh, indent=2)
        fh.write("\n")
    print(
        f"wrote {output}: {plan['summary']['transaction_count']} auth transactions "
        f"for {plan['summary']['validator_action_count']} validators"
    )


if __name__ == "__main__":
    main()
