# Локальная разработка

Требования: Node.js 22 LTS, npm 10+, Git.

1. Скопировать .env.example в .env.
2. Выполнить npm install.
3. Клиент: npm run dev:client (порт 5173).
4. API: npm run dev:api (порт 3000).
5. Worker: npm run dev:worker.
6. Проверить API: GET /api/health.

Worker пока не выполняет игровые операции, API пока не подключён к базе данных. Следующий технический шаг — схема PostgreSQL, миграции, безопасное подключение и политики доступа.

Не коммитить .env, Telegram bot token, Supabase service role key или другие секреты. Серверные ключи хранятся только в защищённом окружении и никогда не передаются клиенту.
