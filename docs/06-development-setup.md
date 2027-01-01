# Локальная разработка

## Требования
- Node.js 22 LTS
- npm 10+
- Git
- PostgreSQL 16+

## Подготовка
1. Скопировать .env.example в .env.
2. Указать DATABASE_URL локальной PostgreSQL или Supabase PostgreSQL connection string.
3. При необходимости изменить DATABASE_POOL_MAX.
4. Выполнить npm install.

## База данных
- Применить миграции: npm run db:migrate.
- Проверить схему и ключевые ограничения: npm run db:verify.

Миграции расположены в supabase/migrations, но применяются единым Node.js runner. Он загружает .env, использует PostgreSQL advisory lock, отдельную транзакцию для каждой миграции и проверяет SHA-256 ранее применённых файлов. Уже применённые миграции нельзя редактировать — только добавлять новые.

## Приложения
- Клиент: npm run dev:client (порт 5173).
- API: npm run dev:api (порт 3000).
- Worker: npm run dev:worker.
- Проверка API: GET /api/health.
- Проверка готовности API и БД: GET /api/health/ready.

API использует серверный PostgreSQL pool. Если DATABASE_URL не задан, приложение может запуститься для разработки интерфейса, но health status будет degraded, а readiness endpoint вернёт 503. Не передавать пароль БД или другие серверные секреты клиенту.

## Секреты
Не коммитить .env, Telegram bot token, пароль БД или другие секреты. Серверные ключи хранятся только в защищённом окружении и никогда не передаются клиенту.
