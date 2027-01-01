-- Initial server-side content catalogs.
-- These records define available content, not starter quantities or final balance.

INSERT INTO game.building_types
  (code, name, description, category, max_per_settlement, max_level, functions, status, catalog_version)
VALUES
  ('expedition_shelter', 'Экспедиционный приют', 'Базовое укрытие экспедиции и начальная жилая инфраструктура.', 'housing', 1, 1,
   '{"tags":["housing","expedition"],"balance":"capacity_to_be_simulated"}'::jsonb, 'available', 1),
  ('supply_depot', 'Склад припасов', 'Организованное хранение запасов владения.', 'storage', 2, 1,
   '{"tags":["storage"],"capacity":"to_be_balanced"}'::jsonb, 'available', 1),
  ('camp_kitchen', 'Походная кухня', 'Приготовление и обслуживание продовольственных потребностей лагеря.', 'food', 1, 1,
   '{"tags":["food_service"],"recipes":"not_yet_defined"}'::jsonb, 'available', 1),
  ('basic_workshop', 'Ремесленная мастерская', 'Начальная площадка для простых ремонтных и ремесленных работ.', 'craft', 1, 1,
   '{"tags":["craft","repair"],"recipes":"not_yet_defined"}'::jsonb, 'available', 1),
  ('woodcutter_yard', 'Дровяной двор', 'Подготовка древесины и топлива из поступившего сырья.', 'materials', 1, 1,
   '{"tags":["wood_processing"],"recipes":"not_yet_defined"}'::jsonb, 'available', 1),
  ('training_yard', 'Учебный двор', 'Базовая инфраструктура для обучения и практики жителей.', 'education', 1, 1,
   '{"tags":["training"],"qualification_system":"to_be_defined"}'::jsonb, 'available', 1)
ON CONFLICT (code) DO NOTHING;

INSERT INTO game.goods_catalog
  (code, name, category, unit_code, description, perishable, storage_policy, status, catalog_version)
VALUES
  ('grain', 'Зерно', 'food_raw', 'kg', 'Зерновое сырьё для продовольственных и производственных процессов.', true,
   '{"handling":"dry","shelf_life":"to_be_balanced"}'::jsonb, 'available', 1),
  ('dried_provisions', 'Сухой провиант', 'food', 'kg', 'Пищевой запас длительного хранения.', true,
   '{"handling":"dry","shelf_life":"to_be_balanced"}'::jsonb, 'available', 1),
  ('firewood', 'Дрова', 'fuel', 'kg', 'Твёрдое топливо для бытовых и производственных нужд.', false,
   '{"handling":"dry"}'::jsonb, 'available', 1),
  ('timber', 'Деловая древесина', 'construction', 'm3', 'Древесное сырьё для строительства и ремесла.', false,
   '{"handling":"dry"}'::jsonb, 'available', 1),
  ('stone_block', 'Каменный блок', 'construction', 'piece', 'Обработанный каменный строительный материал.', false,
   '{"handling":"standard"}'::jsonb, 'available', 1),
  ('clay', 'Глина', 'construction_raw', 'kg', 'Сырьё для строительных и керамических процессов.', false,
   '{"handling":"covered"}'::jsonb, 'available', 1),
  ('iron_tool', 'Железный инструмент', 'tools', 'piece', 'Долговечный инструмент; износ и ремонт будут отдельной системой.', false,
   '{"handling":"dry","durability":"future_equipment_system"}'::jsonb, 'available', 1),
  ('linen_cloth', 'Льняное полотно', 'textile', 'm2', 'Текстильное сырьё для одежды и хозяйственных изделий.', false,
   '{"handling":"dry"}'::jsonb, 'available', 1),
  ('wool', 'Шерсть', 'textile_raw', 'kg', 'Волокнистое сырьё животного происхождения.', false,
   '{"handling":"dry"}'::jsonb, 'available', 1),
  ('leather', 'Кожа', 'leather', 'm2', 'Обработанная кожа для одежды, обуви и снаряжения.', false,
   '{"handling":"dry"}'::jsonb, 'available', 1)
ON CONFLICT (code) DO NOTHING;

