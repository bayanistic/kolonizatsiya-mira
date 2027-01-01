-- First playable world content: a verified, versioned frontier start and initial production.
-- Values are a conservative launch baseline and remain versioned game data.
-- No player currency is issued until the financial issuance flow is connected.

INSERT INTO game.settlement_start_profiles
  (code, version, status, balance_status, population, buildings, inventory, starting_currency)
VALUES
  (
    'frontier_v1',
    1,
    'active',
    'simulated',
    '{"total":24,"workforce_total":12,"housing_capacity":30}'::jsonb,
    '[
      {"code":"expedition_shelter","level":1,"status":"active"},
      {"code":"supply_depot","level":1,"status":"active"},
      {"code":"camp_kitchen","level":1,"status":"active"},
      {"code":"basic_workshop","level":1,"status":"active"},
      {"code":"woodcutter_yard","level":1,"status":"active"}
    ]'::jsonb,
    '[
      {"code":"grain","quantity":180,"quality":0.8},
      {"code":"dried_provisions","quantity":90,"quality":0.8},
      {"code":"firewood","quantity":90,"quality":0.8},
      {"code":"timber","quantity":4,"quality":0.8},
      {"code":"stone_block","quantity":24,"quality":0.8},
      {"code":"iron_tool","quantity":8,"quality":0.8},
      {"code":"linen_cloth","quantity":30,"quality":0.8},
      {"code":"wool","quantity":20,"quality":0.8},
      {"code":"leather","quantity":10,"quality":0.8}
    ]'::jsonb,
    0
  )
ON CONFLICT (code, version) DO NOTHING;

INSERT INTO game.production_recipes
  (code, version, name, description, building_type_id, workers_required, duration_ticks, status, catalog_version)
SELECT
  'camp_kitchen_provisions', 1, 'Приготовление сухого провианта',
  'Переработка зерна и топлива в запас продовольствия длительного хранения.',
  building.id, 3, 360, 'active', 1
FROM game.building_types building
WHERE building.code = 'camp_kitchen'
ON CONFLICT (code, version) DO NOTHING;

INSERT INTO game.production_recipe_inputs (recipe_id, good_id, quantity)
SELECT recipe.id, good.id, input.quantity
FROM game.production_recipes recipe
JOIN (VALUES ('grain', 10::numeric), ('firewood', 2::numeric)) AS input(good_code, quantity) ON true
JOIN game.goods_catalog good ON good.code = input.good_code
WHERE recipe.code = 'camp_kitchen_provisions' AND recipe.version = 1
ON CONFLICT (recipe_id, good_id) DO NOTHING;

INSERT INTO game.production_recipe_outputs (recipe_id, good_id, quantity)
SELECT recipe.id, good.id, 8::numeric
FROM game.production_recipes recipe
JOIN game.goods_catalog good ON good.code = 'dried_provisions'
WHERE recipe.code = 'camp_kitchen_provisions' AND recipe.version = 1
ON CONFLICT (recipe_id, good_id) DO NOTHING;

INSERT INTO game.production_recipes
  (code, version, name, description, building_type_id, workers_required, duration_ticks, status, catalog_version)
SELECT
  'woodcutter_firewood', 1, 'Заготовка дров',
  'Переработка деловой древесины в топливо для хозяйства и кухни.',
  building.id, 2, 240, 'active', 1
FROM game.building_types building
WHERE building.code = 'woodcutter_yard'
ON CONFLICT (code, version) DO NOTHING;

INSERT INTO game.production_recipe_inputs (recipe_id, good_id, quantity)
SELECT recipe.id, good.id, 0.25::numeric
FROM game.production_recipes recipe
JOIN game.goods_catalog good ON good.code = 'timber'
WHERE recipe.code = 'woodcutter_firewood' AND recipe.version = 1
ON CONFLICT (recipe_id, good_id) DO NOTHING;

INSERT INTO game.production_recipe_outputs (recipe_id, good_id, quantity)
SELECT recipe.id, good.id, 18::numeric
FROM game.production_recipes recipe
JOIN game.goods_catalog good ON good.code = 'firewood'
WHERE recipe.code = 'woodcutter_firewood' AND recipe.version = 1
ON CONFLICT (recipe_id, good_id) DO NOTHING;

COMMENT ON TABLE game.settlement_start_profiles IS
  'Versioned starter bundles. frontier_v1 is the initial simulated launch profile; future balancing changes require a new version.';
