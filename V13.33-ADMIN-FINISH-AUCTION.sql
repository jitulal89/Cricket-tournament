-- V13.33: Admin can explicitly finish a live auction.
-- Remaining current/pending/live auction players are marked UNSOLD so they
-- remain visible in the public auction page and can be re-auctioned later.

CREATE OR REPLACE FUNCTION public.admin_finish_live_auction(
    p_tournament_id UUID
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $function$
DECLARE
    v_session public.auction_sessions%ROWTYPE;
    v_marked_unsold INTEGER := 0;
BEGIN
    IF NOT public.is_admin() THEN
        RAISE EXCEPTION 'Administrator access required';
    END IF;

    SELECT * INTO v_session
    FROM public.auction_sessions
    WHERE tournament_id = p_tournament_id
    FOR UPDATE;

    IF v_session.id IS NULL THEN
        RAISE EXCEPTION 'Auction session not found';
    END IF;

    IF v_session.status = 'completed' THEN
        RETURN jsonb_build_object('success', true, 'auction_status', 'completed', 'already_completed', true);
    END IF;

    IF v_session.status <> 'live' THEN
        RAISE EXCEPTION 'Only a live auction can be finished';
    END IF;

    UPDATE public.auction_players
    SET auction_status = 'unsold'
    WHERE tournament_id = p_tournament_id
      AND auction_status IN ('pending', 'live');

    GET DIAGNOSTICS v_marked_unsold = ROW_COUNT;

    UPDATE public.auction_sessions
    SET status = 'completed',
        current_auction_player_id = NULL,
        current_player_id = NULL,
        current_bid = 0,
        leading_team_id = NULL,
        current_player_state = 'unsold',
        updated_at = now()
    WHERE id = v_session.id;

    UPDATE public.auction_settings
    SET auction_status = 'completed',
        updated_at = now()
    WHERE tournament_id = p_tournament_id;

    RETURN jsonb_build_object(
        'success', true,
        'auction_status', 'completed',
        'marked_unsold', v_marked_unsold
    );
END;
$function$;

REVOKE ALL ON FUNCTION public.admin_finish_live_auction(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.admin_finish_live_auction(UUID) TO authenticated;


-- Public spectator wallet data: exposes only team purse totals, with a
-- settings-based fallback when wallet rows were not initialized correctly.
CREATE OR REPLACE FUNCTION public.get_public_auction_team_wallets(
    p_tournament_id UUID
)
RETURNS TABLE(team_id UUID, starting_purse NUMERIC, remaining_purse NUMERIC)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $wallet$
    SELECT
        tm.id AS team_id,
        COALESCE(NULLIF(w.starting_purse, 0), aset.starting_purse, 0)::NUMERIC AS starting_purse,
        CASE
          WHEN NULLIF(w.starting_purse, 0) IS NOT NULL THEN COALESCE(w.remaining_purse, 0)::NUMERIC
          ELSE GREATEST(
            COALESCE(aset.starting_purse, 0) - COALESCE(spent.total_spent, 0),
            0
          )::NUMERIC
        END AS remaining_purse
    FROM public.teams tm
    JOIN public.tournaments tr ON tr.id = tm.tournament_id
    LEFT JOIN public.auction_team_wallets w
      ON w.tournament_id = tm.tournament_id AND w.team_id = tm.id
    LEFT JOIN public.auction_settings aset ON aset.tournament_id = tm.tournament_id
    LEFT JOIN LATERAL (
      SELECT SUM(sq.purchase_price) AS total_spent
      FROM public.auction_squad sq
      WHERE sq.tournament_id = tm.tournament_id AND sq.team_id = tm.id
    ) spent ON TRUE
    WHERE tm.tournament_id = p_tournament_id
      AND tr.status <> 'draft';
$wallet$;

REVOKE ALL ON FUNCTION public.get_public_auction_team_wallets(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_auction_team_wallets(UUID) TO anon, authenticated;

NOTIFY pgrst, 'reload schema';
