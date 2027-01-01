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

interface ProductionRecipe {
  id: string;
  code: string;
  name: string;
  description: string;
  workers_required: number;
  duration_ticks: string | number;
  building_type_id: string;
  building_code: string;
  inputs: Array<{ code: string; name: string; quantity: string | number; unit: string }>;
  outputs: Array<{ code: string; name: string; quantity: string | number; unit: string }>;
}
interface ProductionCycle {
  id: string;
  status: string;
  workers_assigned: number;
  started_tick: string;
  completes_tick: string;
  building_name: string;
  recipe_name: string;
}
interface ProductionState {
  settlementId: string;
  recipes: ProductionRecipe[];
  cycles: ProductionCycle[];
}
interface ConstructionBlueprint {
  id: string;
  code: string;
  name: string;
  description: string;
  workers_required: number;
  duration_ticks: string | number;
  building_code: string;
  building_name: string;
  costs: Array<{ code: string; name: string; quantity: string | number; unit: string }>;
}
interface ConstructionProject {
  id: string;
  status: string;
  started_tick: string;
  completes_tick: string;
  workers_assigned: number;
  blueprint_name: string;
  building_name: string;
  building_status: string;
}
interface ConstructionState {
  settlementId: string;
  blueprints: ConstructionBlueprint[];
  projects: ConstructionProject[];
  buildings: Array<{ id: string; level: number; status: string; code: string; name: string; category: string }>;
}
interface SettlementState {
  settlementId: string;
  settlementName: string;
  developmentStage: string;
  population: { populationTotal: number; workforceTotal: number; assignedWorkers: number; availableWorkforce: number; housingCapacity: number } | null;
  buildings: Array<{ id: string; code: string; name: string; category: string; level: number; status: string }>;
  inventory: Array<{ code: string; name: string; unit: string; quantity: string | number; reserved: string | number; available: string | number }>;
  foodUpkeep: { status: "secure" | "shortage"; lastProcessedDay: number; shortageDays: number; cumulativeDeficit: string | number; lastRequired: string | number; lastConsumed: string | number; lastDeficit: string | number } | null;
  initializedAt: string | null;
  startProfileVersion: number | null;
}
const apiBaseUrl = import.meta.env.VITE_API_BASE_URL ?? "";

export function App() {
  const [initData, setInitData] = useState("");
  const [telegramAvailable, setTelegramAvailable] = useState(false);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState("");
  const [player, setPlayer] = useState<LoginResponse | null>(null);
  const [settlement, setSettlement] = useState<SettlementState | null>(null);
  const [production, setProduction] = useState<ProductionState | null>(null);
  const [productionBusy, setProductionBusy] = useState(false);
  const [construction, setConstruction] = useState<ConstructionState | null>(null);
  const [constructionBusy, setConstructionBusy] = useState(false);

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
      const authenticated = body as LoginResponse;
      setPlayer(authenticated);
      const stateResponse = await fetch(`${apiBaseUrl}/api/auth/settlement`, {
        headers: { authorization: `Bearer ${authenticated.sessionToken}` },
      });
      if (!stateResponse.ok) throw new Error("Вход выполнен, но состояние владения пока недоступно");
      setSettlement(await stateResponse.json() as SettlementState);
      const productionResponse = await fetch(`${apiBaseUrl}/api/production`, {
        headers: { authorization: `Bearer ${authenticated.sessionToken}` },
      });
      if (!productionResponse.ok) throw new Error("Не удалось загрузить производственные данные");
      setProduction(await productionResponse.json() as ProductionState);
      const constructionResponse = await fetch(`${apiBaseUrl}/api/construction`, {
        headers: { authorization: `Bearer ${authenticated.sessionToken}` },
      });
      if (!constructionResponse.ok) throw new Error("Не удалось загрузить строительные проекты");
      setConstruction(await constructionResponse.json() as ConstructionState);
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
      setSettlement(null);
      setProduction(null);
      setConstruction(null);
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "Ошибка соединения с сервером");
    } finally {
      setLoading(false);
    }
  }

  async function refreshGameState(): Promise<void> {
    if (!player) return;
    const headers = { authorization: `Bearer ${player.sessionToken}` };
    const [settlementResponse, productionResponse, constructionResponse] = await Promise.all([
      fetch(`${apiBaseUrl}/api/auth/settlement`, { headers }),
      fetch(`${apiBaseUrl}/api/production`, { headers }),
      fetch(`${apiBaseUrl}/api/construction`, { headers }),
    ]);
    if (!settlementResponse.ok || !productionResponse.ok || !constructionResponse.ok) {
      throw new Error("Не удалось обновить состояние владения");
    }
    setSettlement(await settlementResponse.json() as SettlementState);
    setProduction(await productionResponse.json() as ProductionState);
    setConstruction(await constructionResponse.json() as ConstructionState);
  }

  async function startProduction(buildingId: string, recipeId: string): Promise<void> {
    if (!player || productionBusy) return;
    setProductionBusy(true);
    setError("");
    try {
      const response = await fetch(`${apiBaseUrl}/api/production/cycles`, {
        method: "POST",
        headers: {
          "content-type": "application/json",
          authorization: `Bearer ${player.sessionToken}`,
        },
        body: JSON.stringify({
          buildingId,
          recipeId,
          idempotencyKey: crypto.randomUUID(),
        }),
      });
      const body = await response.json() as { message?: string };
      if (!response.ok) throw new Error(body.message ?? "Не удалось запустить производство");
      await refreshGameState();
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "Ошибка запуска производства");
    } finally {
      setProductionBusy(false);
    }
  }

  async function cancelProduction(cycleId: string): Promise<void> {
    if (!player || productionBusy) return;
    setProductionBusy(true);
    setError("");
    try {
      const response = await fetch(`${apiBaseUrl}/api/production/cycles/${cycleId}/cancel`, {
        method: "POST",
        headers: {
          "content-type": "application/json",
          authorization: `Bearer ${player.sessionToken}`,
        },
        body: JSON.stringify({ reason: "Отменено игроком" }),
      });
      const body = await response.json() as { message?: string };
      if (!response.ok) throw new Error(body.message ?? "Не удалось отменить производство");
      await refreshGameState();
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "Ошибка отмены производства");
    } finally {
      setProductionBusy(false);
    }
  }


  async function startConstruction(blueprintId: string): Promise<void> {
    if (!player || constructionBusy) return;
    setConstructionBusy(true);
    setError("");
    try {
      const response = await fetch(`${apiBaseUrl}/api/construction/projects`, {
        method: "POST",
        headers: {
          "content-type": "application/json",
          authorization: `Bearer ${player.sessionToken}`,
        },
        body: JSON.stringify({ blueprintId, idempotencyKey: crypto.randomUUID() }),
      });
      const body = await response.json() as { message?: string };
      if (!response.ok) throw new Error(body.message ?? "Не удалось начать строительство");
      await refreshGameState();
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "Ошибка запуска строительства");
    } finally {
      setConstructionBusy(false);
    }
  }

  async function cancelConstruction(projectId: string): Promise<void> {
    if (!player || constructionBusy) return;
    setConstructionBusy(true);
    setError("");
    try {
      const response = await fetch(`${apiBaseUrl}/api/construction/projects/${projectId}/cancel`, {
        method: "POST",
        headers: {
          "content-type": "application/json",
          authorization: `Bearer ${player.sessionToken}`,
        },
        body: JSON.stringify({ reason: "Отменено игроком" }),
      });
      const body = await response.json() as { message?: string };
      if (!response.ok) throw new Error(body.message ?? "Не удалось отменить строительство");
      await refreshGameState();
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "Ошибка отмены строительства");
    } finally {
      setConstructionBusy(false);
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
            {settlement?.population ? (
              <div className="settlement-overview">
                <div className="settlement-metrics">
                  <div><span>Население</span><strong>{settlement.population.populationTotal}</strong></div>
                  <div><span>Свободные работники</span><strong>{settlement.population.availableWorkforce}</strong></div>
                  <div><span>Жильё</span><strong>{settlement.population.populationTotal} / {settlement.population.housingCapacity}</strong></div>
                </div>
                <div className="settlement-section">
                  <h4>Здания</h4>
                  {settlement.buildings.length ? settlement.buildings.map((building) => (
                    <div className="settlement-row" key={building.id}><span>{building.name} · уровень {building.level}</span><small>{building.status}</small></div>
                  )) : <p className="empty-state">Пока нет построенных зданий.</p>}
                </div>
                <div className="settlement-section">
                  <h4>Складские запасы</h4>
                  {settlement.inventory.length ? settlement.inventory.map((good) => (
                    <div className="settlement-row" key={good.code}><span>{good.name}</span><strong>{good.available} {good.unit}</strong></div>
                  )) : <p className="empty-state">Склад пока пуст.</p>}
                </div>
              </div>
            ) : <p className="empty-state">Состояние экспедиционного лагеря ещё не загружено.</p>}
            <div className="settlement-section production-panel">
              <h4>Производство</h4>
              {production?.recipes.length ? production.recipes.map((recipe) => {
                const building = settlement?.buildings.find((item) =>
                  item.code === recipe.building_code && item.status === "active");
                return (
                  <article className="production-recipe" key={recipe.id}>
                    <div className="production-recipe-head">
                      <strong>{recipe.name}</strong>
                      <small>{recipe.workers_required} работников · {recipe.duration_ticks} игровых минут</small>
                    </div>
                    <p className="production-flow">
                      Вход: {recipe.inputs.map((item) => `${item.name} — ${item.quantity} ${item.unit}`).join(", ")}
                    </p>
                    <p className="production-flow">
                      Выход: {recipe.outputs.map((item) => `${item.name} — ${item.quantity} ${item.unit}`).join(", ")}
                    </p>
                    <button className="auth-button production-button" type="button"
                      disabled={!building || productionBusy || !settlement?.population ||
                        settlement.population.availableWorkforce < recipe.workers_required}
                      onClick={() => building && void startProduction(building.id, recipe.id)}>
                      {productionBusy ? "Обработка…" : building ? "Запустить цикл" : "Нет действующего здания"}
                    </button>
                  </article>
                );
              }) : <p className="empty-state">Активных производственных рецептов пока нет. Каталог будет открыт после проверки экономического баланса.</p>}
              <h4 className="production-subheading">Производственные циклы</h4>
              {production?.cycles.length ? production.cycles.map((cycle) => (
                <div className="production-cycle" key={cycle.id}>
                  <div>
                    <strong>{cycle.recipe_name}</strong>
                    <span>{cycle.building_name} · {cycle.workers_assigned} работников</span>
                    <small>{cycle.status === "running" ? `Завершение на игровом тике ${cycle.completes_tick}` : cycle.status}</small>
                  </div>
                  {cycle.status === "running" && (
                    <button className="auth-button secondary production-cancel" type="button"
                      disabled={productionBusy} onClick={() => void cancelProduction(cycle.id)}>
                      Отменить
                    </button>
                  )}
                </div>
              )) : <p className="empty-state">Запущенных циклов пока нет.</p>}
            </div>
            <div className="settlement-section food-upkeep-panel">
              <h4>Продовольственное обеспечение</h4>
              {!settlement ? (
                <p className="empty-state">Данные владения загружаются.</p>
              ) : settlement.foodUpkeep ? (
                <>
                  <p className="production-flow">
                    Статус: <strong>{settlement.foodUpkeep.status === "secure" ? "обеспечено" : "дефицит продовольствия"}</strong>
                    {" · "}последний расчёт: игровой день {settlement.foodUpkeep.lastProcessedDay}
                  </p>
                  <p className="production-flow">
                    Потребность за последний день: {settlement.foodUpkeep.lastRequired} кг ·
                    потреблено: {settlement.foodUpkeep.lastConsumed} кг ·
                    дефицит: {settlement.foodUpkeep.lastDeficit} кг
                  </p>
                  <small>Дней с дефицитом: {settlement.foodUpkeep.shortageDays} ·
                    накопленный дефицит: {settlement.foodUpkeep.cumulativeDeficit} кг</small>
                </>
              ) : <p className="empty-state">Расчёт продовольствия начнётся с ближайших игровых суток.</p>}
            </div>
            <div className="settlement-section construction-panel">
              <h4>Строительство</h4>
              {construction?.blueprints.length ? construction.blueprints.map((blueprint) => {
                const hasMaterials = blueprint.costs.every((cost) => {
                  const stock = settlement?.inventory.find((item) => item.code === cost.code);
                  return Number(stock?.available ?? 0) >= Number(cost.quantity);
                });
                const hasWorkers = Boolean(settlement?.population &&
                  settlement.population.availableWorkforce >= blueprint.workers_required);
                return (
                  <article className="production-recipe" key={blueprint.id}>
                    <div className="production-recipe-head">
                      <strong>{blueprint.name}</strong>
                      <small>{blueprint.workers_required} работников · {blueprint.duration_ticks} игровых минут</small>
                    </div>
                    <p className="production-flow">{blueprint.description}</p>
                    <p className="production-flow">
                      Материалы: {blueprint.costs.map((item) =>
                        `${item.name} — ${item.quantity} ${item.unit}`).join(", ")}
                    </p>
                    <button className="auth-button production-button" type="button"
                      disabled={!hasMaterials || !hasWorkers || constructionBusy}
                      onClick={() => void startConstruction(blueprint.id)}>
                      {constructionBusy ? "Обработка…" : !hasMaterials ? "Недостаточно материалов" :
                        !hasWorkers ? "Недостаточно свободных работников" : "Начать строительство"}
                    </button>
                  </article>
                );
              }) : <p className="empty-state">Сейчас нет доступных строительных проектов.</p>}
              <h4 className="production-subheading">Текущие и завершённые проекты</h4>
              {construction?.projects.length ? construction.projects.map((project) => (
                <div className="production-cycle" key={project.id}>
                  <div>
                    <strong>{project.building_name}</strong>
                    <span>{project.blueprint_name} · {project.workers_assigned} работников</span>
                    <small>{project.status === "running" ?
                      `Завершение на игровом тике ${project.completes_tick}` : project.status}</small>
                  </div>
                  {project.status === "running" && (
                    <button className="auth-button secondary production-cancel" type="button"
                      disabled={constructionBusy}
                      onClick={() => void cancelConstruction(project.id)}>
                      Отменить
                    </button>
                  )}
                </div>
              )) : <p className="empty-state">Строительные проекты ещё не запускались.</p>}
            </div>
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
