// Head-to-head challenges: race a friend (or a bot) for the most distance over a
// set window. Server functions live in 0012_challenges.sql.
import { supabase } from './supabase';

export type ChallengeStatus = 'pending' | 'active' | 'declined' | 'cancelled' | 'done';

export type Challenge = {
  id: string;
  status: ChallengeStatus;
  metric: string;
  duration_days: number;
  starts_at: string | null;
  ends_at: string | null;
  role: 'challenger' | 'opponent';
  other_id: string;
  other_username: string;
  other_avatar: string;
  other_is_bot: boolean;
  my_km: number;
  their_km: number;
  winner: string | null;
};

export type IssueResult = 'sent' | 'started' | 'exists' | 'not_allowed';

const friendly = (m: string) =>
  /issue_challenge|respond_challenge|cancel_challenge|my_challenges/i.test(m)
    ? 'Challenges need the latest database update (0012).' : m;

export async function issueChallenge(opponentId: string, durationDays: number): Promise<IssueResult> {
  const { data, error } = await supabase.rpc('issue_challenge', { p_opponent: opponentId, p_duration_days: durationDays });
  if (error) throw new Error(friendly(error.message));
  return data as IssueResult;
}

export async function respondChallenge(id: string, accept: boolean): Promise<'accepted' | 'declined' | 'not_found'> {
  const { data, error } = await supabase.rpc('respond_challenge', { p_id: id, p_accept: accept });
  if (error) throw new Error(friendly(error.message));
  return data as 'accepted' | 'declined' | 'not_found';
}

export async function cancelChallenge(id: string): Promise<'cancelled' | 'not_found'> {
  const { data, error } = await supabase.rpc('cancel_challenge', { p_id: id });
  if (error) throw new Error(friendly(error.message));
  return data as 'cancelled' | 'not_found';
}

export async function fetchChallenges(): Promise<Challenge[]> {
  const { data, error } = await supabase.rpc('my_challenges');
  if (error) throw new Error(friendly(error.message));
  return ((data ?? []) as any[]).map((c) => ({ ...c, my_km: Number(c.my_km), their_km: Number(c.their_km) }));
}
