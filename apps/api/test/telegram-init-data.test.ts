import assert from "node:assert/strict";
import { createHmac } from "node:crypto";
import { test } from "node:test";
import { UnauthorizedException } from "@nestjs/common";
import { TelegramInitDataService } from "../src/modules/auth/telegram-init-data.service";

const botToken = "test-bot-token:123456";
process.env.TELEGRAM_BOT_TOKEN = botToken;
process.env.TELEGRAM_INIT_DATA_MAX_AGE_SECONDS = "3600";

function signedInitData(overrides: Record<string, string> = {}): string {
  const params = new URLSearchParams({
    auth_date: String(Math.floor(Date.now() / 1_000)),
    query_id: "test-query-id",
    user: JSON.stringify({ id: 123456789, first_name: "Test", last_name: "Player" }),
    ...overrides,
  });
  const dataCheckString = [...params.entries()]
    .sort(([left], [right]) => left < right ? -1 : left > right ? 1 : 0)
    .map(([key, value]) => `${key}=${value}`)
    .join("\n");
  const secretKey = createHmac("sha256", "WebAppData").update(botToken).digest();
  const hash = createHmac("sha256", secretKey).update(dataCheckString).digest("hex");
  params.set("hash", hash);
  return params.toString();
}

test("accepts valid Telegram initData and returns verified identity", () => {
  const service = new TelegramInitDataService();
  const user = service.verify(signedInitData());
  assert.equal(user.id, 123456789);
  assert.equal(user.first_name, "Test");
  assert.equal(user.last_name, "Player");
});

test("rejects tampered Telegram initData", () => {
  const service = new TelegramInitDataService();
  const tampered = signedInitData().replace("first_name%22%3A%22Test", "first_name%22%3A%22Evil");
  assert.throws(() => service.verify(tampered), UnauthorizedException);
});

test("rejects expired Telegram initData", () => {
  const service = new TelegramInitDataService();
  const stale = signedInitData({ auth_date: String(Math.floor(Date.now() / 1_000) - 7_200) });
  assert.throws(() => service.verify(stale), UnauthorizedException);
});

test("rejects duplicate query parameters", () => {
  const service = new TelegramInitDataService();
  const valid = signedInitData();
  assert.throws(() => service.verify(valid + "&auth_date=" + Math.floor(Date.now() / 1_000)), UnauthorizedException);
});

test("rejects malformed signed user payload", () => {
  const service = new TelegramInitDataService();
  const malformed = signedInitData({ user: JSON.stringify({ id: -1, first_name: "" }) });
  assert.throws(() => service.verify(malformed), UnauthorizedException);
});
