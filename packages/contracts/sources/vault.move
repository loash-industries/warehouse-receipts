/// Warehouse receipt vaults on world-contracts v1 with ADR 0007 access control.
///
/// One `VaultConfig` per world `Entity` (TRIEX-160): its UID is derived from the
/// shared `VaultRegistry` under the entity id, so a second vault for the same
/// entity aborts and anyone can derive the config's address without an index.
///
/// The config custodies two things: the MultiCoin `CollectionCap`, and the
/// entity's owner `AccessCap`, which sits on the config as a child object. Only
/// this package can lend it out (`access_cap::receive` needs the config's
/// `&mut UID`), and every loan is returned before the call ends.
///
/// A receipt's `asset_id` is `(variant_id << 32) | type_id`, the same composed
/// key the game client and the app already use, so no reverse table is needed.
module warehouse_receipts::vault;

use core::access_cap::{Self, AccessCap, ReturnReceipt};
use multicoin::multicoin::{Self, Balance, Collection, CollectionCap};
use std::string::String;
use sui::{derived_object, transfer::Receiving};
use variant::variant::{Self, VariantKey};

// === Errors ===

#[error(code = 0)]
const EWrongCollection: vector<u8> = b"Receipt is not from this vault's collection";
#[error(code = 1)]
const EVaultExists: vector<u8> = b"This entity already has a warehouse receipt vault";
#[error(code = 2)]
const EIdTooLarge: vector<u8> = b"type_id and variant_id must each fit in 32 bits";
#[error(code = 3)]
const EWrongCap: vector<u8> = b"AccessCap is not the one this vault custodies";
#[error(code = 4)]
const EWrongOperator: vector<u8> = b"OperatorCap belongs to a different vault";
#[error(code = 5)]
const EWrongTenant: vector<u8> = b"Item is from a different tenant than the vault";

// === Constants ===

const MAX_U32: u64 = 0xFFFF_FFFF;

// === Structs ===

/// Shared registry the vault configs derive from. Created once at publish.
public struct VaultRegistry has key {
    id: UID,
}

/// Derivation key: the world entity a vault is bound to.
public struct VaultKey(ID) has copy, drop, store;

/// The vault bound to one world entity. Shared. No `store`.
public struct VaultConfig has key {
    id: UID,
    /// World entity the receipts are backed by.
    entity_id: ID,
    /// Component id of the entity's Inventory holding the items.
    inventory_id: u64,
    /// The entity's tenant; every receipt asset is a variant in it.
    tenant: String,
    /// The entity's owner cap, parked on this object.
    access_cap_id: ID,
    collection_cap: CollectionCap,
}

/// Held by whoever runs the hub. Replaces "holds the storage unit's OwnerCap"
/// for hub-operator registration and operator-only upkeep.
public struct OperatorCap has key, store {
    id: UID,
    vault_id: ID,
}

// === Init ===

fun init(ctx: &mut TxContext) {
    transfer::share_object(VaultRegistry { id: object::new(ctx) });
}

// === Package Functions ===

public(package) fun create(
    registry: &mut VaultRegistry,
    entity_id: ID,
    tenant: String,
    inventory_id: u64,
    access_cap_id: ID,
    ctx: &mut TxContext,
): (VaultConfig, Collection, OperatorCap) {
    assert!(!derived_object::exists(&registry.id, VaultKey(entity_id)), EVaultExists);
    let id = derived_object::claim(&mut registry.id, VaultKey(entity_id));
    let (collection, collection_cap) = multicoin::new_collection(ctx);
    let operator = OperatorCap { id: object::new(ctx), vault_id: id.to_inner() };
    let config = VaultConfig { id, entity_id, inventory_id, tenant, access_cap_id, collection_cap };
    (config, collection, operator)
}

public(package) fun share(config: VaultConfig) {
    transfer::share_object(config);
}

/// Lend the custodied owner cap. The receipt is return-only: the caller must
/// hand both back to `take_back_cap` before the transaction ends.
public(package) fun lend_cap(
    config: &mut VaultConfig,
    ticket: Receiving<AccessCap>,
): (AccessCap, ReturnReceipt) {
    let (cap, receipt) = access_cap::receive(&mut config.id, ticket);
    assert!(object::id(&cap) == config.access_cap_id, EWrongCap);
    (cap, receipt)
}

public(package) fun take_back_cap(
    config: &mut VaultConfig,
    cap: AccessCap,
    receipt: ReturnReceipt,
) {
    access_cap::return_to(&mut config.id, cap, receipt);
}

public(package) fun mint(
    config: &VaultConfig,
    collection: &mut Collection,
    key: VariantKey,
    quantity: u64,
    ctx: &mut TxContext,
): Balance {
    assert!(key.tenant() == config.tenant, EWrongTenant);
    multicoin::mint_balance(&config.collection_cap, collection, asset_id(&key), quantity, ctx)
}

/// Burn a receipt from this vault's collection. Returns `(key, quantity)`.
public(package) fun burn(
    config: &VaultConfig,
    collection: &mut Collection,
    receipt: Balance,
    ctx: &TxContext,
): (VariantKey, u64) {
    assert!(receipt.collection_id() == collection_id(config), EWrongCollection);
    let key = asset_key(config, receipt.asset_id());
    let quantity = multicoin::burn(collection, receipt, ctx);
    (key, quantity)
}

// === View Functions ===

public fun entity_id(config: &VaultConfig): ID { config.entity_id }

public fun inventory_id(config: &VaultConfig): u64 { config.inventory_id }

public fun tenant(config: &VaultConfig): String { config.tenant }

public fun access_cap_id(config: &VaultConfig): ID { config.access_cap_id }

/// Address the custodied owner cap is parked on.
public fun custody_address(config: &VaultConfig): address { config.id.to_address() }

public fun collection_id(config: &VaultConfig): ID {
    multicoin::cap_collection_id(&config.collection_cap)
}

public fun total_supply(collection: &Collection, asset_id: u64): u64 {
    multicoin::total_supply(collection, asset_id)
}

public fun operator_vault_id(cap: &OperatorCap): ID { cap.vault_id }

public fun assert_operator(config: &VaultConfig, cap: &OperatorCap) {
    assert!(cap.vault_id == object::id(config), EWrongOperator);
}

/// Receipt asset id for item variant `key`: `(variant_id << 32) | type_id`.
public fun asset_id(key: &VariantKey): u64 {
    let type_id = key.type_id();
    let variant_id = key.variant_id();
    assert!(type_id <= MAX_U32 && variant_id <= MAX_U32, EIdTooLarge);
    (variant_id << 32) | type_id
}

/// The item variant behind receipt `asset_id` in this vault's tenant.
public fun asset_key(config: &VaultConfig, asset_id: u64): VariantKey {
    variant::new_key(config.tenant, asset_id & MAX_U32, asset_id >> 32)
}

public fun has_vault(registry: &VaultRegistry, entity_id: ID): bool {
    derived_object::exists(&registry.id, VaultKey(entity_id))
}

/// The address `entity_id`'s `VaultConfig` has (or will have).
public fun vault_address(registry: &VaultRegistry, entity_id: ID): address {
    derived_object::derive_address(object::id(registry), VaultKey(entity_id))
}

// === Test Functions ===

#[test_only]
public fun init_for_testing(ctx: &mut TxContext) {
    init(ctx);
}
