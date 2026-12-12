/// Warehouse receipts against world-contracts v1 with ADR 0007 access control.
///
/// The world is set up the way the game server sets it up on the `dev`
/// deployment: power and bridge actions are ADMIN actions, structures have no
/// owner actions, and structure caps are transferable.
#[test_only]
module warehouse_receipts::receipt_tests;

use core::{
    access,
    access_cap::{Self, AccessCap},
    action,
    admin_service::{Self, AdminACL},
    entity::{Self, Entity},
    manifest::{Self, Manifest, ManifestCap},
    request,
    requirement::Requirement,
    test_helpers::{claim, setup, take_acl, take_registry, tenant}
};
use inventory::inventory as inv;
use multicoin::multicoin::{Balance, Collection};
use power::{grid_fuel, grid_generator, grid_load, grid_scenario, power_grid};
use std::string;
use sui::{clock, test_scenario as ts};
use variant::variant::{Self, Variant, VariantKey, VariantRegistry};
use warehouse_receipts::{
    port,
    receipt,
    upkeep,
    vault::{Self, OperatorCap, VaultConfig, VaultRegistry}
};

const ADMIN: address = @0xA;
const OPERATOR: address = @0xB;
const PLAYER: address = @0xC;
const STRANGER: address = @0xD;

const HUB: u64 = 1;
const SHIP: u64 = 2;
const CHARACTER: u64 = 3;

const INV: u64 = 0x51;
const GENERATOR_ID: u64 = 0x71;
const FUEL_BAY_ID: u64 = 0x72;
const DRAW: u64 = 1_000_000_000;
const CAPACITY: u64 = 1_000_000;

const LENS: u64 = 55;
const LENS_VARIANT: u64 = 7;
const LENS_VOLUME: u64 = 2;
const LENS_ASSET: u64 = (7 << 32) | 55;

/// A mass item: quantities in base units of 1e-9 kg.
const ORE: u64 = 77;
const ORE_VARIANT: u64 = 3;
const ORE_VOLUME: u64 = 1_000;
const ORE_ASSET: u64 = (3 << 32) | 77;
const KG: u64 = 1_000_000_000;
/// Base units per receipt unit of a mass item: 0.0001 kg.
const STEP: u64 = 100_000;

// === World setup, as the game server does it ===

fun lens_key(): VariantKey { variant::new_key(tenant(), LENS, LENS_VARIANT) }

fun ore_key(): VariantKey { variant::new_key(tenant(), ORE, ORE_VARIANT) }

fun admin_action(
    e: &mut Entity,
    acl: &AdminACL,
    name: vector<u8>,
    reqs: vector<Requirement>,
    ctx: &mut TxContext,
) {
    let mut req = e.enable_admin_action(string::utf8(name), action::new(reqs), ctx);
    admin_service::verify_admin(&mut req, acl, ctx);
    e.complete_request(req);
}

/// A Creation with a power grid, generator, fuel bay and one Inventory, the
/// game's admin actions, and a transferable owner cap minted to `owner`.
fun build_creation(scenario: &mut ts::Scenario, id: u64, owner: address): ID {
    ts::next_tx(scenario, ADMIN);
    let mut registry = take_registry(scenario);
    let acl = take_acl(scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let mut e = claim(&mut registry, &acl, id, scenario.ctx());

    let mut req = power_grid::install(&mut e, &clock, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    e.complete_request(req);
    let mut req = inv::install(
        &mut e,
        INV,
        1,
        option::none(),
        CAPACITY,
        DRAW,
        power_grid::firm(),
        0,
        0,
        &clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    e.complete_request(req);
    let mut req = grid_generator::install(
        &mut e,
        GENERATOR_ID,
        option::none(),
        7,
        vector[],
        grid_scenario::mw(10),
        100_000_000_000,
        5_000_000_000,
        &clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    e.complete_request(req);
    let mut req = grid_fuel::install(
        &mut e,
        FUEL_BAY_ID,
        option::none(),
        1_000 * grid_scenario::kg(),
        0,
        &clock,
        scenario.ctx(),
    );
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    e.complete_request(req);

    let any = option::none<u64>();
    let operate = power_grid::operate_grid_requirement();
    admin_action(&mut e, &acl, b"set_power_grid", vector[operate], scenario.ctx());
    let operate = power_grid::operate_grid_requirement();
    admin_action(&mut e, &acl, b"set_generator", vector[operate], scenario.ctx());
    let operate = power_grid::operate_grid_requirement();
    admin_action(&mut e, &acl, b"set_fuel_bay", vector[operate], scenario.ctx());
    let operate = power_grid::operate_grid_requirement();
    admin_action(&mut e, &acl, b"set_desired_state", vector[operate], scenario.ctx());
    admin_action(
        &mut e,
        &acl,
        b"deposit_fuel",
        vector[power_grid::deposit_fuel_requirement(vector[], any, any, any, any)],
        scenario.ctx(),
    );
    admin_action(
        &mut e,
        &acl,
        b"bridge_in",
        vector[
            access_cap::owner_requirement(),
            inv::bridge_in_requirement(INV, any, any, any, any),
        ],
        scenario.ctx(),
    );

    let mut req = e.mint_access(owner, true, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    e.complete_request(req);

    let entity_id = e.id();
    entity::share(e);
    clock.destroy_for_testing();
    ts::return_shared(acl);
    ts::return_shared(registry);
    entity_id
}

fun ensure_admin_sponsors(scenario: &mut ts::Scenario) {
    ts::next_tx(scenario, ADMIN);
    let mut acl = take_acl(scenario);
    if (!admin_service::is_sponsor(&acl, ADMIN)) {
        admin_service::add_sponsors(&mut acl, vector[ADMIN], scenario.ctx());
    };
    ts::return_shared(acl);
}

/// Next tx: `signer` signs, the game (ADMIN) sponsors.
fun next_tx_game_sponsored(scenario: &mut ts::Scenario, signer: address) {
    let epoch = scenario.ctx().epoch();
    let timestamp = scenario.ctx().epoch_timestamp_ms();
    let rgp = scenario.ctx().reference_gas_price();
    let builder = ts::ctx_builder_from_sender(signer)
        .set_epoch(epoch)
        .set_epoch_timestamp(timestamp)
        .set_reference_gas_price(rgp)
        .set_sponsor(ADMIN);
    ts::next_with_context(scenario, builder);
}

/// The owner refuels and switches everything on, through the game's actions.
fun power_up(scenario: &mut ts::Scenario, entity_id: ID, owner: address) {
    let fuel_id = grid_scenario::fuel_variant(
        scenario,
        7,
        90_000_000_000,
        14_000_000_000,
        5_000_000_000,
        0,
    );
    ensure_admin_sponsors(scenario);

    next_tx_game_sponsored(scenario, owner);
    let mut e = ts::take_shared_by_id<Entity>(scenario, entity_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let acl = take_acl(scenario);
    let fuel = ts::take_immutable_by_id<Variant>(scenario, fuel_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = e.interact(string::utf8(b"deposit_fuel"), scenario.ctx());
    grid_fuel::deposit_fuel(
        &mut e,
        &mut req,
        FUEL_BAY_ID,
        &fuel,
        100 * grid_scenario::kg(),
        &clock,
    );
    access::verify_owner(&e, &mut req, &cap);
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    e.complete_request(req);
    ts::return_immutable(fuel);
    ts::return_shared(acl);

    let mut req = e.interact(string::utf8(b"set_fuel_bay"), scenario.ctx());
    grid_fuel::set_fuel_bay(&mut e, &mut req, FUEL_BAY_ID, true, &clock);
    access::verify_owner(&e, &mut req, &cap);
    e.complete_request(req);
    let mut req = e.interact(string::utf8(b"set_power_grid"), scenario.ctx());
    power_grid::set_power_grid(&mut e, &mut req, true, &clock);
    access::verify_owner(&e, &mut req, &cap);
    e.complete_request(req);
    let mut req = e.interact(string::utf8(b"set_generator"), scenario.ctx());
    grid_generator::set_generator(&mut e, &mut req, GENERATOR_ID, true, &clock);
    access::verify_owner(&e, &mut req, &cap);
    e.complete_request(req);
    let mut req = e.interact(string::utf8(b"set_desired_state"), scenario.ctx());
    grid_load::set_desired_state(&mut e, &mut req, INV, true, &clock);
    access::verify_owner(&e, &mut req, &cap);
    e.complete_request(req);

    clock.destroy_for_testing();
    ts::return_to_sender(scenario, cap);
    ts::return_shared(e);
}

/// The game bridges `quantity` LENS into the player's ship (owner signs, game sponsors).
fun stock_ship(scenario: &mut ts::Scenario, ship_id: ID, quantity: u64) {
    stock_ship_with(scenario, ship_id, LENS, LENS_VARIANT, variant::units(), LENS_VOLUME, quantity);
}

/// The game bridges `quantity` base units of ORE (a mass item) into the player's ship.
fun stock_ship_ore(scenario: &mut ts::Scenario, ship_id: ID, quantity: u64) {
    stock_ship_with(scenario, ship_id, ORE, ORE_VARIANT, variant::mass(), ORE_VOLUME, quantity);
}

fun stock_ship_with(
    scenario: &mut ts::Scenario,
    ship_id: ID,
    type_id: u64,
    variant_id: u64,
    kind: variant::QuantityKind,
    unit_volume: u64,
    quantity: u64,
) {
    ts::next_tx(scenario, ADMIN);
    let mut registry = ts::take_shared<VariantRegistry>(scenario);
    let key = variant::new_key(tenant(), type_id, variant_id);
    if (!registry.exists(key)) {
        registry.register_for_testing(
            tenant(),
            type_id,
            variant_id,
            kind,
            unit_volume,
            vector[],
            vector[],
            vector[],
        );
    };
    let record_id = object::id_from_address(registry.derive_id(key));
    ts::return_shared(registry);

    next_tx_game_sponsored(scenario, PLAYER);
    let mut ship = ts::take_shared_by_id<Entity>(scenario, ship_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let acl = take_acl(scenario);
    let record = ts::take_immutable_by_id<Variant>(scenario, record_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = ship.interact(string::utf8(b"bridge_in"), scenario.ctx());
    ship.verify_owner(&mut req, &cap);
    inv::game_item_to_chain_inventory(&mut ship, &mut req, &record, quantity);
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    grid_load::assert_online(&mut ship, &mut req, &clock);
    access::verify_owner(&ship, &mut req, &cap);
    ship.complete_request(req);
    clock.destroy_for_testing();
    ts::return_immutable(record);
    ts::return_shared(acl);
    ts::return_to_sender(scenario, cap);
    ts::return_shared(ship);
}

fun dock(scenario: &mut ts::Scenario, hub_id: ID, ship_id: ID) {
    ts::next_tx(scenario, ADMIN);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let mut ship = ts::take_shared_by_id<Entity>(scenario, ship_id);
    let acl = take_acl(scenario);
    let (mut hub_req, mut ship_req) = hub.dock(&mut ship);
    admin_service::verify_admin(&mut hub_req, &acl, scenario.ctx());
    admin_service::verify_admin(&mut ship_req, &acl, scenario.ctx());
    hub.complete_request(hub_req);
    ship.complete_request(ship_req);
    ts::return_shared(acl);
    ts::return_shared(ship);
    ts::return_shared(hub);
}

/// A powered hub owned by OPERATOR and a powered ship owned by PLAYER, docked,
/// with 100 LENS aboard the ship. Returns `(hub_id, ship_id)`.
fun world(scenario: &mut ts::Scenario): (ID, ID) {
    setup(scenario);
    vault::init_for_testing(scenario.ctx());
    let hub_id = build_creation(scenario, HUB, OPERATOR);
    let ship_id = build_creation(scenario, SHIP, PLAYER);
    power_up(scenario, hub_id, OPERATOR);
    power_up(scenario, ship_id, PLAYER);
    stock_ship(scenario, ship_id, 100);
    dock(scenario, hub_id, ship_id);
    (hub_id, ship_id)
}

/// OPERATOR turns the hub into a vault with the cap held in their wallet.
fun create_vault(scenario: &mut ts::Scenario, hub_id: ID) {
    ts::next_tx(scenario, OPERATOR);
    let mut registry = ts::take_shared<VaultRegistry>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let (pending, operator) = receipt::create_vault_with_held_cap(
        &mut registry,
        &mut hub,
        cap,
        INV,
        scenario.ctx(),
    );
    receipt::share_vault(pending);
    transfer::public_transfer(operator, OPERATOR);
    ts::return_shared(hub);
    ts::return_shared(registry);
}

/// PLAYER checks `quantity` LENS in from their docked ship and keeps the receipt.
fun check_in(scenario: &mut ts::Scenario, hub_id: ID, ship_id: ID, quantity: u64) {
    check_in_asset(scenario, hub_id, ship_id, LENS_ASSET, quantity);
}

/// PLAYER checks `quantity` base units of `asset_id` in and keeps the receipt.
fun check_in_asset(
    scenario: &mut ts::Scenario,
    hub_id: ID,
    ship_id: ID,
    asset_id: u64,
    quantity: u64,
) {
    ts::next_tx(scenario, PLAYER);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let mut collection = ts::take_shared<Collection>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let mut ship = ts::take_shared_by_id<Entity>(scenario, ship_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let balance = port::check_in(
        &mut config,
        &mut collection,
        &mut hub,
        &mut ship,
        &cap,
        INV,
        asset_id,
        quantity,
        &clock,
        scenario.ctx(),
    );
    transfer::public_transfer(balance, PLAYER);
    clock.destroy_for_testing();
    ts::return_to_sender(scenario, cap);
    ts::return_shared(ship);
    ts::return_shared(hub);
    ts::return_shared(collection);
    ts::return_shared(config);
}

// === Tests ===

#[test]
fun check_in_then_check_out_round_trip() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);

    ts::next_tx(&mut scenario, PLAYER);
    let config = ts::take_shared<VaultConfig>(&scenario);
    let mut collection = ts::take_shared<Collection>(&scenario);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let mut ship = ts::take_shared_by_id<Entity>(&scenario, ship_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let mut balance = ts::take_from_sender<Balance>(&scenario);
    let clock = clock::create_for_testing(scenario.ctx());

    // The receipt is for the composed asset id the app already uses.
    assert!(balance.value() == 10 && balance.asset_id() == LENS_ASSET);
    // A unit item's receipt is one item per unit.
    assert!(config.item_decimals(LENS_ASSET) == option::some(0));
    assert!(config.receipt_unit(LENS_ASSET) == 1);
    assert!(balance.collection_id() == config.collection_id());
    assert!(inv::balance_of(&hub, INV, lens_key()) == 10);
    assert!(inv::balance_of(&ship, INV, lens_key()) == 90);
    assert!(receipt::is_solvent(&config, &collection, &hub, lens_key()));
    // The vault holds the hub's owner cap; the hub has exactly the two vault actions.
    assert!(hub.access_cap_id() == option::some(config.access_cap_id()));
    assert!(hub.owner_action_names().length() == 2);

    // Redeem part of it back into the ship.
    let part = balance.split(4, scenario.ctx());
    port::check_out(
        &config,
        &mut collection,
        &mut hub,
        part,
        &mut ship,
        &cap,
        INV,
        &clock,
        scenario.ctx(),
    );
    assert!(inv::balance_of(&hub, INV, lens_key()) == 6);
    assert!(inv::balance_of(&ship, INV, lens_key()) == 94);
    assert!(vault::total_supply(&collection, LENS_ASSET) == 6);

    clock.destroy_for_testing();
    ts::return_to_sender(&scenario, balance);
    ts::return_to_sender(&scenario, cap);
    ts::return_shared(ship);
    ts::return_shared(hub);
    ts::return_shared(collection);
    ts::return_shared(config);
    scenario.end();
}

/// The world with 2 kg of ORE also aboard the ship, a vault on the hub, and
/// `quantity` base units of ORE checked in: PLAYER holds the receipt.
fun ore_vault(scenario: &mut ts::Scenario, quantity: u64): (ID, ID) {
    let (hub_id, ship_id) = world(scenario);
    stock_ship_ore(scenario, ship_id, 2 * KG);
    create_vault(scenario, hub_id);
    check_in_asset(scenario, hub_id, ship_id, ORE_ASSET, quantity);
    (hub_id, ship_id)
}

/// PLAYER redeems `receipt` into their docked ship, in a transaction of its own.
fun redeem_into_ship(scenario: &mut ts::Scenario, hub_id: ID, ship_id: ID, receipt: Balance) {
    ts::next_tx(scenario, PLAYER);
    let config = ts::take_shared<VaultConfig>(scenario);
    let mut collection = ts::take_shared<Collection>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let mut ship = ts::take_shared_by_id<Entity>(scenario, ship_id);
    let cap = ts::take_from_sender<AccessCap>(scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    port::check_out(
        &config,
        &mut collection,
        &mut hub,
        receipt,
        &mut ship,
        &cap,
        INV,
        &clock,
        scenario.ctx(),
    );
    clock.destroy_for_testing();
    ts::return_to_sender(scenario, cap);
    ts::return_shared(ship);
    ts::return_shared(hub);
    ts::return_shared(collection);
    ts::return_shared(config);
}

/// 1.2345 kg mints exactly 12_345 receipt units, an odd split of them redeems,
/// and redeeming everything returns exactly 1.2345 kg.
#[test]
fun mass_receipts_are_exact_in_0_0001_kg_units() {
    let mut scenario = ts::begin(ADMIN);
    let deposit = 1_234_500_000; // 1.2345 kg
    let (hub_id, ship_id) = ore_vault(&mut scenario, deposit);

    ts::next_tx(&mut scenario, PLAYER);
    let mut receipt = ts::take_from_sender<Balance>(&scenario);
    {
        let config = ts::take_shared<VaultConfig>(&scenario);
        let collection = ts::take_shared<Collection>(&scenario);
        let hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
        assert!(receipt.value() == 12_345 && receipt.asset_id() == ORE_ASSET);
        assert!(config.item_decimals(ORE_ASSET) == option::some(9));
        assert!(config.receipt_unit(ORE_ASSET) == STEP);
        assert!(vault::receipt_decimals_for(9) == 4);
        assert!(inv::balance_of(&hub, INV, ore_key()) == deposit);
        assert!(receipt::is_solvent(&config, &collection, &hub, ore_key()));
        ts::return_shared(hub);
        ts::return_shared(collection);
        ts::return_shared(config);
    };

    // A holder splits off an odd 0.2345 kg; both parts stay redeemable.
    let part = receipt.split(2_345, scenario.ctx());
    redeem_into_ship(&mut scenario, hub_id, ship_id, receipt); // 1.0000 kg, leaves 0.2345 kg
    redeem_into_ship(&mut scenario, hub_id, ship_id, part); // the last 0.2345 kg

    ts::next_tx(&mut scenario, PLAYER);
    let hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let ship = ts::take_shared_by_id<Entity>(&scenario, ship_id);
    let collection = ts::take_shared<Collection>(&scenario);
    assert!(inv::balance_of(&hub, INV, ore_key()) == 0);
    assert!(inv::balance_of(&ship, INV, ore_key()) == 2 * KG);
    assert!(vault::total_supply(&collection, ORE_ASSET) == 0);
    ts::return_shared(collection);
    ts::return_shared(ship);
    ts::return_shared(hub);
    scenario.end();
}

/// Strict 1:1, no reserve: with 1.0050 kg in the vault, redeeming 1.0000 kg
/// would leave 0.0050 kg, which the world refuses.
#[test, expected_failure(abort_code = inventory::item::ERemainderBelowMinimum)]
fun mass_redeem_cannot_leave_under_0_01_kg() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = ore_vault(&mut scenario, 1_005_000_000);

    ts::next_tx(&mut scenario, PLAYER);
    let mut receipt = ts::take_from_sender<Balance>(&scenario);
    let dust = receipt.split(50, scenario.ctx()); // 0.0050 kg, held by someone else
    transfer::public_transfer(dust, STRANGER);
    redeem_into_ship(&mut scenario, hub_id, ship_id, receipt);

    abort
}

/// A receipt under 0.01 kg cannot be redeemed on its own.
#[test, expected_failure(abort_code = inventory::item::EBelowMinimum)]
fun mass_redeem_under_0_01_kg_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = ore_vault(&mut scenario, KG);

    ts::next_tx(&mut scenario, PLAYER);
    let mut receipt = ts::take_from_sender<Balance>(&scenario);
    let dust = receipt.split(50, scenario.ctx());
    transfer::public_transfer(receipt, PLAYER);
    redeem_into_ship(&mut scenario, hub_id, ship_id, dust);

    abort
}

/// The way out of the two cases above: join the receipts and redeem them together.
#[test]
fun joined_mass_receipts_redeem_everything() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = ore_vault(&mut scenario, 1_005_000_000);

    ts::next_tx(&mut scenario, PLAYER);
    let mut receipt = ts::take_from_sender<Balance>(&scenario);
    let dust = receipt.split(50, scenario.ctx());
    receipt.join(dust, scenario.ctx());
    assert!(receipt.value() == 10_050);
    redeem_into_ship(&mut scenario, hub_id, ship_id, receipt);

    ts::next_tx(&mut scenario, PLAYER);
    let hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let ship = ts::take_shared_by_id<Entity>(&scenario, ship_id);
    assert!(inv::balance_of(&hub, INV, ore_key()) == 0);
    assert!(inv::balance_of(&ship, INV, ore_key()) == 2 * KG);
    ts::return_shared(ship);
    ts::return_shared(hub);
    scenario.end();
}

/// The production path: the game parks a structure's cap on the owner's
/// Character, so the owner borrows it and hands it to `create_vault`.
#[test]
fun create_vault_from_cap_parked_on_character() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);

    // OPERATOR's Character, with a soulbound cap in their wallet.
    ts::next_tx(&mut scenario, ADMIN);
    let mut registry = take_registry(&scenario);
    let acl = take_acl(&scenario);
    let mut character = claim(&mut registry, &acl, CHARACTER, scenario.ctx());
    let character_id = character.id();
    let mut req = character.mint_access(STRANGER, false, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    character.complete_request(req);
    entity::share(character);
    ts::return_shared(acl);
    ts::return_shared(registry);

    // Park the hub cap on the Character, as the game does.
    ts::next_tx(&mut scenario, OPERATOR);
    let hub_cap = ts::take_from_sender<AccessCap>(&scenario);
    access_cap::transfer_access(hub_cap, character_id.to_address());

    // STRANGER plays the Character's owner here, so each wallet holds one cap.
    ts::next_tx(&mut scenario, STRANGER);
    let mut vaults = ts::take_shared<VaultRegistry>(&scenario);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let mut character = ts::take_shared_by_id<Entity>(&scenario, character_id);
    let character_cap = ts::take_from_sender<AccessCap>(&scenario);
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&character_id);
    let (hub_cap, borrowed) = character.borrow_access(&character_cap, ticket);
    let (pending, operator) = receipt::create_vault(
        &mut vaults,
        &mut hub,
        hub_cap,
        borrowed,
        INV,
        scenario.ctx(),
    );
    let vault_address = receipt::pending_vault_config(&pending).custody_address();
    receipt::share_vault(pending);
    transfer::public_transfer(operator, STRANGER);
    ts::return_to_sender(&scenario, character_cap);
    ts::return_shared(character);
    ts::return_shared(hub);
    ts::return_shared(vaults);

    // The cap now sits on the vault, and a player can use the vault.
    ts::next_tx(&mut scenario, PLAYER);
    assert!(ts::has_most_recent_for_address<AccessCap>(vault_address));
    check_in(&mut scenario, hub_id, ship_id, 5);
    ts::next_tx(&mut scenario, PLAYER);
    let hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    assert!(inv::balance_of(&hub, INV, lens_key()) == 5);
    ts::return_shared(hub);
    scenario.end();
}

/// Nobody can reach the withdraw behind `wr_redeem` without burning a receipt.
#[test, expected_failure(abort_code = entity::ERequirementNotComponentScoped)]
fun direct_withdraw_through_wr_redeem_aborts() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);

    ts::next_tx(&mut scenario, STRANGER);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let mut req = hub.interact(receipt::redeem_action(), scenario.ctx());
    let _item = inv::withdraw(&mut hub, &mut req, lens_key(), 1, scenario.ctx());
    abort
}

/// An admin action that shadows `wr_redeem` by name still cannot drain: the
/// policy rule for that name asks for the `Redeem` marker.
#[test, expected_failure(abort_code = request::ERequestNotComplete)]
fun admin_action_shadowing_wr_redeem_cannot_drain() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);

    ts::next_tx(&mut scenario, ADMIN);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let acl = take_acl(&scenario);
    let any = option::none<u64>();
    admin_action(
        &mut hub,
        &acl,
        b"wr_redeem",
        vector[inv::withdraw_requirement(INV, any, any, any, any)],
        scenario.ctx(),
    );
    ts::return_shared(acl);
    ts::return_shared(hub);

    ts::next_tx(&mut scenario, STRANGER);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = hub.interact(receipt::redeem_action(), scenario.ctx());
    let _item = inv::withdraw(&mut hub, &mut req, lens_key(), 10, scenario.ctx());
    grid_load::assert_online(&mut hub, &mut req, &clock);
    access::resolve(&hub, &mut req);
    hub.complete_request(req);
    abort
}

/// A policy the owner loosened before hand-over is refused.
#[test, expected_failure(abort_code = receipt::EPolicyNotClean)]
fun create_vault_refuses_a_loosened_policy() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _ship_id) = world(&mut scenario);

    ts::next_tx(&mut scenario, OPERATOR);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let mut req = access::set_rule<inv::GameCargoOut>(
        &mut hub,
        option::none(),
        vector[],
        scenario.ctx(),
    );
    hub.verify_owner(&mut req, &cap);
    hub.complete_request(req);
    ts::return_to_sender(&scenario, cap);
    ts::return_shared(hub);

    create_vault(&mut scenario, hub_id);
    abort
}

/// The operator can switch the grid off; anyone can switch it back on, and
/// receipts redeem again. Both go through the cap in the vault's custody.
#[test]
fun anyone_can_switch_a_vault_back_on() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);

    ts::next_tx(&mut scenario, OPERATOR);
    let mut config = ts::take_shared<VaultConfig>(&scenario);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let operator = ts::take_from_sender<OperatorCap>(&scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    upkeep::set_power_grid(
        &mut config,
        &operator,
        &mut hub,
        ticket,
        string::utf8(b"set_power_grid"),
        false,
        &clock,
        scenario.ctx(),
    );
    assert!(!power_grid::power_grid(&hub).on_at_last_settled());
    clock.destroy_for_testing();
    ts::return_to_sender(&scenario, operator);
    ts::return_shared(hub);
    ts::return_shared(config);

    ts::next_tx(&mut scenario, STRANGER);
    let mut config = ts::take_shared<VaultConfig>(&scenario);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    upkeep::power_on(
        &mut config,
        &mut hub,
        ticket,
        string::utf8(b"set_power_grid"),
        &clock,
        scenario.ctx(),
    );
    assert!(power_grid::power_grid(&hub).on_at_last_settled());
    clock.destroy_for_testing();
    ts::return_shared(hub);
    ts::return_shared(config);

    ts::next_tx(&mut scenario, PLAYER);
    let config = ts::take_shared<VaultConfig>(&scenario);
    let mut collection = ts::take_shared<Collection>(&scenario);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let mut ship = ts::take_shared_by_id<Entity>(&scenario, ship_id);
    let cap = ts::take_from_sender<AccessCap>(&scenario);
    let balance = ts::take_from_sender<Balance>(&scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    port::check_out(
        &config,
        &mut collection,
        &mut hub,
        balance,
        &mut ship,
        &cap,
        INV,
        &clock,
        scenario.ctx(),
    );
    assert!(inv::balance_of(&ship, INV, lens_key()) == 100);
    assert!(inv::balance_of(&hub, INV, lens_key()) == 0);
    clock.destroy_for_testing();
    ts::return_to_sender(&scenario, cap);
    ts::return_shared(ship);
    ts::return_shared(hub);
    ts::return_shared(collection);
    ts::return_shared(config);
    scenario.end();
}

/// After hand-over, a stranger can still refuel the vault through the game's
/// `deposit_fuel` action (game-sponsored): the `Refuel` rule is "anyone".
#[test]
fun anyone_can_refuel_a_vault() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    let fuel_id = grid_scenario::fuel_variant(
        &mut scenario,
        7,
        90_000_000_000,
        14_000_000_000,
        5_000_000_000,
        0,
    );

    next_tx_game_sponsored(&mut scenario, STRANGER);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let acl = take_acl(&scenario);
    let fuel = ts::take_immutable_by_id<Variant>(&scenario, fuel_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let before = power_grid::fuel_bay_state(&hub, FUEL_BAY_ID).fuel().quantity();
    let mut req = hub.interact(string::utf8(b"deposit_fuel"), scenario.ctx());
    grid_fuel::deposit_fuel(
        &mut hub,
        &mut req,
        FUEL_BAY_ID,
        &fuel,
        50 * grid_scenario::kg(),
        &clock,
    );
    access::resolve(&hub, &mut req);
    admin_service::verify_sponsor(&mut req, &acl, scenario.ctx());
    hub.complete_request(req);
    let after = power_grid::fuel_bay_state(&hub, FUEL_BAY_ID).fuel().quantity();
    assert!(after == before + 50 * grid_scenario::kg());
    clock.destroy_for_testing();
    ts::return_immutable(fuel);
    ts::return_shared(acl);
    ts::return_shared(hub);
    scenario.end();
}

/// OPERATOR lists a character for the vault's power permissions. Returns the
/// character's id; its soulbound cap is in STRANGER's wallet.
fun list_stranger_for_power(scenario: &mut ts::Scenario, hub_id: ID): ID {
    ts::next_tx(scenario, ADMIN);
    let mut registry = take_registry(scenario);
    let acl = take_acl(scenario);
    let mut character = claim(&mut registry, &acl, CHARACTER, scenario.ctx());
    let character_id = character.id();
    let mut req = character.mint_access(STRANGER, false, scenario.ctx());
    admin_service::verify_admin(&mut req, &acl, scenario.ctx());
    character.complete_request(req);
    entity::share(character);
    ts::return_shared(acl);
    ts::return_shared(registry);

    ts::next_tx(scenario, OPERATOR);
    let manifest_cap = manifest::new(string::utf8(b"hub crew"), scenario.ctx());
    transfer::public_transfer(manifest_cap, OPERATOR);

    ts::next_tx(scenario, OPERATOR);
    let mut crew = ts::take_shared<Manifest>(scenario);
    let manifest_cap = ts::take_from_sender<ManifestCap>(scenario);
    crew.add_characters(&manifest_cap, vector[character_id]);
    let mut config = ts::take_shared<VaultConfig>(scenario);
    let mut hub = ts::take_shared_by_id<Entity>(scenario, hub_id);
    let operator = ts::take_from_sender<OperatorCap>(scenario);
    let ticket = ts::most_recent_receiving_ticket<AccessCap>(&object::id(&config));
    upkeep::follow_manifest_for_power(
        &mut config,
        &operator,
        &mut hub,
        ticket,
        &crew,
        &manifest_cap,
        scenario.ctx(),
    );
    ts::return_to_sender(scenario, operator);
    ts::return_to_sender(scenario, manifest_cap);
    ts::return_shared(hub);
    ts::return_shared(config);
    ts::return_shared(crew);
    character_id
}

/// A character the operator listed can switch the vault's grid without the cap.
#[test]
fun listed_character_can_switch_power() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, _ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    let character_id = list_stranger_for_power(&mut scenario, hub_id);

    ts::next_tx(&mut scenario, STRANGER);
    let crew = ts::take_shared<Manifest>(&scenario);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let character = ts::take_shared_by_id<Entity>(&scenario, character_id);
    let character_cap = ts::take_from_sender<AccessCap>(&scenario);
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = hub.interact(string::utf8(b"set_power_grid"), scenario.ctx());
    power_grid::set_power_grid(&mut hub, &mut req, false, &clock);
    access::resolve(&hub, &mut req);
    manifest::verify_character(&crew, &mut req, &character, &character_cap);
    hub.complete_request(req);
    assert!(!power_grid::power_grid(&hub).on_at_last_settled());
    clock.destroy_for_testing();
    ts::return_to_sender(&scenario, character_cap);
    ts::return_shared(character);
    ts::return_shared(hub);
    ts::return_shared(crew);
    scenario.end();
}

/// The same listed character cannot move cargo, even through an action the
/// game might add: cargo permissions have no rule and no main manifest.
#[test, expected_failure(abort_code = access::EOwnerOnly)]
fun listed_character_cannot_move_cargo() {
    let mut scenario = ts::begin(ADMIN);
    let (hub_id, ship_id) = world(&mut scenario);
    create_vault(&mut scenario, hub_id);
    check_in(&mut scenario, hub_id, ship_id, 10);
    let _character_id = list_stranger_for_power(&mut scenario, hub_id);

    ts::next_tx(&mut scenario, ADMIN);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let acl = take_acl(&scenario);
    let any = option::none<u64>();
    admin_action(
        &mut hub,
        &acl,
        b"cargo_out",
        vector[inv::withdraw_requirement(INV, any, any, any, any)],
        scenario.ctx(),
    );
    ts::return_shared(acl);
    ts::return_shared(hub);

    ts::next_tx(&mut scenario, STRANGER);
    let mut hub = ts::take_shared_by_id<Entity>(&scenario, hub_id);
    let clock = clock::create_for_testing(scenario.ctx());
    let mut req = hub.interact(string::utf8(b"cargo_out"), scenario.ctx());
    let _item = inv::withdraw(&mut hub, &mut req, lens_key(), 10, scenario.ctx());
    grid_load::assert_online(&mut hub, &mut req, &clock);
    access::resolve(&hub, &mut req);
    abort
}
