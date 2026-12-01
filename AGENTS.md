# AGENTS.md

- Team co-leadership uses `teams.co_leader_user_id`; every leader check must accept `leader_user_id` OR `co_leader_user_id` — a co-leader has full leader rights without replacing the leader.
- Ritual window overrides (`ritual_window_overrides`) may target one profile via `profile_id` (NULL = whole BU); profile-specific rows take precedence.
- Internal users (corporate domains in `src/lib/authPolicy.ts` + `supabase/functions/_shared/internal-domains.ts`, kept in sync) sign in only via Google; partners use the magic link — enforced in request-magic-link, AuthCallback and Auth (`checkSessionPolicy` on JWT `amr`).
- Google sign-in session lands in the generated client; `syncOAuthSessionToGlobal()` copies it to `globalClient` to preserve the existing login flow.
- Sibling systems on *.jetimob.com get access via the `sso-handoff` function (one-time magic-link token_hash, verified by the sibling into its own session); `/auth` is the only place that redirects externally, with an anti-loop guard — shared cookies would overflow sibling headers.
- SPA auth clients use default origin-local localStorage, never domain session cookies; migrate legacy cookies before global client hydration and use Domain only to expire old broad cookies, preventing oversized headers on sibling sites.
- Ticket administrative reads in `can_view_ticket` may bypass record visibility only for the authenticated platform administrator's own profile; a different supplied profile retains its own visibility checks to avoid impersonation escalation.
- Ticket list sorting uses the allowlisted `ticketSorting` helpers and atomic URL `sort`/`order` updates, applied before the query limit with nulls last and an ID tie-breaker — this preserves shareable, deterministic results across the full query.
