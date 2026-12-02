/// Upkeep for a receipt vault, whose owner cap is in the vault's custody.
///
/// Each function runs one game-defined power action on the vault entity and
/// meets the permission its handler pushes as the owner, with the custodied
/// cap. The cap is lent and returned inside the call.
///
/// Switching things on is open to anyone, so a holder can bring a vault back
/// after the grid trips. Switching off, and choosing who may run the structure
/// from the game client, need the `OperatorCap`.
///
/// `action` is the name the game gave the power action on this entity (on the
/// `dev` deployment: `set_power_grid`, `set_generator`, `set_fuel_bay`,
/// `set_desired_state`). Any other action aborts in the handler or leaves the
/// request incomplete.
module warehouse_receipts::upkeep;

use core::{
    access,
    access_cap::AccessCap,
    entity::Entity,
    manifest::{Manifest, ManifestCap},
    request::Request
};
use power::{
    grid_fuel::{Self, OperateFuelBay},
    grid_generator::{Self, OperateGenerator},
    grid_load::{Self, OperateModule},
    power_grid::{Self, SwitchGrid}
};
use std::string::String;
use sui::{clock::Clock, transfer::Receiving};
use warehouse_receipts::vault::{OperatorCap, VaultConfig};

// === Errors ===

#[error(code = 0)]
const EWrongEntity: vector<u8> = b"Vault is bound to a different entity";

// === Public Functions: anyone ===

/// Switch the vault's grid on.
public fun power_on(
    config: &mut VaultConfig,
    entity: &mut Entity,
    cap: Receiving<AccessCap>,
    action: String,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let mut req = start(config, entity, action, ctx);
    power_grid::set_power_grid(entity, &mut req, true, clock);
    finish(config, entity, req, cap);
}

/// Bring a generator online.
public fun generator_on(
    config: &mut VaultConfig,
    entity: &mut Entity,
    cap: Receiving<AccessCap>,
    action: String,
    generator_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let mut req = start(config, entity, action, ctx);
    grid_generator::set_generator(entity, &mut req, generator_id, true, clock);
    finish(config, entity, req, cap);
}

/// Bring a fuel bay online.
public fun fuel_bay_on(
    config: &mut VaultConfig,
    entity: &mut Entity,
    cap: Receiving<AccessCap>,
    action: String,
    fuel_bay_id: u64,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let mut req = start(config, entity, action, ctx);
    grid_fuel::set_fuel_bay(entity, &mut req, fuel_bay_id, true, clock);
    finish(config, entity, req, cap);
}

/// Ask for the vault's own Inventory to be powered. Only that module.
public fun inventory_on(
    config: &mut VaultConfig,
    entity: &mut Entity,
    cap: Receiving<AccessCap>,
    action: String,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    let mut req = start(config, entity, action, ctx);
    grid_load::set_desired_state(entity, &mut req, config.inventory_id(), true, clock);
    finish(config, entity, req, cap);
}

// === Public Functions: operator ===

/// Switch the vault's grid on or off.
public fun set_power_grid(
    config: &mut VaultConfig,
    operator: &OperatorCap,
    entity: &mut Entity,
    cap: Receiving<AccessCap>,
    action: String,
    on: bool,
    clock: &Clock,
    ctx: &mut TxContext,
) {
    config.assert_operator(operator);
    let mut req = start(config, entity, action, ctx);
    power_grid::set_power_grid(entity, &mut req, on, clock);
    finish(config, entity, req, cap);
}

/// Let the characters on `manifest` run the structure's power from the game
/// client. Only the four power permissions are pointed at it. Cargo
/// permissions are never touched, and the manifest is never attached as the
/// entity's main manifest, which would cover every permission without a rule.
public fun follow_manifest_for_power(
    config: &mut VaultConfig,
    operator: &OperatorCap,
    entity: &mut Entity,
    ticket: Receiving<AccessCap>,
    manifest: &Manifest,
    manifest_cap: &ManifestCap,
    ctx: &mut TxContext,
) {
    config.assert_operator(operator);
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    let (cap, receipt) = config.lend_cap(ticket);
    let none = option::none();

    let mut req = access::set_list_rule<SwitchGrid>(entity, none, manifest, manifest_cap, ctx);
    entity.verify_owner(&mut req, &cap);
    entity.complete_request(req);
    let mut req = access::set_list_rule<OperateGenerator>(
        entity,
        none,
        manifest,
        manifest_cap,
        ctx,
    );
    entity.verify_owner(&mut req, &cap);
    entity.complete_request(req);
    let mut req = access::set_list_rule<OperateFuelBay>(entity, none, manifest, manifest_cap, ctx);
    entity.verify_owner(&mut req, &cap);
    entity.complete_request(req);
    let mut req = access::set_list_rule<OperateModule>(entity, none, manifest, manifest_cap, ctx);
    entity.verify_owner(&mut req, &cap);
    entity.complete_request(req);

    config.take_back_cap(cap, receipt);
}

// === Private Functions ===

fun start(config: &VaultConfig, entity: &mut Entity, action: String, ctx: &mut TxContext): Request {
    assert!(config.entity_id() == entity.id(), EWrongEntity);
    entity.interact(action, ctx)
}

/// Meet the permission the handler just pushed as the owner, then complete.
fun finish(
    config: &mut VaultConfig,
    entity: &mut Entity,
    mut req: Request,
    ticket: Receiving<AccessCap>,
) {
    let (cap, receipt) = config.lend_cap(ticket);
    access::verify_owner(entity, &mut req, &cap);
    config.take_back_cap(cap, receipt);
    entity.complete_request(req);
}
