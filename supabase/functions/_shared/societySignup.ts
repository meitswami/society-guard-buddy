// Turns a paid society signup into a society. Called by both the Cashfree webhook and the status page, possibly at the
// same time and more than once, so every insert uses a fixed id or a unique key and repeats are ignored.
import { type CashfreeConfig, fetchCashfreeOrder } from './cashfree.ts'

// deno-lint-ignore no-explicit-any
// eslint-disable-next-line @typescript-eslint/no-explicit-any
type Db = any

export type SignupOrder = { id: string; signup_id: string; merchant_transaction_id: string; amount_inr: number }

export const SIGNUP_ORDER_COLUMNS = 'id, signup_id, merchant_transaction_id, amount_inr'

function makeReferralCode(name: string, societyId: string): string {
  const letters = name
    .trim()
    .toUpperCase()
    .replace(/[^A-Z0-9 ]+/g, '')
    .split(/\s+/)
    .filter(Boolean)
    .slice(0, 2)
    .map((p) => p.slice(0, 4))
    .join('')
    .slice(0, 6)
  const suffix = societyId.replaceAll('-', '').slice(0, 6).toUpperCase()
  return `${letters || 'SOC'}-${suffix}`
}

const FULL_ADMIN_PERMS =
  '{"residents_rw":true,"guards_rw":true,"geofence_rw":true,"finance":true,"fixed_assets":true,"donations":true,"splits":true,"events":true,"meetings":true,"documents":true,"committee":true,"polls":true,"notifications":true,"parking":true,"visitor":true,"delivery":true,"vehicle":true,"blacklist":true,"directory":true,"quick":true,"report":true,"logs":true,"audit":true,"settings":true,"password":true,"biometric":true}'

const SEEDED_ROLES: { role_name: string; slug: string; permissions: string }[] = [
  { role_name: 'Admin', slug: 'admin', permissions: FULL_ADMIN_PERMS },
  {
    role_name: 'Treasurer',
    slug: 'treasurer',
    permissions:
      '{"residents_rw":false,"guards_rw":false,"geofence_rw":false,"finance":true,"fixed_assets":true,"donations":true,"splits":true,"events":true,"meetings":false,"documents":false,"committee":false,"polls":false,"notifications":true,"parking":false,"visitor":false,"delivery":false,"vehicle":false,"blacklist":false,"directory":true,"quick":false,"report":true,"logs":false,"audit":false,"settings":false,"password":true,"biometric":true}',
  },
  {
    role_name: 'President',
    slug: 'president',
    permissions:
      '{"residents_rw":false,"guards_rw":false,"geofence_rw":false,"finance":false,"fixed_assets":false,"donations":false,"splits":false,"events":true,"meetings":true,"documents":true,"committee":true,"polls":true,"notifications":true,"parking":true,"visitor":false,"delivery":false,"vehicle":false,"blacklist":false,"directory":true,"quick":false,"report":true,"logs":true,"audit":true,"settings":false,"password":true,"biometric":true}',
  },
  {
    role_name: 'Vice-President',
    slug: 'vice_president',
    permissions:
      '{"residents_rw":false,"guards_rw":false,"geofence_rw":false,"finance":false,"fixed_assets":false,"donations":false,"splits":false,"events":true,"meetings":true,"documents":true,"committee":true,"polls":true,"notifications":true,"parking":true,"visitor":false,"delivery":false,"vehicle":false,"blacklist":false,"directory":true,"quick":false,"report":true,"logs":true,"audit":false,"settings":false,"password":true,"biometric":true}',
  },
  {
    role_name: 'Secretary',
    slug: 'secretary',
    permissions:
      '{"residents_rw":false,"guards_rw":false,"geofence_rw":false,"finance":false,"fixed_assets":false,"donations":false,"splits":false,"events":true,"meetings":true,"documents":true,"committee":true,"polls":true,"notifications":true,"parking":false,"visitor":false,"delivery":false,"vehicle":false,"blacklist":false,"directory":true,"quick":false,"report":false,"logs":false,"audit":false,"settings":false,"password":true,"biometric":true}',
  },
]

async function must<T>(query: PromiseLike<{ data: T; error: unknown }>): Promise<T> {
  const { data, error } = await query
  if (error) throw error
  return data
}

/**
 * Asks Cashfree for the real state of the order and applies it. Returns the checkout session while the order can still
 * be paid. A failed attempt leaves the order ACTIVE, because the customer can try again.
 */
export async function syncSignupPayment(db: Db, cfg: CashfreeConfig, order: SignupOrder): Promise<string | null> {
  const cf = await fetchCashfreeOrder(cfg, order.merchant_transaction_id)

  if (cf.order_status === 'PAID') {
    if (cf.order_currency !== 'INR' || Number(cf.order_amount) < order.amount_inr) {
      throw new Error(`Order ${cf.order_id}: paid ${cf.order_amount} ${cf.order_currency}, expected ${order.amount_inr} INR`)
    }
    const { payment_session_id: _session, ...payload } = cf
    await must(
      db.from('society_orders').update({ status: 'success', callback_payload: payload, callback_verified: true }).eq('id', order.id),
    )
    await must(db.from('society_signups').update({ status: 'paid' }).eq('id', order.signup_id).neq('status', 'provisioned'))
    try {
      await provisionSociety(db, order)
    } catch (e) {
      // Unique violation: the webhook and the status page did this at the same moment. The second try finds the rows.
      if ((e as { code?: string })?.code !== '23505') throw e
      await provisionSociety(db, order)
    }
    return null
  }

  if (cf.order_status === 'EXPIRED' || cf.order_status === 'TERMINATED') {
    await must(db.from('society_orders').update({ status: 'cancelled' }).eq('id', order.id).neq('status', 'success'))
    await must(db.from('society_signups').update({ status: 'cancelled' }).eq('id', order.signup_id).eq('status', 'pending'))
    return null
  }

  return cf.order_status === 'ACTIVE' ? cf.payment_session_id : null
}

async function provisionSociety(db: Db, order: SignupOrder): Promise<void> {
  const signup = await must<Db>(db.from('society_signups').select('*').eq('id', order.signup_id).single())
  if (signup.status === 'provisioned') return

  const societyId: string = signup.id // the society takes the signup's id, so it can only be created once
  const ignore = { onConflict: 'id', ignoreDuplicates: true }

  await must(
    db.from('societies').upsert(
      {
        id: societyId,
        name: signup.society_name,
        address: signup.address,
        city: signup.city,
        state: signup.state,
        pincode: signup.pincode,
        block_names: signup.block_names,
        total_floors: signup.total_floors,
        flats_per_floor: signup.flats_per_floor,
        flat_series_start: signup.flat_series_start,
        flat_series_end: signup.flat_series_end,
        is_active: true,
        referral_code: makeReferralCode(signup.society_name, societyId),
      },
      ignore,
    ),
  )

  await must(
    db.from('society_roles').upsert(
      SEEDED_ROLES.map((r) => ({
        society_id: societyId,
        role_name: r.role_name,
        slug: r.slug,
        permissions: JSON.parse(r.permissions),
      })),
      { onConflict: 'society_id,role_name', ignoreDuplicates: true },
    ),
  )
  const adminRole = await must<{ id: string }>(
    db.from('society_roles').select('id').eq('society_id', societyId).eq('slug', 'admin').single(),
  )

  await must(
    db.from('admins').upsert(
      {
        id: societyId,
        name: signup.contact_person || 'Administrator',
        admin_id: signup.admin_id,
        password: signup.admin_password,
        society_id: societyId,
        role_id: adminRole.id,
        email: signup.contact_email,
      },
      ignore,
    ),
  )

  if (signup.referral_code_used) await creditReferral(db, order, societyId, signup.referral_code_used)

  await must(db.from('society_signups').update({ status: 'provisioned' }).eq('id', signup.id))
}

/** 10% of the price as wallet credit for both societies. */
async function creditReferral(db: Db, order: SignupOrder, societyId: string, codeUsed: string): Promise<void> {
  const code = codeUsed.trim().toUpperCase()
  const referrer = await must<{ id: string } | null>(
    db.from('societies').select('id').ilike('referral_code', code).neq('id', societyId).maybeSingle(),
  )
  if (!referrer) return
  const credit = Math.round(order.amount_inr * 0.1)
  await must(
    db.from('society_referrals').upsert(
      {
        order_id: order.id,
        referrer_society_id: referrer.id,
        referred_society_id: societyId,
        referral_code_used: code,
        reward_percent: 10,
        referrer_reward_inr: credit,
        referred_reward_inr: credit,
      },
      { onConflict: 'order_id', ignoreDuplicates: true },
    ),
  )
  await must(
    db.from('society_wallet_ledger').upsert(
      [
        { id: order.id, society_id: referrer.id, entry_type: 'credit', amount_inr: credit, source_order_id: order.id, notes: 'Referral reward (10%)' },
        { id: societyId, society_id: societyId, entry_type: 'credit', amount_inr: credit, source_order_id: order.id, notes: 'Welcome offer (10%)' },
      ],
      { onConflict: 'id', ignoreDuplicates: true },
    ),
  )
}
