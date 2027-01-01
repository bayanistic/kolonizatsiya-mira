# Локальная разработка

## Требования
- Node.js 22 LTS
- npm 10+
- Git
- PostgreSQL 16+

## Подготовка
1. Скопировать .env.example в .env.
2. Указать DATABASE_URL локальной PostgreSQL или Supabase PostgreSQL connection string.
3. Для локальной разработки оставить CORS_ORIGINS=http://localhost:5173 и VITE_API_BASE_URL=http://localhost:3000. В production указать точные домены Mini App и API.
4. При необходимости настроить DATABASE_POOL_MAX и WORKER_* параметры.
5. Выполнить npm install.

## База данных
- Применить миграции: npm run db:migrate.
- Проверить схему и ключевые ограничения: npm run db:verify.

Миграции расположены в supabase/migrations, но применяются единым Node.js runner. Он загружает .env, использует PostgreSQL advisory lock, отдельную транзакцию для каждой миграции и проверяет SHA-256 ранее применённых файлов. Уже применённые миграции нельзя редактировать — только добавлять новые.

## Создание игрового мира
После выбора темпа игрового времени задай в .env:
- WORLD_SLUG=main
- WORLD_NAME=Основной мир
- WORLD_REAL_SECONDS_PER_GAME_DAY=[утверждённое значение]

Затем выполни `npm run db:world:create`. Команда создаёт активный мир и его игровые часы одной транзакцией, либо безопасно повторно использует уже созданный мир с тем же slug. Она не выбирает скорость времени за проект: числовое значение должно быть утверждено после симуляций. Скопируй полученный UUID в DEFAULT_WORLD_ID.

## Приложения
- Клиент: npm run dev:client (порт 5173).
- API: npm run dev:api (порт 3000).
- Worker: npm run dev:worker.
- Проверка API: GET /api/health.
- Проверка готовности API и БД: GET /api/health/ready.
- Игровое время: GET /api/worlds/{worldId}/time.
- Telegram-вход: POST /api/auth/telegram с JSON body `{ "initData": "..." }`.
- Текущая сессия: GET /api/auth/me с Bearer token.
- Выход: POST /api/auth/logout с Bearer token.

Клиент загружает официальный Telegram WebApp bridge. Telegram-вход проверяет подпись initData серверным bot token и срок действия auth_date. Сервер возвращает случайный bearer token; в PostgreSQL хранится только SHA-256 хеш. Для входа должны быть заданы TELEGRAM_BOT_TOKEN и DEFAULT_WORLD_ID, а выбранный мир должен иметь статус active.

Worker подключается к PostgreSQL и забирает готовые задания через durable queue. Параметры WORKER_CONCURRENCY, WORKER_BATCH_SIZE и WORKER_LEASE_SECONDS ограничивают параллелизм, размер выборки и срок аренды. Для нового типа задания необходимо зарегистрировать версионированный доменный обработчик в worker. Обработчик получает транзакционный PostgreSQL client: доменный эффект и подтверждение задания обязаны фиксироваться в одной транзакции. Внешние действия выполняются через transactional outbox.

API использует серверный PostgreSQL pool. Если DATABASE_URL не задан, приложение может запуститься для разработки интерфейса, но health status будет degraded, а readiness endpoint вернёт 503. Не передавать пароль БД, Telegram bot token или другие серверные секреты клиенту.

## Секреты
Не коммитить .env, Telegram bot token, пароль БД или другие секреты. Серверные ключи хранятся только в защищённом окружении и никогда не передаются клиенту.
