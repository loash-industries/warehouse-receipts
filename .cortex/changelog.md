## 2026-12-12 — make receipts exact 1:1 bearer tokens

One receipt unit now equals 0.0001 kg of a mass item (10^(decimals−4) base units) or one unit item. `vault.move` records each asset's item decimals on first deposit as a `DecimalsKey` dynamic field on `VaultConfig`, so `receipt.move` redeem converts back exactly; `deposit_for_receipt` and `port::check_in` now take `&mut VaultConfig`, `ReceiptMintedEvent`/`RedeemedEvent` carry `amount` and `decimals`, and `is_solvent` scales receipts to base units. There is no reserve: the world's 0.01 kg minimum (ADR 0006) still applies, so last holders must join receipts to redeem. Added four mass-item tests in `receipt_tests.move`.

## 2026-12-02 — re-pin world-contracts to the merged ADR 0007 (a418f6a)

world-contracts PR #336 merged to main as `a418f6a`; the core/inventory/power/variant git deps now pin it instead of the PR tip `7593c24`. The merged changes (`access_cap::release` renamed `transfer_from`, `abandon` drops the owner, rules capped at 100, manifest requirements reserved like access ones) touch no API this package uses; all 9 tests pass unchanged. No env has a world with ADR 0007 published yet, so the package can't be published until the cycle-8 world is.

## 2026-12-01 — rewrite warehouse_receipts for world-contracts v1 (Cycle 8)

Rewrote the package from scratch against evefrontier/world-contracts PR #336 @ 7593c24 (ADR 0007 access control), replacing the StorageUnit / OwnerCap / open-inventory extension model. `receipt::create_vault` takes the hub structure's AccessCap, enables owner actions `wr_deposit` and `wr_redeem`, sets policy rules so cargo moves only through them and anyone can refuel, parks the cap on the shared `VaultConfig`, and returns a `PendingVault` plus a new `OperatorCap` for hub-operator registration. One vault per entity via a derived `VaultRegistry` (TRIEX-160). Receipt `asset_id` is `(variant_id << 32) | type_id`; `deposit_for_receipt` takes an `Item` and `redeem_receipt` returns one (no `to_ssu_owner`). New `upkeep` (anyone powers a vault back on; operator switches it off and points power permissions at a manifest, never cargo) and `port` (`check_in` / `check_out` between a docked ship and the vault). Events keyed by `entity_id` + `VariantKey`. Removed the cycle-7 Published.toml record, environments are dev/test/uat with multicoin mapped via dep-replacements, and CI builds with `--build-env test`. 9 Move unit tests pass.

## 2026-11-06 — CI pinned by SHA (DEVOPS-30)

Every `uses:` in `ci.yml` and `cortex-ingest.yaml` is pinned to a full commit SHA with the version in a comment (public-workflows v0.3.0 for cortex-ingest), and the CI checkout no longer persists credentials.

## 2026-10-04 — upgrade warehouse_receipts to v2 on testnet_stillness

Compatible upgrade of `warehouse_receipts` on testnet_stillness to version 2 (published-at `0xcfd8ce37426e9ed1578795f538e8e5c6a5275d509c651d96586dfb877998194c`; original-id `0x134dfa96...` and UpgradeCap `0x83fc5d72...` unchanged), shipping the two-phase vault init (`new_vault` / `PendingVault` / `share_vault`) and `ENotStorageUnitOwner`. Upgrade tx `7b77NZdXJavJGFhaaoVCDc2sGJmRyjRcMw3DFZZobVkc`, built with sui 1.81.0. Updated `Published.toml`.

## 2026-10-04 — review fixes for two-phase vault init

Replaced the misleading `EStorageUnitMismatch` with a dedicated `ENotStorageUnitOwner` (code 2) for the OwnerCap check in `new_vault`/`initialize_vault`, and documented `new_vault`/`share_vault` and the new error in the README and both integration guides. Hardened tests: the pending-vault test now asserts `VaultInitializedEvent` by type and contents via a test-only constructor, the redeem mismatch test uses a fully usable second SSU (online, own vault, stocked) so only the storage-unit guard can refuse it, and six inline second-SSU setups were consolidated into a `create_storage_unit_at(item_offset)` helper. All 27 tests pass.

## 2026-10-02 — add two-phase vault initialization via PendingVault

Added `new_vault` and `share_vault` to `receipt.move`, introducing a no-ability `PendingVault` hot potato so a newly created vault can be registered downstream (e.g. the triex hub operator adapter) within the same PTB before it is shared. `new_vault` emits `VaultInitializedEvent`; `initialize_vault` now delegates to `new_vault` + `share_vault` with the same signature, authorization and event. Compatible upgrade of the published package. Added tests for the pending-vault flow, the `to_ssu_owner = true` redeem branch and the storage-unit mismatch on redeem; `receipt` and `vault` are at 100% coverage (27 tests).

## 2026-09-29 — redeploy to testnet_stillness

Redeployed `warehouse_receipts` to testnet_stillness (`0x134dfa96...`) against the latest world-contracts main and freshly redeployed multicoin. Cleared stale deployment records for testnet_utopia, testnet_stillness, and testnet_wip across contracts and tribal_vault; tribal_vault is not yet redeployed. Updated `receipt_tests` to pass the `to_ssu_owner` argument (false) to `redeem_receipt`/`batch_redeem_receipt`; all 24 tests pass.

## 2026-04-08 — cortex onboarding

Added `.cortex/` directory with manifest.yaml and overview.md. Integrated with
Cortex MCP server for convention-aware development workflow.
