// paymob-webhook
//
// Server-to-server callback from Paymob after a transaction succeeds or is
// declined. This is the *only* place a card order is ever marked paid/failed
// — the checkout return page (see CheckoutProcessingPage.tsx) only polls the
// order's status; it never trusts its own URL query params.
//
// Required secrets:
//   PAYMOB_HMAC_SECRET — from the dashboard's "HMAC Secret" field
//   SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY — provided automatically
//
// Set this function's URL as both the "Transaction processed callback" and
// the intention's notification_url in the Paymob dashboard / intention
// request. Paymob retries callbacks that don't return 2xx, so this handler
// returns 200 for anything it has fully understood (including "order already
// paid, nothing to do") and a non-2xx only for genuine transient failures.
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'
import { corsHeaders, handleOptions } from '../_shared/cors.ts'
import { verifyPaymobHmac } from '../_shared/paymobHmac.ts'

Deno.serve(async (req) => {
  const preflight = handleOptions(req)
  if (preflight) return preflight

  if (req.method !== 'POST') {
    return new Response('method not allowed', { status: 405, headers: corsHeaders })
  }

  const url = new URL(req.url)
  const hmacParam = url.searchParams.get('hmac')

  let payload: { type?: string; obj?: Record<string, unknown> }
  try {
    payload = await req.json()
  } catch {
    return new Response('invalid json', { status: 400, headers: corsHeaders })
  }

  if (payload.type !== 'TRANSACTION' || !payload.obj) {
    // Paymob also sends other callback types (e.g. token callbacks) to the
    // same URL in some setups; acknowledge and ignore what this store
    // doesn't use rather than erroring.
    return new Response('ignored', { status: 200, headers: corsHeaders })
  }

  const hmacSecret = Deno.env.get('PAYMOB_HMAC_SECRET')
  if (!hmacSecret) {
    console.error('paymob-webhook: PAYMOB_HMAC_SECRET is not set')
    return new Response('not configured', { status: 500, headers: corsHeaders })
  }

  const valid = await verifyPaymobHmac(payload.obj, hmacParam, hmacSecret)
  if (!valid) {
    console.error('paymob-webhook: HMAC verification failed — refusing to process')
    return new Response('invalid signature', { status: 401, headers: corsHeaders })
  }

  const txn = payload.obj as {
    id: number | string
    amount_cents: number
    success: boolean
    pending: boolean
    is_refunded?: boolean
    is_voided?: boolean
    order?: { id?: number; merchant_order_id?: string }
  }

  const orderNumber = txn.order?.merchant_order_id
  if (!orderNumber) {
    console.error('paymob-webhook: callback had no merchant_order_id, cannot correlate', txn.order)
    // Nothing we can do with this callback ever will change — ack it so
    // Paymob stops retrying, but log loudly for manual investigation.
    return new Response('no merchant_order_id', { status: 200, headers: corsHeaders })
  }

  const admin = createClient(Deno.env.get('SUPABASE_URL')!, Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')!)

  const { data: order, error: orderErr } = await admin
    .from('orders')
    .select('id')
    .eq('order_number', orderNumber)
    .single()

  if (orderErr || !order) {
    console.error('paymob-webhook: order not found for', orderNumber, orderErr?.message)
    return new Response('order not found', { status: 200, headers: corsHeaders })
  }

  // Still processing (e.g. mid-3DS) — nothing to record yet.
  if (txn.pending) {
    return new Response('pending, no-op', { status: 200, headers: corsHeaders })
  }

  const gatewayReference = String(txn.id)
  const amount = (txn.amount_cents ?? 0) / 100

  if (txn.success && !txn.is_voided && !txn.is_refunded) {
    const { error } = await admin.rpc('confirm_online_payment', {
      p_order_id: order.id,
      p_amount: amount,
      p_gateway: 'paymob',
      p_gateway_reference: gatewayReference,
      p_raw_payload: txn,
    })
    if (error) {
      console.error('paymob-webhook: confirm_online_payment failed', error.message)
      // A real failure here (not "already paid") should get retried by Paymob.
      return new Response('processing error', { status: 500, headers: corsHeaders })
    }
  } else {
    const { error } = await admin.rpc('fail_online_payment', {
      p_order_id: order.id,
      p_gateway: 'paymob',
      p_gateway_reference: gatewayReference,
      p_raw_payload: txn,
    })
    if (error) {
      console.error('paymob-webhook: fail_online_payment failed', error.message)
      return new Response('processing error', { status: 500, headers: corsHeaders })
    }
  }

  return new Response('ok', { status: 200, headers: corsHeaders })
})
