// HMAC verification for Paymob transaction callbacks.
//
// Field order and algorithm come from Paymob's own "HMAC Calculation" docs
// (https://developers.paymob.com/paymob-docs/developers/webhook-callbacks-and-hmac):
// concatenate the *values* of these fields, in exactly this order, from the
// transaction object Paymob sends (the `obj` in `{ type: "TRANSACTION", obj }`),
// then HMAC-SHA512 the resulting string with your HMAC secret and compare the
// lowercase hex digest against the `hmac` query-string parameter Paymob
// appends to the callback URL.
//
// This list has been stable across Paymob's Egypt/KSA/UAE/Oman docs for
// years, but Paymob's dashboard shows the exact live payload shape for your
// account — worth a side-by-side check against a real sandbox callback
// before flipping to production.
const HMAC_FIELDS = [
  'amount_cents',
  'created_at',
  'currency',
  'error_occured',
  'has_parent_transaction',
  'id',
  'integration_id',
  'is_3d_secure',
  'is_auth',
  'is_capture',
  'is_refunded',
  'is_standalone_payment',
  'is_voided',
  'order.id',
  'owner',
  'pending',
  'source_data.pan',
  'source_data.sub_type',
  'source_data.type',
  'success',
] as const

// The transaction object's exact shape varies by payment method (card fields
// differ from wallet fields, etc.) — typed loosely on purpose as a nested
// record rather than `any`, since every field this module reads is accessed
// through getPath() by dotted string path, not by static property name.
type JsonRecord = Record<string, unknown>

function getPath(obj: JsonRecord, path: string): unknown {
  return path.split('.').reduce<unknown>((acc, key) => {
    if (acc == null || typeof acc !== 'object') return undefined
    return (acc as JsonRecord)[key]
  }, obj)
}

export function buildHmacString(transaction: JsonRecord): string {
  return HMAC_FIELDS.map((field) => {
    const v = getPath(transaction, field)
    return v === null || v === undefined ? '' : String(v)
  }).join('')
}

async function hmacSha512Hex(message: string, secret: string): Promise<string> {
  const key = await crypto.subtle.importKey(
    'raw',
    new TextEncoder().encode(secret),
    { name: 'HMAC', hash: 'SHA-512' },
    false,
    ['sign']
  )
  const sig = await crypto.subtle.sign('HMAC', key, new TextEncoder().encode(message))
  return Array.from(new Uint8Array(sig))
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('')
}

/** Verifies a Paymob transaction callback's HMAC. Constant-time-ish compare via string equality on a fixed-length hex digest. */
export async function verifyPaymobHmac(
  transaction: JsonRecord,
  receivedHmac: string | null,
  secret: string
): Promise<boolean> {
  if (!receivedHmac) return false
  const computed = await hmacSha512Hex(buildHmacString(transaction), secret)
  return computed.toLowerCase() === receivedHmac.toLowerCase()
}
