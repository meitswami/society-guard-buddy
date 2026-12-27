import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'
import { cashfreeConfig, createCashfreeOrder, indianMobile } from '../_shared/cashfree.ts'

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
}

type SignupInput = {
  society_name: string
  address?: string
  city?: string
  state?: string
  pincode?: string
  blocks_csv?: string
  total_floors?: string
  flats_per_floor?: string
  flat_series_start?: string
  flat_series_end?: string
  contact_person?: string
  contact_phone?: string
  contact_email?: string
  referral_code?: string
  admin_id?: string
  admin_password?: string
}

function randToken(): string {
  const bytes = crypto.getRandomValues(new Uint8Array(24))
  return btoa(String.fromCharCode(...bytes)).replaceAll('+', '-').replaceAll('/', '_').replaceAll('=', '')
}

function parseIntOrNull(v: string | undefined): number | null {
  const t = (v ?? '').trim()
  if (!t) return null
  const n = parseInt(t, 10)
  return Number.isFinite(n) ? n : null
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders })

  try {
    const body = (await req.json()) as SignupInput
    if (!body.society_name?.trim()) {
      return new Response(JSON.stringify({ error: 'Society name required' }), {
        status: 400,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      })
    }
    if (!body.contact_phone?.trim()) {
      return new Response(JSON.stringify({ error: 'Contact phone required' }), {
        status: 400,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      })
    }
    if (!body.admin_id?.trim() || !body.admin_password?.trim()) {
      return new Response(JSON.stringify({ error: 'Admin ID and password required' }), {
        status: 400,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      })
    }

    const phone = indianMobile(body.contact_phone)
    if (!phone) {
      return new Response(JSON.stringify({ error: 'Enter a 10-digit Indian mobile number', code: 'phone_invalid' }), {
        status: 400,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      })
    }

    const cashfree = cashfreeConfig((name) => Deno.env.get(name))
    const frontendBase = Deno.env.get('PUBLIC_SITE_URL')?.trim().replace(/\/$/, '')
    if (!frontendBase) throw new Error('PUBLIC_SITE_URL not configured')

    const supabaseUrl = Deno.env.get('SUPABASE_URL')!
    const supabaseKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!
    const supabase = createClient(supabaseUrl, supabaseKey)

    // If society already exists, treat it as already paid/listed and do not initiate payment.
    const wantedName = body.society_name.trim()
    const { data: existingSociety } = await supabase
      .from('societies')
      .select('id, name, is_active')
      .ilike('name', wantedName)
      .maybeSingle()
    if (existingSociety?.id) {
      return new Response(
        JSON.stringify({
          alreadyExists: true,
          societyId: existingSociety.id,
          societyName: existingSociety.name,
        }),
        { headers: { ...corsHeaders, 'Content-Type': 'application/json' } },
      )
    }

    // Admin IDs are unique across all societies. Find a clash now, not after the payment.
    const { data: sameAdmin, error: aErr } = await supabase
      .from('admins')
      .select('id')
      .eq('admin_id', body.admin_id.trim())
      .maybeSingle()
    if (aErr) throw aErr
    if (sameAdmin) {
      return new Response(JSON.stringify({ error: 'This admin ID is already taken', code: 'admin_id_taken' }), {
        status: 400,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      })
    }

    const blocks = (body.blocks_csv ?? '')
      .split(/[,;]+/)
      .map((x) => x.trim())
      .filter(Boolean)
    const block_names = blocks.length ? blocks : null

    const base_price_inr = 8500
    const client_token = randToken()

    // Validate referral code (optional) – resolved later for rewards
    let referral_code_used: string | null = null
    if (body.referral_code?.trim()) {
      const code = body.referral_code.trim()
      const { data: s } = await supabase
        .from('societies')
        .select('id')
        .ilike('referral_code', code)
        .maybeSingle()
      if (s?.id) referral_code_used = code
    }

    const { data: signup, error: sErr } = await supabase
      .from('society_signups')
      .insert({
        status: 'pending',
        society_name: body.society_name.trim(),
        address: body.address?.trim() || null,
        city: body.city?.trim() || null,
        state: body.state?.trim() || null,
        pincode: body.pincode?.trim() || null,
        block_names,
        total_floors: parseIntOrNull(body.total_floors),
        flats_per_floor: parseIntOrNull(body.flats_per_floor),
        flat_series_start: body.flat_series_start?.trim() || null,
        flat_series_end: body.flat_series_end?.trim() || null,
        contact_person: body.contact_person?.trim() || null,
        contact_phone: body.contact_phone.trim(),
        contact_email: body.contact_email?.trim() || null,
        referral_code_used,
        base_price_inr,
        discount_percent: 0,
        final_price_inr: base_price_inr,
        client_token,
        admin_id: body.admin_id.trim(),
        admin_password: body.admin_password.trim(),
      })
      .select('id')
      .single()
    if (sErr) throw sErr

    const orderId = `SGS-${signup.id}` // Cashfree allows 45 characters
    const query = `signupId=${signup.id}&token=${client_token}`
    // Cashfree's checkout must be opened by its script on the approved website, so web and mobile both go to this page.
    const redirectUrl = `${frontendBase}/society-signup/pay?${query}`

    // SUPABASE_URL is an address inside Docker on the own server; Cashfree needs the public one.
    const apiBase = [Deno.env.get('SUPABASE_PUBLIC_URL'), supabaseUrl].find((u) => u?.startsWith('https://'))
    const name = body.contact_person?.trim() ?? ''
    const email = body.contact_email?.trim() ?? ''

    await createCashfreeOrder(cashfree, {
      order_id: orderId,
      order_amount: base_price_inr,
      order_currency: 'INR',
      order_note: 'Kutumbika society onboarding',
      order_expiry_time: new Date(Date.now() + 24 * 60 * 60 * 1000).toISOString(),
      customer_details: {
        customer_id: String(signup.id).replaceAll('-', ''),
        customer_phone: phone,
        ...(name.length >= 3 && name.length <= 100 ? { customer_name: name } : {}),
        ...(/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(email) ? { customer_email: email } : {}),
      },
      order_meta: {
        return_url: `${frontendBase}/society-signup/status?${query}`,
        ...(apiBase ? { notify_url: `${apiBase.replace(/\/$/, '')}/functions/v1/cashfree-webhook` } : {}),
      },
    })

    const { error: oErr } = await supabase.from('society_orders').insert({
      signup_id: signup.id,
      provider: 'cashfree',
      amount_inr: base_price_inr,
      currency: 'INR',
      status: 'created',
      merchant_transaction_id: orderId,
      redirect_url: redirectUrl,
    })
    if (oErr) throw oErr

    return new Response(
      JSON.stringify({
        signupId: signup.id,
        token: client_token,
        amountInr: base_price_inr,
        redirectUrl,
      }),
      { headers: { ...corsHeaders, 'Content-Type': 'application/json' } },
    )
  } catch (e) {
    console.error('cashfree-init-order', e)
    return new Response(JSON.stringify({ error: 'Init failed' }), {
      status: 500,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    })
  }
})

