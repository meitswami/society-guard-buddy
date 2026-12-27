// Cashfree calls this after every payment event. The event only says which order to look at: the state itself is read
// from Cashfree's API. Other status codes than 200 make Cashfree send the event again.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'
import { cashfreeConfig, verifyCashfreeSignature } from '../_shared/cashfree.ts'
import { SIGNUP_ORDER_COLUMNS, syncSignupPayment } from '../_shared/societySignup.ts'

const reply = (ok: boolean, status = 200) =>
  new Response(JSON.stringify({ ok }), { status, headers: { 'Content-Type': 'application/json' } })

Deno.serve(async (req) => {
  if (req.method !== 'POST') return reply(false, 405)

  try {
    const cfg = cashfreeConfig((name) => Deno.env.get(name))
    const raw = await req.text()
    const valid = await verifyCashfreeSignature(
      raw,
      req.headers.get('x-webhook-timestamp') ?? '',
      req.headers.get('x-webhook-signature') ?? '',
      cfg.secretKey,
    )
    if (!valid) {
      console.error('cashfree-webhook: signature does not match')
      return reply(false, 401)
    }

    // Test events and events of other payments on the same Cashfree account are not ours.
    const orderId = JSON.parse(raw)?.data?.order?.order_id
    if (typeof orderId !== 'string') return reply(true)

    const supabase = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!)
    const { data: order, error } = await supabase
      .from('society_orders')
      .select(SIGNUP_ORDER_COLUMNS)
      .eq('provider', 'cashfree')
      .eq('merchant_transaction_id', orderId)
      .maybeSingle()
    if (error) throw error
    if (order) await syncSignupPayment(supabase, cfg, order)
    return reply(true)
  } catch (e) {
    console.error('cashfree-webhook', e)
    return reply(false, 500)
  }
})
