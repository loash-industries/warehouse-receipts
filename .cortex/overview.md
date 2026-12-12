# warehouse-receipts

SUI Move package for EVE Frontier that turns items locked in a hub structure's inventory into tradeable bearer tokens using MultiCoin.

## Core Capabilities

**Vault Creation** — A hub's owner hands the structure's owner cap (`AccessCap`) to a new vault in one transaction. `create_vault` enables exactly two owner actions on the structure (`wr_deposit`, `wr_redeem`), sets its ADR 0007 access policy so cargo moves only through those two actions, lets anyone refuel, and parks the cap on the shared `VaultConfig`. It returns a `PendingVault`, which downstream Move calls (hub operator registration) can read before `share_vault`, and an `OperatorCap` for whoever runs the hub.

**Warehouse Receipt Minting** — `deposit_for_receipt` takes an `Item` from an entity docked with the hub, locks it in the vault's inventory, and mints a `multicoin::Balance` for exactly its variant and quantity. Receipts are splittable, joinable, transferable and tradeable.

**Receipt Redemption** — Anyone holding a receipt can burn it with `redeem_receipt` and get the `Item` back, which must go into an entity docked with the hub in the same transaction. `port::check_in` / `port::check_out` do both sides for a player's own docked ship.

**Upkeep** — Anyone can switch a vault's power back on (`upkeep`) and refuel it, so receipts stay redeemable if the operator disappears. Only the `OperatorCap` holder can switch power off or let a manifest of characters run the hub's power.

## Architecture

- **Framework**: SUI Move (edition 2024)
- **Dependencies**: world-contracts v1 `core`, `inventory`, `power`, `variant` (EVE Frontier; pinned to evefrontier/world-contracts main @ `a418f6a`, the ADR 0007 merge; re-pin to the commit the cycle-8 world is published from), `multicoin` (Algorithmic-Warfare, mapped across envs with `[dep-replacements]`)
- **Packages**: `warehouse_receipts` (main, cycle 8), `tribal_vault` (cycle-7 tribal variant on the old `world` package, not deployed)
- **Build**: `sui move test --build-env test` (environments `dev`, `test`, `uat`, matching world-contracts)
- **Trust that remains**: the game admin (can re-mint the structure's cap, uninstall or migrate the inventory, delete the entity) and whoever can upgrade this package. A vault must never get a main manifest or the open switch: both would let others bridge its items out to the game.

## Key Modules

| Module | Visibility | Purpose |
|--------|-----------|---------|
| `receipt` | `public` | Vault creation, deposit, redeem, solvency view |
| `vault` | mixed | `VaultConfig`, `VaultRegistry` (one vault per entity, TRIEX-160), `OperatorCap`, cap custody, MultiCoin mint/burn, asset id encoding |
| `upkeep` | `public` | Power actions run as the vault's owner with the custodied cap |
| `port` | `public` | Player side: move items between their own docked ship and a vault |

## Key Types

| Type | Module | Description |
|------|--------|-------------|
| `VaultConfig` | `vault` | Shared; binds one entity + inventory component to its MultiCoin `CollectionCap` and holds the entity's `AccessCap` |
| `VaultRegistry` | `vault` | Shared; `VaultConfig` ids are derived from it by entity id, so `vault_address(entity_id)` finds a vault without an indexer |
| `OperatorCap` | `vault` | Held by the hub operator; replaces "holds the storage unit's OwnerCap" |
| `PendingVault` | `receipt` | No-ability hot potato holding a new, unshared `VaultConfig` + `Collection`; consumed only by `share_vault` |
| `Mint` / `Redeem` | `receipt` | Requirement markers only `receipt` can satisfy; sit in the vault's actions and policy rules |
| `Collection` | `multicoin` | Shared; supply per asset (one per vault) |
| `Balance` | `multicoin` | Owned bearer receipt token. `asset_id = (variant_id << 32) \| type_id`; amount in receipt units (see Receipts) |

## Events

| Event | Emitted When |
|-------|-------------|
| `VaultInitializedEvent` | Vault created (`entity_id`, `inventory_id`, `collection_id`, `vault_config_id`, `operator_cap_id`) |
| `ReceiptMintedEvent` | Item locked, receipt issued (keyed by `entity_id` + `VariantKey`; `quantity` in item base units, `amount` in receipt units, receipt `decimals`) |
| `ReceiptRedeemedEvent` | Receipt burned, item freed (keyed by `entity_id` + `VariantKey`; same `quantity` / `amount` / `decimals` fields) |

## Receipts

Receipts are exact 1:1 bearer tokens: one receipt unit is 0.0001 kg of a mass item (10^(decimals−4) base units) or one unit item. The vault records each asset's item decimals on first deposit (a `DecimalsKey` dynamic field on `VaultConfig`) so redeem converts back exactly. There is no reserve: the world's 0.01 kg minimum (ADR 0006) still applies, so last holders join receipts to redeem.

## Deployed Environments

- Cycle 8 (`cycle-8` branch): not deployed. Target is the newly deployed Stillness world.
- Cycle 7, on `main` only: `testnet_stillness` original-id `0x134dfa96ad8bc50d4a2055cd78c91e264feb2fe79facf2d030f8bb466a80bb68`, published-at (v2) `0xcfd8ce37426e9ed1578795f538e8e5c6a5275d509c651d96586dfb877998194c`, built on world-contracts `d33ff23` and multicoin `2772c26`. Its receipts can't move to cycle 8; they must be redeemed on the cycle-7 deployment.

Note: `tribal_vault` is not currently deployed.
