import 'server-only'

import { createClient as createSupabaseClient } from '@supabase/supabase-js'

/**
 * Server-side anon Supabase client, used by the health probe only. Same key and
 * `basar` schema as the browser client, so the probe exercises the same read
 * path the app depends on. No secrets needed.
 */
export function createServerAnonClient() {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL
  const key = process.env.NEXT_PUBLIC_SUPABASE_ANON_KEY
  if (!url || !key) {
    throw new Error(
      'Supabase env missing: set NEXT_PUBLIC_SUPABASE_URL and NEXT_PUBLIC_SUPABASE_ANON_KEY',
    )
  }
  return createSupabaseClient(url, key, {
    auth: { persistSession: false, autoRefreshToken: false },
    db: { schema: 'basar' },
  })
}
