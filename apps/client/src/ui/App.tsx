import { useEffect, useState } from "react";
import { PRODUCT_NAME } from "@kolonizatsiya/shared";

interface TelegramWebApp {
  initData: string;
  ready(): void;
  expand(): void;
  colorScheme?: "light" | "dark";
}

interface TelegramWindow extends Window {
  Telegram?: { WebApp?: TelegramWebApp };
}

interface LoginResponse {
  playerId: string;
  settlementId: string;
  settlementName: string;
  developmentStage: string;
  displayName: string;
  sessionToken: string;
  expiresAt: string;
}

const apiBaseUrl = import.meta.env.VITE_API_BASE_URL ?? "";

export function App() {
  const [initData, setInitData] = useState("");
  const [telegramAvailable, setTelegramAvailable] = useState(false);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState("");
  const [player, setPlayer] = useState<LoginResponse | null>(null);

  useEffect(() => {
    const telegram = (window as TelegramWindow).Telegram?.WebApp;
    if (telegram) {
      telegram.ready();
      telegram.expand();
      setInitData(telegram.initData);
      setTelegramAvailable(true);
    }
  }, []);

  async function login(): Promise<void> {
    if (!initData || loading) return;
    setLoading(true);
    setError("");
    try {
      const response = await fetch(`${apiBaseUrl}/api/auth/telegram`, {
        method: "POST",
        headers: { "content-type": "application/json" },
        body: JSON.stringify({ initData }),
      });
      const body = await response.json() as LoginResponse | { message?: string };
      if (!response.ok) {
        throw new Error("message" in body && body.message ? body.message : "Не удалось войти в игру");
      }
      setPlayer(body as LoginResponse);
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "Ошибка соединения с сервером");
    } finally {
      setLoading(false);
    }
  }

  async function logout(): Promise<void> {
    if (!player || loading) return;
    setLoading(true);
    setError("");
    try {
      const response = await fetch(`${apiBaseUrl}/api/auth/logout`, {
        method: "POST",
        headers: { authorization: `Bearer ${player.sessionToken}` },
      });
      if (!response.ok) throw new Error("Не удалось завершить сессию");
      setPlayer(null);
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "Ошибка соединения с сервером");
    } finally {
      setLoading(false);
    }
  }

  return (
    <main className="shell">
      <header className="topbar">
        <div className="brand-mark">КМ</div>
        <div>
          <p className="eyebrow">АСИНХРОННАЯ ЭКОНОМИЧЕСКАЯ СТРАТЕГИЯ</p>
          <h1>{PRODUCT_NAME}</h1>
        </div>
      </header>

      <section className="hero">
        <p className="eyebrow">ВАША ИСТОРИЯ НАЧИНАЕТСЯ ЗДЕСЬ</p>
        <h2>Постройте владение.<br />Создайте свою экономику.</h2>
        <p className="intro">
          Развивайте производство, обучайте жителей, торгуйте с другими игроками
          и оставьте след в истории постоянного мира.
        </p>

        {player ? (
          <section className="player-card" aria-live="polite">
            <p className="eyebrow">ВХОД ВЫПОЛНЕН</p>
            <h3>Добро пожаловать, {player.displayName}</h3>
            <p>{player.settlementName} · {player.developmentStage === "expedition_camp" ? "Экспедиционный лагерь" : player.developmentStage}</p>
            <dl>
              <div><dt>Игрок</dt><dd>{player.playerId}</dd></div>
              <div><dt>Владение</dt><dd>{player.settlementId}</dd></div>
            </dl>
            <p className="session-note">Сессия действует до {new Date(player.expiresAt).toLocaleString("ru-RU")}. Токен хранится только в памяти страницы.</p>
            <button className="auth-button secondary" type="button" onClick={() => void logout()} disabled={loading}>Выйти</button>
          </section>
        ) : (
          <div className="auth-panel">
            {telegramAvailable ? (
              <>
                <button className="auth-button" type="button" onClick={() => void login()} disabled={!initData || loading}>
                  {loading ? "Входим в игру…" : "Войти через Telegram"}
                </button>
                <p className="auth-hint">Подтверждение входа выполняется сервером Telegram.</p>
              </>
            ) : (
              <>
                <div className="status"><span className="status-dot offline" />Откройте игру внутри Telegram</div>
                <p className="auth-hint">Авторизация доступна через Telegram Mini App. Обычный браузер не передаёт подписанные данные входа.</p>
              </>
            )}
            {error && <p className="auth-error" role="alert">{error}</p>}
          </div>
        )}
      </section>

      <section className="principles">
        <article><span>01</span><h3>Одно владение</h3><p>Развивайте своё главное поселение и расширяйте его возможности.</p></article>
        <article><span>02</span><h3>Живая экономика</h3><p>Производственные цепочки, рынок, предприятия и специализация.</p></article>
        <article><span>03</span><h3>Мир без вайпов</h3><p>Ваши решения и достижения остаются частью общей истории.</p></article>
      </section>
      <footer>Проект находится в разработке · Техническое ядро и вход в игру</footer>
    </main>
  );
}
