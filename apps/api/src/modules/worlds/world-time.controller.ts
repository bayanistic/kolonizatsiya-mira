import { Controller, Get, NotFoundException, Param, ParseUUIDPipe } from "@nestjs/common";
import { GAME_CALENDAR, type WorldTimeResponse } from "@kolonizatsiya/shared";
import { DatabaseService } from "../database/database.service";

@Controller("worlds")
export class WorldTimeController {
  constructor(private readonly database: DatabaseService) {}

  @Get(":worldId/time")
  async getWorldTime(
    @Param("worldId", new ParseUUIDPipe()) worldId: string,
  ): Promise<WorldTimeResponse> {
    const result = await this.database.query<{ game_tick: string | null }>(
      "SELECT game.current_world_tick($1) AS game_tick",
      [worldId],
    );
    const rawTick = result.rows[0]?.game_tick;
    if (rawTick === null || rawTick === undefined) {
      throw new NotFoundException("World clock was not found");
    }

    const gameTick = BigInt(rawTick);
    const totalGameDays = gameTick / BigInt(GAME_CALENDAR.minutesPerDay);
    const minuteOfDay = Number(gameTick % BigInt(GAME_CALENDAR.minutesPerDay));
    const daysPerYear = BigInt(GAME_CALENDAR.daysPerYear);
    const year = Number(totalGameDays / daysPerYear) + 1;
    const dayOfYear = Number(totalGameDays % daysPerYear);
    const monthIndex = Math.floor(dayOfYear / GAME_CALENDAR.daysPerMonth);
    const day = (dayOfYear % GAME_CALENDAR.daysPerMonth) + 1;

    return {
      worldId,
      gameTick: gameTick.toString(),
      calendar: {
        year,
        season: Math.floor(monthIndex / GAME_CALENDAR.monthsPerSeason) + 1,
        month: monthIndex + 1,
        day,
        hour: Math.floor(minuteOfDay / 60),
        minute: minuteOfDay % 60,
      },
      calendarDefinition: GAME_CALENDAR,
    };
  }
}
