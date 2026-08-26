// Shared CORS headers. Both storefronts call these functions directly from
// the browser (create-paymob-intention from checkout, paymob-refund from the
// admin app), so both need a permissive CORS response. paymob-webhook is
// server-to-server (Paymob never sends an Origin header worth restricting on)
// but returning the same headers is harmless.
export const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
  'Access-Control-Allow-Methods': 'POST, OPTIONS',
}

export function handleOptions(req: Request): Response | null {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders })
  }
  return null
}

export function jsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  })
}
