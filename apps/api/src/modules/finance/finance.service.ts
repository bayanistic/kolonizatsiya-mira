import { Injectable, ServiceUnavailableException, UnauthorizedException } from "@nestjs/common";
import { DatabaseService } from "../database/database.service";

interface FinanceRow {
  account_id: string;
  balance: string;
  currency_code: string;
  transactions: Array<{
    id: string;
    type: string;
    description: string;
    amount: string;
    direction: "debit" | "credit";
    postedAt: string;
  }>;
}

@Injectable()
export class FinanceService {
  constructor(private readonly database: DatabaseService) {}

  async getOverview(playerId: string) {
    const worldId = process.env.DEFAULT_WORLD_ID;
    if (!worldId) throw new ServiceUnavailableException("Default game world is not configured");

    const result = await this.database.query<FinanceRow>(
      `SELECT account.id AS account_id,
              account.currency_code,
              balance.balance::text AS balance,
              COALESCE(
                jsonb_agg(
                  jsonb_build_object(
                    'id', transaction.id,
                    'type', transaction.transaction_type,
                    'description', transaction.description,
                    'amount', posting.amount::text,
                    'direction', posting.side,
                    'postedAt', transaction.posted_at
                  )
                  ORDER BY transaction.posted_at DESC, posting.id DESC
                ) FILTER (WHERE transaction.id IS NOT NULL),
                '[]'::jsonb
              ) AS transactions
       FROM game.players player
       JOIN game.player_world_memberships membership
         ON membership.player_id = player.id
        AND membership.world_id = $2
        AND membership.status = 'active'
       JOIN game.financial_accounts account
         ON account.world_id = membership.world_id
        AND account.player_id = player.id
        AND account.account_type = 'player_wallet'
       JOIN game.financial_account_balances balance
         ON balance.account_id = account.id
       LEFT JOIN game.financial_postings posting
         ON posting.account_id = account.id
       LEFT JOIN game.financial_transactions transaction
         ON transaction.id = posting.transaction_id
        AND transaction.status = 'posted'
       WHERE player.id = $1 AND player.status = 'active'
       GROUP BY account.id, account.currency_code, balance.balance`,
      [playerId, worldId],
    );

    const wallet = result.rows[0];
    if (!wallet) throw new UnauthorizedException("Player has no active wallet in the configured world");
    return { accountId: wallet.account_id, currency: wallet.currency_code, balance: wallet.balance, transactions: wallet.transactions };
  }
}
