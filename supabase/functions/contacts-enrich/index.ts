// ONE-OFF: edge function contacts-enrich para enriquecer contatos placeholder
// ("Contato (telefone)") com o pushName real vindo da Evolution API. Será
// REMOVIDA do projeto após a execução (nada aqui fica em produção).
import 'jsr:@supabase/functions-js/edge-runtime.d.ts'
import { createClient } from 'npm:@supabase/supabase-js@2'
import { corsHeaders } from '../_shared/cors.ts'

const PLACEHOLDER_RE = /^contato \((\d+)\)$/

function stripAccents(s: string): string {
  return s
    .normalize('NFD')
    .replace(/[\u0300-\u036f]/g, '')
    .trim()
    .toLowerCase()
}

function isPlaceholderName(name: string): boolean {
  const n = stripAccents(name || '')
  return !n || PLACEHOLDER_RE.test(n)
}

function cleanPushName(raw: string): string {
  const t = String(raw || '')
    .trim()
    .replace(/\s+/g, ' ')
  if (!t) return ''
  // Se o pushName da instância for o próprio placeholder, ignore
  if (PLACEHOLDER_RE.test(stripAccents(t))) return ''
  // Nada de nome da própria instância/empresa — mesmo bug já corrigido no webhook
  if (/^fourlab nutri/i.test(stripAccents(t))) return ''
  return t
}

Deno.serve(async (req: Request) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders })
  }
  if (req.method !== 'POST') {
    return new Response(JSON.stringify({ error: 'Method not allowed' }), {
      status: 405,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    })
  }

  // Auth de execução: service role OU o token de execução única CONTACTS_ENRICH_TOKEN
  // (POST: header Authorization Bearer; GET: query ?token=)
  const url = new URL(req.url)
  const authHeader = req.headers.get('Authorization') || ''
  const qToken = url.searchParams.get('token') || ''
  const svcKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') || ''
  const runToken = Deno.env.get('CONTACTS_ENRICH_TOKEN') || ''
  const authorized =
    (svcKey && authHeader === `Bearer ${svcKey}`) ||
    (runToken && (authHeader === `Bearer ${runToken}` || (!!qToken && qToken === runToken)))
  if (!authorized) {
    return new Response(JSON.stringify({ error: 'Unauthorized' }), {
      status: 401,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    })
  }
  if (req.method !== 'POST') {
    return new Response(JSON.stringify({ error: 'Method not allowed' }), {
      status: 405,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    })
  }
  // Limite de segurança: só roda sobre até N placeholders por chamada
  const limit = Number(url.searchParams.get('limit') || 500) || 500

  const supabaseUrl = Deno.env.get('SUPABASE_URL') || ''
  const supabaseAdmin = createClient(supabaseUrl, svcKey, { auth: { persistSession: false } })

  try {
    // 1) Integrações Evolution configuradas (apiUrl + instance + token)
    const { data: integrations, error: intErr } = await supabaseAdmin
      .from('user_integrations')
      .select('user_id, whatsapp_api_url, whatsapp_instance_id')
      .not('whatsapp_api_url', 'is', null)
      .not('whatsapp_instance_id', 'is', null)

    if (intErr) throw new Error(`Erro ao buscar user_integrations: ${intErr.message}`)

    const results: any = {
      integrations: 0,
      placeholdersBefore: 0,
      updated: [] as Array<{ contactId: string; phone: string; oldName: string; newName: string }>,
      notFound: [] as Array<{ phone: string; contactCount: number }>,
      errors: [] as string[],
      placeholdersAfter: 0,
    }

    // 2) Total de placeholders antes
    const { count: beforeCount } = await supabaseAdmin
      .from('contacts')
      .select('id', { count: 'exact', head: true })
      .not('name', 'is', null)
    // count acima é só um auxiliar — o filtro real é feito abaixo via RPC/regex SQL.
    // Supabase JS não expõe regex no filtro `.match()` de forma confiável aqui, então
    // a contagem exata usa a view function via `rpc` — mas para evitar dependência,
    // usamos o endpoint PostgREST com filtro `name=like.Contato (*`.
    const { count: phBefore, error: cntErr } = await supabaseAdmin
      .from('contacts')
      .select('id', { count: 'exact', head: true })
      .like('name', 'Contato (%')
    if (cntErr) throw new Error(`Erro ao contar placeholders: ${cntErr.message}`)
    results.placeholdersBefore = phBefore || 0

    for (const integration of integrations || []) {
      results.integrations++

      const userId = integration.user_id as string
      const rawUrl = String(integration.whatsapp_api_url || '').trim()
      const instanceId = String(integration.whatsapp_instance_id || '').trim()
      if (!rawUrl || !instanceId) continue

      let baseUrl = rawUrl
        .replace(/^(POST|GET|PUT|DELETE)\s+/i, '')
        .trim()
        .replace(/\/+$/, '')
      for (const seg of ['/message/sendText', '/instance/connect', '/instance/create']) {
        if (baseUrl.includes(seg)) baseUrl = baseUrl.split(seg)[0]
      }
      baseUrl = baseUrl.replace(/\/+$/, '')

      const { data: sec } = await supabaseAdmin
        .from('integration_secrets')
        .select('whatsapp_api_token')
        .eq('user_id', userId)
        .maybeSingle()
      const apiKey = String(sec?.whatsapp_api_token || '').trim()

      if (!apiKey) {
        results.errors.push(`user ${userId}: sem whatsapp_api_token`)
        continue
      }

      // 3) Busca contatos na instância (tenta os endpoints conhecidos da Evolution API)
      const evoHeaders = {
        'Content-Type': 'application/json',
        apikey: apiKey,
        GlobalApiKey: apiKey,
        Authorization: `Bearer ${apiKey}`,
      }
      const evoEndpoints = [
        { url: `${baseUrl}/chat/findContacts/${encodeURIComponent(instanceId)}`, method: 'POST' },
        {
          url: `${baseUrl}/instance/fetchContacts/${encodeURIComponent(instanceId)}`,
          method: 'GET',
        },
      ]
      let evoJson: any = null
      for (const ep of evoEndpoints) {
        const controller = new AbortController()
        const timeoutId = setTimeout(() => controller.abort(), 25000)
        try {
          const r = await fetch(ep.url, {
            method: ep.method,
            headers: evoHeaders,
            body: ep.method === 'POST' ? JSON.stringify({ where: {} }) : undefined,
            signal: controller.signal,
          })
          const txt = await r.text().catch(() => '')
          if (!r.ok) {
            results.errors.push(`Evolution ${r.status} (${ep.url}): ${txt.slice(0, 200)}`)
            continue
          }
          try {
            evoJson = JSON.parse(txt)
          } catch {
            results.errors.push(`Resposta não-JSON da Evolution (${ep.url})`)
            continue
          }
          break
        } catch (e: any) {
          results.errors.push(`Falha de rede Evolution (${ep.url}): ${e?.message || 'erro'}`)
          continue
        } finally {
          clearTimeout(timeoutId)
        }
      }
      if (!evoJson) continue

      // 4) Normaliza resposta → mapa phone → pushName
      let list: any[] = []
      if (Array.isArray(evoJson)) list = evoJson
      else if (Array.isArray(evoJson?.contacts)) list = evoJson.contacts
      else if (Array.isArray(evoJson?.data)) list = evoJson.data
      else if (Array.isArray(evoJson?.data?.contacts)) list = evoJson.data.contacts
      else if (Array.isArray(evoJson?.response)) list = evoJson.response
      else if (Array.isArray(evoJson?.response?.contacts)) list = evoJson.response.contacts

      const pushNames = new Map<string, string>()
      for (const c of list) {
        const number = String(
          c?.number || c?.id?.split('@')[0]?.split(':')[0] || c?.jid?.split('@')[0] || '',
        ).replace(/\D/g, '')
        const candidate =
          c?.name ||
          c?.pushname ||
          c?.pushName ||
          c?.verifiedName ||
          c?.notifyName ||
          c?.short?.name ||
          ''
        const clean = cleanPushName(candidate)
        if (number.length >= 8 && clean) {
          pushNames.set(number, clean)
        }
      }
      if (pushNames.size === 0) {
        results.errors.push(`Evolution não retornou nomes úteis para user ${userId}`)
      }

      // 5) Placeholders deste usuário
      const { data: placeholders, error: phErr } = await supabaseAdmin
        .from('contacts')
        .select('id, phone, name')
        .eq('user_id', userId)
        .like('name', 'Contato (%')
        .limit(limit)
      if (phErr) {
        results.errors.push(`Erro ao buscar placeholders do user ${userId}: ${phErr.message}`)
        continue
      }

      // 6) Para cada placeholder, se a Evolution tem pushName, atualiza
      const unmatched = new Map<string, number>()
      for (const c of placeholders || []) {
        const phone = String(c.phone || '').replace(/\D/g, '')
        if (!phone) continue
        // candidatos: número como está, sem DDI, DDI+9, sem 9, etc.
        const variants = new Set<string>([phone])
        if (phone.startsWith('55')) {
          const rest = phone.slice(2)
          variants.add(rest)
          const ddd = rest.slice(0, 2)
          const num = rest.slice(2)
          if (num.length === 9 && num.startsWith('9')) {
            variants.add(`55${ddd}${num.slice(1)}`)
            variants.add(`${ddd}${num.slice(1)}`)
          } else if (num.length === 8) {
            variants.add(`55${ddd}9${num}`)
            variants.add(`${ddd}9${num}`)
          }
        } else if (phone.length === 10 || phone.length === 11) {
          variants.add(`55${phone}`)
          const ddd = phone.slice(0, 2)
          const num = phone.slice(2)
          if (num.length === 9 && num.startsWith('9')) {
            variants.add(`55${ddd}${num.slice(1)}`)
            variants.add(`${ddd}${num.slice(1)}`)
          } else if (num.length === 8) {
            variants.add(`55${ddd}9${num}`)
            variants.add(`${ddd}9${num}`)
          }
        }

        let found = ''
        for (const v of variants) {
          const hit = pushNames.get(v)
          if (hit) {
            found = hit
            break
          }
        }

        if (found) {
          const { error: updErr } = await supabaseAdmin
            .from('contacts')
            .update({ name: found })
            .eq('id', c.id)
            // trava extra: nunca sobrescrever nome que já não é placeholder
            .like('name', 'Contato (%')
          if (updErr) {
            results.errors.push(`Erro ao atualizar contato ${c.id}: ${updErr.message}`)
          } else {
            results.updated.push({
              contactId: c.id,
              phone: c.phone,
              oldName: c.name,
              newName: found,
            })
          }
        } else {
          const key = c.phone
          unmatched.set(key, (unmatched.get(key) || 0) + 1)
        }
      }
      for (const [phone, contactCount] of unmatched) {
        results.notFound.push({ phone, contactCount })
      }
    }

    // 7) Total de placeholders depois
    const { count: phAfter, error: cntErr2 } = await supabaseAdmin
      .from('contacts')
      .select('id', { count: 'exact', head: true })
      .like('name', 'Contato (%')
    if (cntErr2) throw new Error(`Erro ao contar placeholders pós-run: ${cntErr2.message}`)
    results.placeholdersAfter = phAfter || 0

    return new Response(JSON.stringify({ ok: true, ...results }), {
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    })
  } catch (e: any) {
    return new Response(JSON.stringify({ ok: false, error: e?.message || 'erro' }), {
      status: 500,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    })
  }
})
