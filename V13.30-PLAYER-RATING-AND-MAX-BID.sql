-- V13.30: Player self-rating and maximum bid calculation/enforcement

-- 1. Player self-rating
ALTER TABLE public.players
ADD COLUMN IF NOT EXISTS player_rating TEXT;

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname = 'players_player_rating_check'
      AND conrelid = 'public.players'::regclass
  ) THEN
    ALTER TABLE public.players
    ADD CONSTRAINT players_player_rating_check
    CHECK (player_rating IS NULL OR player_rating IN ('Excellent','Good','Average','New'));
  END IF;
END;
$$;

-- 2. Public registered-player RPC now includes player_rating.
-- Recreate because PostgreSQL does not allow changing RETURNS TABLE with CREATE OR REPLACE.
DROP FUNCTION IF EXISTS public.get_public_registered_players(UUID);

CREATE OR REPLACE FUNCTION public.get_public_registered_players(
    p_tournament_id UUID
)
RETURNS TABLE (
    id UUID,
    full_name TEXT,
    display_name TEXT,
    playing_role TEXT,
    profile_photo_url TEXT,
    batting_style TEXT,
    bowling_style TEXT,
    cricheroes_matches INTEGER,
    cricheroes_runs INTEGER,
    cricheroes_wickets INTEGER,
    cricheroes_strike_rate NUMERIC,
    cricheroes_economy NUMERIC,
    cricheroes_profile_url TEXT,
    player_rating TEXT,
    is_captain BOOLEAN
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT
        p.id, p.full_name, p.display_name, p.playing_role,
        p.profile_photo_url, p.batting_style, p.bowling_style,
        p.cricheroes_matches, p.cricheroes_runs, p.cricheroes_wickets,
        p.cricheroes_strike_rate, p.cricheroes_economy,
        p.cricheroes_profile_url, p.player_rating,
        COALESCE(pr.is_captain, FALSE) AS is_captain
    FROM public.player_registrations pr
    JOIN public.players p ON p.id = pr.player_id
    JOIN public.tournaments t ON t.id = pr.tournament_id
    LEFT JOIN public.registration_forms rf ON rf.tournament_id = pr.tournament_id
    WHERE pr.tournament_id = p_tournament_id
      AND pr.status = 'approved'
      AND (
          COALESCE(rf.public_enabled, t.status = 'registration_open') = FALSE
          OR t.status <> 'registration_open'
      )
    ORDER BY COALESCE(pr.is_captain, FALSE) DESC,
             COALESCE(p.display_name, p.full_name);
$$;

REVOKE ALL ON FUNCTION public.get_public_registered_players(UUID) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_public_registered_players(UUID) TO anon, authenticated;

-- 3. Enforce maximum affordable bid while reserving minimum bids for remaining
--    squad slots. Squad size includes the captain, as in V13.18.
CREATE OR REPLACE FUNCTION public.place_live_auction_bid(
  p_tournament_id UUID,
  p_team UUID,
  p_amount NUMERIC,
  p_source TEXT DEFAULT 'captain'
)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path=public AS $$
DECLARE
  s public.auction_sessions%ROWTYPE;
  w public.auction_team_wallets%ROWTYPE;
  ae public.auction_events%ROWTYPE;
  ap_id UUID;
  minbid NUMERIC;
  inc NUMERIC;
  squad_limit INTEGER := 11;
  roster_count INTEGER := 0;
  captain_count INTEGER := 0;
  slots_to_buy INTEGER := 0;
  max_bid NUMERIC := 0;
  uid UUID := auth.uid();
BEGIN
  SELECT * INTO s
  FROM public.auction_sessions
  WHERE tournament_id=p_tournament_id
  FOR UPDATE;

  IF s.id IS NULL OR s.status<>'live' OR s.current_player_id IS NULL THEN
    RAISE EXCEPTION 'Auction is not currently accepting bids';
  END IF;

  IF p_source NOT IN ('captain','admin') THEN RAISE EXCEPTION 'Invalid bid source'; END IF;

  IF p_source='captain' AND NOT EXISTS(
    SELECT 1 FROM public.captain_profiles cp
    WHERE cp.user_id=uid AND cp.team_id=p_team AND cp.tournament_id=p_tournament_id
  ) THEN
    RAISE EXCEPTION 'You can only bid for your assigned team';
  END IF;

  IF p_source='admin' AND NOT public.is_admin() THEN
    RAISE EXCEPTION 'Administrator access required';
  END IF;

  SELECT ap.id INTO ap_id
  FROM public.auction_players ap
  JOIN public.player_registrations pr ON pr.id=ap.player_registration_id
  WHERE ap.tournament_id=p_tournament_id AND pr.player_id=s.current_player_id
  LIMIT 1;

  IF ap_id IS NULL THEN RAISE EXCEPTION 'Current auction player record not found'; END IF;

  SELECT * INTO ae
  FROM public.auction_events
  WHERE tournament_id=p_tournament_id
    AND auction_player_id=ap_id
    AND status='live'
  ORDER BY created_at DESC
  LIMIT 1
  FOR UPDATE;

  IF ae.id IS NULL THEN RAISE EXCEPTION 'Current auction event not found'; END IF;

  SELECT * INTO w
  FROM public.auction_team_wallets
  WHERE tournament_id=p_tournament_id AND team_id=p_team
  FOR UPDATE;
  IF w.id IS NULL THEN RAISE EXCEPTION 'Team purse not initialized'; END IF;

  SELECT COALESCE(players_per_team,11) INTO squad_limit
  FROM public.auction_settings
  WHERE tournament_id=p_tournament_id;
  squad_limit := COALESCE(squad_limit,11);

  SELECT COUNT(*) INTO roster_count
  FROM public.auction_players
  WHERE tournament_id=p_tournament_id
    AND sold_team_id=p_team
    AND auction_status='sold';

  SELECT CASE WHEN captain_id IS NULL THEN 0 ELSE 1 END INTO captain_count
  FROM public.teams
  WHERE tournament_id=p_tournament_id AND id=p_team;

  IF roster_count + COALESCE(captain_count,0) >= squad_limit THEN
    RAISE EXCEPTION 'Team squad is full (% players). Increase the squad size in Pre-Auction Setup or choose another team.', squad_limit;
  END IF;

  minbid:=public.auction_minimum_bid(s.current_player_id);
  slots_to_buy:=squad_limit-roster_count-COALESCE(captain_count,0);
  max_bid:=w.remaining_purse-GREATEST(slots_to_buy-1,0)*minbid;
  IF p_amount>max_bid THEN
    RAISE EXCEPTION 'Maximum bid is %; reserve the minimum bid for the remaining squad slots',GREATEST(max_bid,0);
  END IF;
  SELECT COALESCE(bid_increment,10) INTO inc
  FROM public.auction_settings WHERE tournament_id=p_tournament_id;
  inc:=COALESCE(inc,10);

  IF p_amount < minbid THEN RAISE EXCEPTION 'Bid must be at least %',minbid; END IF;
  IF s.leading_team_id IS NOT NULL AND p_amount < s.current_bid+inc THEN
    RAISE EXCEPTION 'Next bid must be at least %',s.current_bid+inc;
  END IF;
  IF p_amount > w.remaining_purse THEN RAISE EXCEPTION 'Insufficient purse'; END IF;

  INSERT INTO public.auction_bids(auction_event_id,team_id,bid_amount,source,created_by)
  VALUES(ae.id,p_team,p_amount,p_source,uid);

  UPDATE public.auction_events
  SET current_bid=p_amount,current_team_id=p_team
  WHERE id=ae.id;

  UPDATE public.auction_sessions
  SET current_bid=p_amount,leading_team_id=p_team,updated_at=now()
  WHERE id=s.id;

  RETURN jsonb_build_object('bid',p_amount,'team_id',p_team,'player_id',s.current_player_id,'auction_event_id',ae.id);
END;
$$;

CREATE OR REPLACE FUNCTION public.admin_override_live_auction_bid(
  p_tournament_id UUID,
  p_team_id UUID,
  p_amount NUMERIC
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path=public
AS $$
DECLARE
  s public.auction_sessions%ROWTYPE;
  w public.auction_team_wallets%ROWTYPE;
  ae public.auction_events%ROWTYPE;
  ap_id UUID;
  squad_limit INTEGER := 11;
  roster_count INTEGER := 0;
  captain_count INTEGER := 0;
  slots_to_buy INTEGER := 0;
  max_bid NUMERIC := 0;
  minbid NUMERIC := 0;
  uid UUID := auth.uid();
BEGIN
  IF uid IS NULL OR NOT public.is_admin() THEN
    RAISE EXCEPTION 'Administrator access required';
  END IF;

  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'Override bid must be greater than zero';
  END IF;

  SELECT * INTO s
  FROM public.auction_sessions
  WHERE tournament_id=p_tournament_id
  FOR UPDATE;

  IF s.id IS NULL OR s.status<>'live' OR s.current_player_id IS NULL THEN
    RAISE EXCEPTION 'Auction is not currently accepting bids';
  END IF;

  SELECT ap.id INTO ap_id
  FROM public.auction_players ap
  JOIN public.player_registrations pr ON pr.id=ap.player_registration_id
  WHERE ap.tournament_id=p_tournament_id
    AND pr.player_id=s.current_player_id
  LIMIT 1;

  IF ap_id IS NULL THEN
    RAISE EXCEPTION 'Current auction player record not found';
  END IF;

  SELECT * INTO ae
  FROM public.auction_events
  WHERE tournament_id=p_tournament_id
    AND auction_player_id=ap_id
    AND status='live'
  ORDER BY created_at DESC
  LIMIT 1
  FOR UPDATE;

  IF ae.id IS NULL THEN
    RAISE EXCEPTION 'Current auction event not found';
  END IF;

  SELECT * INTO w
  FROM public.auction_team_wallets
  WHERE tournament_id=p_tournament_id
    AND team_id=p_team_id
  FOR UPDATE;

  IF w.id IS NULL THEN
    RAISE EXCEPTION 'Selected team purse is not initialized';
  END IF;

  SELECT COALESCE(players_per_team,11) INTO squad_limit
  FROM public.auction_settings
  WHERE tournament_id=p_tournament_id;
  squad_limit := COALESCE(squad_limit,11);

  SELECT COUNT(*) INTO roster_count
  FROM public.auction_players
  WHERE tournament_id=p_tournament_id
    AND sold_team_id=p_team_id
    AND auction_status='sold';

  SELECT CASE WHEN captain_id IS NULL THEN 0 ELSE 1 END INTO captain_count
  FROM public.teams
  WHERE tournament_id=p_tournament_id AND id=p_team_id;

  IF roster_count + COALESCE(captain_count,0) >= squad_limit THEN
    RAISE EXCEPTION 'Selected team squad is full (% players).', squad_limit;
  END IF;

  minbid:=public.auction_minimum_bid(s.current_player_id);
  slots_to_buy:=squad_limit-roster_count-COALESCE(captain_count,0);
  max_bid:=w.remaining_purse-GREATEST(slots_to_buy-1,0)*minbid;
  IF p_amount>max_bid THEN
    RAISE EXCEPTION 'Maximum bid for selected team is %; reserve minimum bids for remaining squad slots',GREATEST(max_bid,0);
  END IF;
  IF p_amount > w.remaining_purse THEN
    RAISE EXCEPTION 'Override amount exceeds selected team remaining purse';
  END IF;

  INSERT INTO public.auction_bids(auction_event_id,team_id,bid_amount,source,created_by)
  VALUES(ae.id,p_team_id,p_amount,'admin_override',uid);

  UPDATE public.auction_events
  SET current_bid=p_amount,current_team_id=p_team_id
  WHERE id=ae.id;

  UPDATE public.auction_sessions
  SET current_bid=p_amount,leading_team_id=p_team_id,updated_at=now()
  WHERE id=s.id;

  RETURN jsonb_build_object(
    'override',true,
    'bid',p_amount,
    'team_id',p_team_id,
    'previous_bid',s.current_bid,
    'previous_team_id',s.leading_team_id,
    'player_id',s.current_player_id,
    'auction_event_id',ae.id
  );
END;
$$;

NOTIFY pgrst, 'reload schema';
