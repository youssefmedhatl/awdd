// create-paymob-intention
//
// Called from the customer app's checkout when the shopper picks Card. Looks
// the order up server-side (never trusts a client-supplied amount), creates a
// Paymob Intention, and returns the hosted-checkout redirect URL.
//
// Required secrets (set with `supabase secrets set`, never VITE_-prefixed —
// see the README's "Payments" section):
//   PAYMOB_SECRET_KEY        — Intention API auth (Authorization: Token <key>)
//   PAYMOB_PUBLIC_KEY        — used only to build the Unified Checkout URL
//   PAYMOB_CARD_INTEGRATION_ID — the card Integration ID from the dashboard
//   PAYMOB_BASE_URL           — defaults to https://accept.paymob.com (Egypt)
//   CUSTOMER_APP_URL          — base URL of the customer storefront, e.g.
//                               https://shop.example.com — the shopper is sent
//                               back to `${CUSTOMER_APP_URL}/order/<order_number>`,
//                               the same page every other payment method lands
//                               on. That page polls payment_status itself; the
//                               redirect is never treated as proof of payment.
//   SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY — provided automatically by Supabase
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'
import { handleOptions, jsonResponse } from '../_shared/cors.ts'

Deno.serve(async (req) => {
  const preflight = handleOptions(req)
  if (preflight) return preflight

  if (req.method !== 'POST') {
    return jsonResponse({ error: 'method_not_allowed' }, 405)
  }

  let body: { order_id?: string }
  try {
    body = await req.json()
  } catch {
    return jsonResponse({ error: 'invalid_json' }, 400)
  }

  const orderId = body.order_id
  if (!orderId) {
    return jsonResponse({ error: 'order_id_required' }, 400)
  }

  const supabaseUrl = Deno.env.get('SUPABASE_URL')!
  const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!
  const admin = createClient(supabaseUrl, serviceRoleKey)

  // Authoritative order lookup — total, contact info and items all come from
  // the database, never from the request body.
  const { data: order, error: orderErr } = await admin
    .from('orders')
    .select('id, order_number, total, payment_method, payment_status, channel, contact_name, contact_phone, contact_email, shipping_address')
    .eq('id', orderId)
    .single()

  if (orderErr || !order) {
    return jsonResponse({ error: 'order_not_found' }, 404)
  }
  if (order.channel !== 'online') {
    return jsonResponse({ error: 'not_an_online_order' }, 400)
  }
  if (order.payment_method !== 'card') {
    return jsonResponse({ error: 'not_a_card_order' }, 400)
  }
  if (order.payment_status === 'paid') {
    return jsonResponse({ error: 'already_paid' }, 409)
  }

  const { data: items, error: itemsErr } = await admin
    .from('order_items')
    .select('product_name, unit_price, quantity')
    .eq('order_id', orderId)

  if (itemsErr) {
    console.error('create-paymob-intention: failed to load order_items', itemsErr.message)
    return jsonResponse({ error: 'internal_error' }, 500)
  }

  const secretKey = Deno.env.get('PAYMOB_SECRET_KEY')
  const integrationId = Deno.env.get('PAYMOB_CARD_INTEGRATION_ID')
  const publicKey = Deno.env.get('PAYMOB_PUBLIC_KEY')
  const baseUrl = Deno.env.get('PAYMOB_BASE_URL') || 'https://accept.paymob.com'
  const customerAppUrl = Deno.env.get('CUSTOMER_APP_URL')
  const redirectionUrl = customerAppUrl
    ? `${customerAppUrl.replace(/\/$/, '')}/order/${encodeURIComponent(order.order_number)}`
    : undefined
  // The webhook URL is this project's own Edge Function — derived from
  // SUPABASE_URL so it never has to be set separately per environment.
  const notificationUrl = `${supabaseUrl}/functions/v1/paymob-webhook`

  if (!secretKey || !integrationId || !publicKey) {
    console.error('create-paymob-intention: missing PAYMOB_SECRET_KEY / PAYMOB_CARD_INTEGRATION_ID / PAYMOB_PUBLIC_KEY secret')
    return jsonResponse({ error: 'payment_not_configured' }, 500)
  }

  const amountCents = Math.round(Number(order.total) * 100)
  if (!Number.isFinite(amountCents) || amountCents <= 0) {
    return jsonResponse({ error: 'invalid_amount' }, 400)
  }

  const addr = (order.shipping_address ?? {}) as Record<string, string | null>
  // Paymob's billing_data requires every field to be present; "NA" is the
  // commonly documented placeholder for ones this store doesn't collect
  // (e.g. a pickup order has no shipping address at all).
  const billingData = {
    first_name: (order.contact_name || 'NA').split(' ')[0] || 'NA',
    last_name: (order.contact_name || 'NA').split(' ').slice(1).join(' ') || 'NA',
    phone_number: order.contact_phone || 'NA',
    email: order.contact_email || 'na@example.com',
    street: addr.line1 || 'NA',
    building: 'NA',
    apartment: 'NA',
    floor: 'NA',
    city: addr.city || 'Cairo',
    state: addr.governorate || 'Cairo',
    country: 'EGY',
    postal_code: 'NA',
  }

  const paymobItems = (items ?? []).map((i) => ({
    name: String(i.product_name).slice(0, 255),
    amount: Math.round(Number(i.unit_price) * 100),
    quantity: i.quantity,
  }))

  let intentionRes: Response
  try {
    intentionRes = await fetch(`${baseUrl}/v1/intention/`, {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        Authorization: `Token ${secretKey}`,
      },
      body: JSON.stringify({
        amount: amountCents,
        currency: 'EGP',
        payment_methods: [Number(integrationId) || integrationId],
        items: paymobItems,
        billing_data: billingData,
        special_reference: order.order_number,
        notification_url: notificationUrl,
        redirection_url: redirectionUrl || undefined,
        extras: { order_id: order.id },
      }),
    })
  } catch (e) {
    console.error('create-paymob-intention: network error calling Paymob', e)
    return jsonResponse({ error: 'gateway_unreachable' }, 502)
  }

  const intentionBody = await intentionRes.json().catch(() => null)

  if (!intentionRes.ok || !intentionBody?.client_secret) {
    // Log Paymob's own error detail server-side only — never forward it
    // verbatim to the browser, it can include account configuration hints.
    console.error('create-paymob-intention: Paymob rejected the intention', intentionRes.status, intentionBody)
    return jsonResponse({ error: 'gateway_rejected_request' }, 502)
  }

  const { error: rpcErr } = await admin.rpc('record_paymob_intention', {
    p_order_id: order.id,
    p_intention_id: String(intentionBody.id ?? intentionBody.intention_order_id ?? ''),
    p_amount: order.total,
    p_raw_payload: intentionBody,
  })
  if (rpcErr) {
    // The intention was created at Paymob regardless — don't fail the
    // checkout over a bookkeeping write; the webhook will still confirm
    // payment once the shopper pays.
    console.error('create-paymob-intention: record_paymob_intention failed', rpcErr.message)
  }

  // Paymob's Unified Checkout: a hosted page keyed by public key + intention
  // client secret. Verify this exact URL shape against your dashboard/docs
  // before going live — see the README's sandbox-to-live checklist.
  const redirectUrl = `${baseUrl}/unifiedcheckout/?publicKey=${encodeURIComponent(publicKey)}&clientSecret=${encodeURIComponent(intentionBody.client_secret)}`

  return jsonResponse({ redirect_url: redirectUrl, order_number: order.order_number })
})
