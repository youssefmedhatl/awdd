// paymob-refund
//
// Called from the admin app's order detail page. Verifies the caller is
// staff using their own JWT (never trusts the client's say-so), then uses the
// legacy Accept API's two-step auth (API key -> short-lived auth token) to
// call the refund endpoint, and only records the refund in our own DB once
// Paymob itself confirms it.
//
// Required secrets:
//   PAYMOB_API_KEY   — dashboard "API Key" (different from the Intention
//                       API's Secret Key — this one is for the auth-token
//                       exchange used by the older Accept management APIs,
//                       which is still where refund/void live)
//   PAYMOB_BASE_URL  — defaults to https://accept.paymob.com
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'
import { handleOptions, jsonResponse } from '../_shared/cors.ts'

Deno.serve(async (req) => {
  const preflight = handleOptions(req)
  if (preflight) return preflight

  if (req.method !== 'POST') {
    return jsonResponse({ error: 'method_not_allowed' }, 405)
  }

  const authHeader = req.headers.get('Authorization')
  if (!authHeader) {
    return jsonResponse({ error: 'not_authorised' }, 401)
  }

  const supabaseUrl = Deno.env.get('SUPABASE_URL')!
  const anonKey = Deno.env.get('SUPABASE_ANON_KEY')!
  const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!

  // Authenticated as the caller — used only to check is_staff() under their
  // own RLS context, never for the privileged writes below.
  const userClient = createClient(supabaseUrl, anonKey, {
    global: { headers: { Authorization: authHeader } },
  })
  const { data: isStaff, error: staffErr } = await userClient.rpc('is_staff')
  if (staffErr || !isStaff) {
    return jsonResponse({ error: 'not_authorised' }, 403)
  }

  let body: { order_id?: string; amount?: number }
  try {
    body = await req.json()
  } catch {
    return jsonResponse({ error: 'invalid_json' }, 400)
  }
  if (!body.order_id) {
    return jsonResponse({ error: 'order_id_required' }, 400)
  }

  const admin = createClient(supabaseUrl, serviceRoleKey)

  const { data: order, error: orderErr } = await admin
    .from('orders')
    .select('id, total, amount_refunded, payment_method')
    .eq('id', body.order_id)
    .single()
  if (orderErr || !order) {
    return jsonResponse({ error: 'order_not_found' }, 404)
  }
  if (order.payment_method !== 'card') {
    return jsonResponse({ error: 'not_a_card_order' }, 400)
  }

  const remaining = Number(order.total) - Number(order.amount_refunded || 0)
  const amount = body.amount != null ? Number(body.amount) : remaining
  if (!Number.isFinite(amount) || amount <= 0 || amount > remaining + 0.005) {
    return jsonResponse({ error: 'invalid_refund_amount' }, 400)
  }

  // The refund API needs Paymob's own transaction_id for the successful
  // charge, not our order id or the intention id — pull it from the paid
  // payment_transactions row the webhook wrote.
  const { data: txn, error: txnErr } = await admin
    .from('payment_transactions')
    .select('gateway_reference')
    .eq('order_id', order.id)
    .eq('gateway', 'paymob')
    .eq('status', 'paid')
    .order('created_at', { ascending: false })
    .limit(1)
    .single()
  if (txnErr || !txn?.gateway_reference) {
    return jsonResponse({ error: 'no_paid_transaction_found' }, 404)
  }

  const apiKey = Deno.env.get('PAYMOB_API_KEY')
  const baseUrl = Deno.env.get('PAYMOB_BASE_URL') || 'https://accept.paymob.com'
  if (!apiKey) {
    console.error('paymob-refund: PAYMOB_API_KEY is not set')
    return jsonResponse({ error: 'payment_not_configured' }, 500)
  }

  // Step 1: exchange the API key for a short-lived auth token.
  let authToken: string
  try {
    const authRes = await fetch(`${baseUrl}/api/auth/tokens`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ api_key: apiKey }),
    })
    const authBody = await authRes.json().catch(() => null)
    if (!authRes.ok || !authBody?.token) {
      console.error('paymob-refund: auth token exchange failed', authRes.status, authBody)
      return jsonResponse({ error: 'gateway_auth_failed' }, 502)
    }
    authToken = authBody.token
  } catch (e) {
    console.error('paymob-refund: network error during auth', e)
    return jsonResponse({ error: 'gateway_unreachable' }, 502)
  }

  // Step 2: refund.
  let refundBody: Record<string, unknown> | null
  try {
    const refundRes = await fetch(`${baseUrl}/api/acceptance/void_refund/refund`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({
        auth_token: authToken,
        transaction_id: txn.gateway_reference,
        amount_cents: Math.round(amount * 100),
      }),
    })
    refundBody = await refundRes.json().catch(() => null)
    if (!refundRes.ok || refundBody?.success === false) {
      console.error('paymob-refund: Paymob rejected the refund', refundRes.status, refundBody)
      return jsonResponse({ error: 'gateway_rejected_refund' }, 502)
    }
  } catch (e) {
    console.error('paymob-refund: network error during refund', e)
    return jsonResponse({ error: 'gateway_unreachable' }, 502)
  }

  const { data: updatedOrder, error: rpcErr } = await admin.rpc('record_paymob_refund', {
    p_order_id: order.id,
    p_amount: amount,
    p_gateway_reference: String(refundBody?.id ?? txn.gateway_reference),
    p_raw_payload: refundBody,
  })
  if (rpcErr) {
    // Paymob has already refunded the money at this point — this is now a
    // bookkeeping mismatch that needs a human, not a silent failure.
    console.error('paymob-refund: refund succeeded at Paymob but record_paymob_refund failed', rpcErr.message)
    return jsonResponse({ error: 'refund_recorded_partially', detail: rpcErr.message }, 500)
  }

  return jsonResponse({ order: updatedOrder })
})
