import { createHmac, timingSafeEqual } from "node:crypto";
import { Injectable, UnauthorizedException } from "@nestjs/common";

export interface VerifiedTelegramUser {
  id: number;
  first_name: string;
  last_name?: string;
  username?: string;
  language_code?: string;
}

@Injectable()
export class TelegramInitDataService {
  verify(initData: string): VerifiedTelegramUser {
    const botToken = process.env.TELEGRAM_BOT_TOKEN;
    if (!botToken) throw new Error("TELEGRAM_BOT_TOKEN is not configured");
    if (!initData || initData.length > 8_192) {
      throw new UnauthorizedException("Invalid Telegram initData");
    }

    const params = new URLSearchParams(initData);
    const entries = [...params.entries()];
    if (entries.length === 0 || new Set(entries.map(([key]) => key)).size !== entries.length) {
      throw new UnauthorizedException("Invalid Telegram initData parameters");
    }

    const hash = params.get("hash");
    const authDateRaw = params.get("auth_date");
    if (!hash || !/^[a-f0-9]{64}$/i.test(hash) || !authDateRaw || !/^\d+$/.test(authDateRaw)) {
      throw new UnauthorizedException("Telegram initData is missing required fields");
    }

    const authDate = Number(authDateRaw);
    const now = Math.floor(Date.now() / 1_000);
    const maxAge = Number(process.env.TELEGRAM_INIT_DATA_MAX_AGE_SECONDS ?? 3600);
    if (!Number.isInteger(maxAge) || maxAge < 60 || maxAge > 86_400) {
      throw new Error("TELEGRAM_INIT_DATA_MAX_AGE_SECONDS must be between 60 and 86400");
    }
    if (!Number.isSafeInteger(authDate) || authDate > now + 30 || now - authDate > maxAge) {
      throw new UnauthorizedException("Telegram initData has expired");
    }

    const dataCheckString = entries
      .filter(([key]) => key !== "hash")
      .sort(([left], [right]) => left < right ? -1 : left > right ? 1 : 0)
      .map(([key, value]) => `${key}=${value}`)
      .join("\n");

    const secretKey = createHmac("sha256", "WebAppData").update(botToken).digest();
    const expectedHash = createHmac("sha256", secretKey).update(dataCheckString).digest();
    const suppliedHash = Buffer.from(hash, "hex");
    if (suppliedHash.length !== expectedHash.length || !timingSafeEqual(suppliedHash, expectedHash)) {
      throw new UnauthorizedException("Telegram initData signature is invalid");
    }

    let user: unknown;
    try {
      user = JSON.parse(params.get("user") ?? "null");
    } catch {
      throw new UnauthorizedException("Telegram user payload is invalid");
    }
    if (!user || typeof user !== "object" || !("id" in user)) {
      throw new UnauthorizedException("Telegram user payload is invalid");
    }

    const candidate = user as Record<string, unknown>;
    if (
      typeof candidate.id !== "number" ||
      !Number.isSafeInteger(candidate.id) ||
      candidate.id <= 0 ||
      typeof candidate.first_name !== "string" ||
      candidate.first_name.trim().length === 0
    ) {
      throw new UnauthorizedException("Telegram user identity is invalid");
    }

    return {
      id: candidate.id,
      first_name: candidate.first_name.slice(0, 64),
      ...(typeof candidate.last_name === "string" ? { last_name: candidate.last_name.slice(0, 64) } : {}),
      ...(typeof candidate.username === "string" ? { username: candidate.username.slice(0, 64) } : {}),
      ...(typeof candidate.language_code === "string" ? { language_code: candidate.language_code.slice(0, 16) } : {}),
    };
  }
}
