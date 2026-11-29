-- V13.28: Public registered-player list after registration closes
-- Returns approved players and safe profile/stat fields only.
-- No phone, email, date of birth or other private data is returned.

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
        p.cricheroes_profile_url,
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

NOTIFY pgrst, 'reload schema';
