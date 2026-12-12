/// Warehouse receipts on a world-contracts v1 Inventory, under ADR 0007 access control.
///
/// Minting a receipt locks items in the vault entity's Inventory, and burning a
/// receipt is the only way to free them. A receipt is a bearer claim on exactly
/// its amount: one unit is 0.0001 kg of a mass item or one unit item (see
/// `vault`), and whoever holds it can redeem it.
///
/// `create_vault` takes the entity's owner cap and, while it still holds it:
/// - enables two owner actions, `wr_deposit = [Mint, Deposit(C)]` and
///   `wr_redeem = [Redeem, Withdraw(C)]`;
/// - sets the entity's access policy so that `CargoIn` on `wr_deposit` needs
///   `Mint` and `CargoOut` on `wr_redeem` needs `Redeem`. No other cargo
///   permission gets a rule, no manifest is attached and the entity is not
///   open, so every other way to move cargo stays owner-only;
/// - lets anyone refuel (`Refuel` rule is empty; the game sponsor is still
///   required by the handler);
/// - parks the cap on the new `VaultConfig`.
///
/// `Mint` and `Redeem` are requirement types only this module can satisfy. The
/// marker sits in the policy rule as well as in the action, so an admin action
/// that shadows `wr_redeem` by name still cannot complete a withdrawal.
///
/// What this cannot stop: the game admin (`revoke_access` + `mint_access`,
/// `inventory::uninstall` / `migrate`, `entity::delete`), and whoever can
/// upgrade this package.
module warehouse_receipts::receipt;

use core::{
    access,
    access_cap::{Self, AccessCap, ReturnReceipt},
    action,
    entity::Entity,
    request::Request,
    requirement::{Self, Requirement}
};
use inventory::{inventory::{Self, CargoIn, CargoOut, Inventory}, item::Item};
use multicoin::multicoin::{Balance, Collection};
use power::{grid_fuel::Refuel, grid_load};
use std::{internal, string::{Self, String}};
use sui::{clock::Clock, event};
use variant::variant::VariantKey;
use warehouse_receipts::vault::{Self, OperatorCap, VaultConfig, VaultRegistry};

// === Errors ===

#[error(code = 0)]
const ENotOwner: vector<u8> = b"AccessCap is not the entity's current cap";
#[error(code = 1)]
const ECapNotTransferable: vector<u8> = b"AccessCap must be transferable so the vault can hold it";
#[error(code = 2)]
const ENoInventory: vector<u8> = b"Entity has no Inventory at this component id";
#[error(code = 3)]
const EWrongEntity: vector<u8> = b"Vault is bound to a different entity";
#[error(code = 4)]
const EOwnerActionsExist: vector<u8> =
    b"Entity already has owner actions; a vault must start with none";
#[error(code = 5)]
const EInventoryNotEmpty: vector<u8> = b"Inventory must be empty before it becomes a vault";
#[error(code = 6)]
const EPolicyNotClean: vector<u8> = b"Entity must be Owned, closed, with no manifest and no rules";
#[error(code = 7)]
const EActionNameTaken: vector<u8> = b"An admin action already uses a vault action name";

// === Constants ===

const DEPOSIT_ACTION: vector<u8> = b"wr_deposit";
const REDEEM_ACTION: vector<u8> = b"wr_redeem";

// === Structs ===

/// Requirement marker: a receipt is minted for this deposit.
public struct Mint() has drop;

/// Requirement marker: a receipt is burned for this withdrawal.
public struct Redeem() has drop;

/// A vault created by `create_vault` that the same transaction must share, so
/// downstream Move calls (hub operator registration) can read it first.
public struct PendingVault {
    config: VaultConfig,
    collection: Collection,
}

// === Events ===

public struct VaultInitializedEvent has copy, drop {
    entity_id: ID,
    inventory_id: u64,
    collection_id: ID,
    vault_config_id: ID,
    operator_cap_id: ID,
}

/// `quantity` is the item's base units (1e-9 kg for mass); `amount` is the
/// receipt units minted (`quantity / unit`); `decimals` is the receipt's display
/// decimals (4 for mass, 0 for unit items).
public struct ReceiptMintedEvent has copy, drop {
    entity_id: ID,
    collection_id: ID,
    balance_id: ID,
    asset_id: u64,
    key: VariantKey,
    quantity: u64,
    amount: u64,
    decimals: u8,
    depositor: address,
}

/// Fields as in `ReceiptMintedEvent`, for the receipt units burned.
public struct ReceiptRedeemedEvent has copy, drop {
    entity_id: ID,
    collection_id: ID,
    balance_id: ID,
    asset_id: u64,
    key: VariantKey,
    quantity: u64,
    amount: u64,
    decimals: u8,
    redeemer: address,
}

// === Public Functions ===

/// Turn `entity` into a receipt vault over its Inventory `inventory_id`, taking
/// custody of its owner cap. `cap` and `borrowed` come from
/// `entity::borrow_access` on the owner's Character, where the game parks
/// structure caps.
public fun create_vault(
    registry: &mut VaultRegistry,
    entity: &mut Entity,
    cap: AccessCap,
    borrowed: ReturnReceipt,
    inventory_id: u64,
    ctx: &mut TxContext,
): (PendingVault, OperatorCap) {
    let (pending, operator) = configure(registry, entity, &cap, inventory_id, ctx);
    access_cap::transfer_with_receipt(cap, borrowed, pending.config.custody_address());
    (pending, operator)
}

/// `create_vault` for an owner cap held directly in the caller's wallet.
public fun create_vault_with_held_cap(
    registry: &mut VaultRegistry,
    entity: &mut Entity,
    cap: AccessCap,
    inventory_id: u64,
    ctx: &mut TxContext,
): (PendingVault, OperatorCap) {
    let (pending, operator) = configure(registry, entity, &cap, inventory_id, ctx);
    access_cap::transfer_access(cap, pending.config.custody_address());
    (pending, operator)
}

/// Share a pending vault's `Collection` and `VaultConfig`.
#[allow(lint(share_owned))]
public fun share_vault(self: PendingVault) {
    let PendingVault { config, collection } = self;
    transfer::public_share_object(collection);
    vault::share(config);
}

public fun pending_vault_config(self: &PendingVault): &VaultConfig { &self.config }

public fun pending_vault_collection(self: &PendingVault): &Collection { &self.collection }

/// Lock `item` in the vault and mint a receipt for exactly its variant and
/// quantity, in receipt units. `item` must come from an entity docked with the vault.
public fun deposit_for_receipt(
    config: &mut VaultConfig,
    collection: &mut Collection,
    entity: &mut Entity,
    item: Item,
    clock: &Clock,
    ctx: &mut TxContext,
): Balance {
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let key = item.key();
    let quantity = item.quantity();
    let decimals = item.decimals();

    let mut req = entity.interact(deposit_action(), ctx);
    pop_mint(&mut req);
    inventory::deposit(entity, &mut req, item);
    grid_load::assert_online(entity, &mut req, clock);
    // `CargoIn` resolves to this action's rule, `[Mint]`.
    access::resolve(entity, &mut req);
    pop_mint(&mut req);
    entity.complete_request(req);

    let receipt = vault::mint(config, collection, key, quantity, decimals, ctx);
    event::emit(ReceiptMintedEvent {
        entity_id: entity.id(),
        collection_id: config.collection_id(),
        balance_id: object::id(&receipt),
        asset_id: vault::asset_id(&key),
        key,
        quantity,
        amount: receipt.value(),
        decimals: vault::receipt_decimals_for(decimals),
        depositor: ctx.sender(),
    });
    receipt
}

/// Burn `receipt` and free exactly the items it stands for as an `Item`. The
/// caller must deposit the `Item` into an entity docked with the vault in the
/// same transaction. For a mass item the world refuses (`item::EBelowMinimum`)
/// a receipt under 0.01 kg (100 units), and (`item::ERemainderBelowMinimum`) one
/// that would leave between 0 and 0.01 kg in the vault: join receipts first.
public fun redeem_receipt(
    config: &VaultConfig,
    collection: &mut Collection,
    entity: &mut Entity,
    receipt: Balance,
    clock: &Clock,
    ctx: &mut TxContext,
): Item {
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let balance_id = object::id(&receipt);
    let (key, quantity, amount) = vault::burn(config, collection, receipt, ctx);

    let mut req = entity.interact(redeem_action(), ctx);
    pop_redeem(&mut req);
    let item = inventory::withdraw(entity, &mut req, key, quantity, ctx);
    grid_load::assert_online(entity, &mut req, clock);
    // `CargoOut` resolves to this action's rule, `[Redeem]`.
    access::resolve(entity, &mut req);
    pop_redeem(&mut req);
    entity.complete_request(req);

    event::emit(ReceiptRedeemedEvent {
        entity_id: entity.id(),
        collection_id: config.collection_id(),
        balance_id,
        asset_id: vault::asset_id(&key),
        key,
        quantity,
        amount,
        decimals: vault::receipt_decimals_for(item.decimals()),
        redeemer: ctx.sender(),
    });
    item
}

// === View Functions ===

public fun mint_requirement(): Requirement {
    requirement::from_config(option::none(), Mint())
}

public fun redeem_requirement(): Requirement {
    requirement::from_config(option::none(), Redeem())
}

public fun deposit_action(): String { string::utf8(DEPOSIT_ACTION) }

public fun redeem_action(): String { string::utf8(REDEEM_ACTION) }

/// Items of `key` held by the vault's Inventory cover the receipts outstanding for it.
public fun is_solvent(
    config: &VaultConfig,
    collection: &Collection,
    entity: &Entity,
    key: VariantKey,
): bool {
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let asset_id = vault::asset_id(&key);
    let outstanding = vault::total_supply(collection, asset_id);
    if (outstanding == 0) return true;
    // In u128: an insolvent vault's receipts could claim more than a u64 of base units.
    let held = inventory::balance_of(entity, config.inventory_id(), key) as u128;
    held >= (outstanding as u128) * (config.receipt_unit(asset_id) as u128)
}

// === Private Functions ===

fun configure(
    registry: &mut VaultRegistry,
    entity: &mut Entity,
    cap: &AccessCap,
    inventory_id: u64,
    ctx: &mut TxContext,
): (PendingVault, OperatorCap) {
    let entity_id = entity.id();
    assert!(
        cap.entity() == entity_id && entity.access_cap_id() == option::some(object::id(cap)),
        ENotOwner,
    );
    assert!(cap.is_transferable(), ECapNotTransferable);
    assert!(entity.has_component_with_type<Inventory>(inventory_id), ENoInventory);
    // Anything already in the Inventory would be stranded: nothing redeems it.
    assert!(inventory::inventory(entity, inventory_id).used() == 0, EInventoryNotEmpty);
    // The policy is what keeps every other cargo path owner-only.
    let policy = entity.policy();
    assert!(
        policy.is_owned() && !policy.open() && policy.manifest().is_none()
            && policy.rules().is_empty(),
        EPolicyNotClean,
    );
    assert!(entity.owner_action_names().is_empty(), EOwnerActionsExist);
    assert!(
        !entity.has_admin_action(deposit_action()) && !entity.has_admin_action(redeem_action()),
        EActionNameTaken,
    );

    let (config, collection, operator) = vault::create(
        registry,
        entity_id,
        entity.key().tenant(),
        inventory_id,
        object::id(cap),
        ctx,
    );

    let any = option::none();
    let deposit = action::new(vector[
        mint_requirement(),
        inventory::deposit_requirement(inventory_id, any, any, any, any),
    ]);
    let req = entity.enable_action(deposit_action(), deposit, ctx);
    finish_as_owner(entity, req, cap);

    let redeem = action::new(vector[
        redeem_requirement(),
        inventory::withdraw_requirement(inventory_id, any, any, any, any),
    ]);
    let req = entity.enable_action(redeem_action(), redeem, ctx);
    finish_as_owner(entity, req, cap);

    let req = access::set_rule<CargoIn>(
        entity,
        option::some(deposit_action()),
        vector[mint_requirement()],
        ctx,
    );
    finish_as_owner(entity, req, cap);
    let req = access::set_rule<CargoOut>(
        entity,
        option::some(redeem_action()),
        vector[redeem_requirement()],
        ctx,
    );
    finish_as_owner(entity, req, cap);
    // Anyone may refuel, so receipt holders can keep a neglected vault alive.
    let req = access::set_rule<Refuel>(entity, option::none(), vector[], ctx);
    finish_as_owner(entity, req, cap);

    event::emit(VaultInitializedEvent {
        entity_id,
        inventory_id,
        collection_id: config.collection_id(),
        vault_config_id: object::id(&config),
        operator_cap_id: object::id(&operator),
    });
    (PendingVault { config, collection }, operator)
}

fun finish_as_owner(entity: &mut Entity, mut req: Request, cap: &AccessCap) {
    entity.verify_owner(&mut req, cap);
    entity.complete_request(req);
}

fun pop_mint(req: &mut Request) {
    let (_requirement, frame) = req.take_next(internal::permit<Mint>());
    frame.destroy_empty_frame();
}

fun pop_redeem(req: &mut Request) {
    let (_requirement, frame) = req.take_next(internal::permit<Redeem>());
    frame.destroy_empty_frame();
}
