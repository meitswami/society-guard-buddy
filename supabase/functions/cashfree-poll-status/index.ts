import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'
import { cashfreeConfig } from '../_shared/cashfree.ts'
import { SIGNUP_ORDER_COLUMNS, syncSignupPayment } from '../_shared/societySignup.ts'

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') return new Response('ok', { headers: corsHeaders })

  try {
    const { signupId, token } = await req.json()
    if (!signupId || !token) {
      return new Response(JSON.stringify({ error: 'signupId and token required' }), {
        status: 400,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      })
    }

    const supabaseUrl = Deno.env.get('SUPABASE_URL')!
    const supabaseKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!
    const supabase = createClient(supabaseUrl, supabaseKey)

    const readSignup = () =>
      supabase
        .from('society_signups')
        .select('id, status, society_name')
        .eq('id', signupId)
        .eq('client_token', token)
        .maybeSingle()

    let { data: signup } = await readSignup()
    if (!signup) {
      return new Response(JSON.stringify({ error: 'Not found' }), {
        status: 404,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      })
    }

    const readOrder = () =>
      supabase
        .from('society_orders')
        .select(`${SIGNUP_ORDER_COLUMNS}, provider, status, created_at`)
        .eq('signup_id', signupId)
        .order('created_at', { ascending: false })
        .limit(1)
        .maybeSingle()

    let { data: order } = await readOrder()

    // Ask Cashfree directly, so a late or lost webhook does not leave a paying customer waiting.
    let checkout: { sessionId: string; mode: string } | null = null
    if (order?.provider === 'cashfree' && (signup.status === 'pending' || signup.status === 'paid')) {
      try {
        const cfg = cashfreeConfig((name) => Deno.env.get(name))
        const sessionId = await syncSignupPayment(supabase, cfg, order)
        if (sessionId) checkout = { sessionId, mode: cfg.mode }
      } catch (e) {
        console.error('cashfree-poll-status sync', e) // the next poll or the webhook tries again
      }
      signup = (await readSignup()).data ?? signup
      order = (await readOrder()).data ?? order
    }

    return new Response(
      JSON.stringify({
        signupId: signup.id,
        status: signup.status,
        societyName: signup.society_name,
        order: order && {
          status: order.status,
          merchant_transaction_id: order.merchant_transaction_id,
          amount_inr: order.amount_inr,
          created_at: order.created_at,
        },
        checkout,
      }),
      { headers: { ...corsHeaders, 'Content-Type': 'application/json' } },
    )
  } catch (e) {
    console.error('cashfree-poll-status', e)
    return new Response(JSON.stringify({ error: 'Poll failed' }), {
      status: 500,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    })
  }
})

