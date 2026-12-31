// Short-lived links to the uploaded files, for the nightly backup only (.github/workflows/db-backup.yml).
// The caller shows a one-hour pass that only the database login backup_reader can make (supabase/partner/backup_reader.sql).
// It reads: nothing here writes or deletes. Deployed in GRG, ESTIQ and the purchasing system, without a JWT check.
import { createClient } from 'jsr:@supabase/supabase-js@2'

Deno.serve(async req => {
  const no = (status: number, error: string) => Response.json({ error }, { status })
  if (req.method !== 'POST') return no(405, 'POST only')
  const { pass, bucket, paths } = await req.json().catch(() => ({})) as { pass?: string; bucket?: string; paths?: string[] }
  const db = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!, { auth: { persistSession: false } })
  const ok = await db.rpc('backup_pass_ok', { p: String(pass ?? '') })
  if (ok.error || ok.data !== true) return no(403, 'not allowed')
  if (!bucket || !Array.isArray(paths) || !paths.length || paths.length > 200) return no(400, 'bucket and 1 to 200 paths')
  const r = await db.storage.from(bucket).createSignedUrls(paths.map(String), 900)
  if (r.error) return no(502, 'storage')
  return Response.json(r.data.map(x => ({ path: x.path, url: x.signedUrl })))
})
