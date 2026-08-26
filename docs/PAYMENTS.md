# Payments — Card (Paymob) & InstaPay

This project takes four payment methods on checkout: `cash`,
`cash_on_delivery` (both unchanged from before), `card` (Visa/Mastercard via
Paymob), and `instapay` (a manual-confirmation bank transfer). This doc
covers the two new ones: what to configure, how to go live, and how the
InstaPay side works day-to-day for whoever runs the store.

Related reading: `supabase/migrations/0031_online_payments.sql` has a long
header comment explaining the design decisions (why `payment_status` gained
new values instead of being renamed, why InstaPay proof submission happens
inside `create_online_order` instead of a separate insert, why there's a new
anon-callable `get_order_payment_status` RPC). Read that before changing any
of the payment RPCs — the reasoning is there, not repeated here.

## Architecture in one paragraph

There is still no backend server — only Supabase (Postgres + RLS) and the
two static frontends. Card payments add three **Supabase Edge Functions**
(`supabase/functions/`) as the only server-side code in the project:
`create-paymob-intention` (customer app calls this to start a card payment),
`paymob-webhook` (Paymob calls this to report success/failure — the only
place a card order is ever actually marked paid), and `paymob-refund` (admin
app calls this to refund a card payment). InstaPay needs no Edge Function at
all — it's a fully manual flow: the customer submits a claimed transfer
reference (+ optional screenshot) at checkout, and a staff member checks the
store's actual InstaPay/bank account and clicks Verify or Reject in the
order detail page.

## Secrets to set

Set these with the Supabase CLI against your project — **never** put any of
them in a `.env` file or a `VITE_`-prefixed variable, since those ship to the
browser:

```bash
supabase secrets set \
  PAYMOB_SECRET_KEY=sk_... \
  PAYMOB_PUBLIC_KEY=pk_... \
  PAYMOB_API_KEY=... \
  PAYMOB_HMAC_SECRET=... \
  PAYMOB_CARD_INTEGRATION_ID=... \
  CUSTOMER_APP_URL=https://shop.example.com
```

Where each one comes from, in the Paymob dashboard:

| Secret | Where it's from | Used by |
|---|---|---|
| `PAYMOB_SECRET_KEY` | Developers → Payment Integrations → API Keys ("Secret Key") | `create-paymob-intention` — authenticates the Intention API call |
| `PAYMOB_PUBLIC_KEY` | Same page ("Public Key") | `create-paymob-intention` — embedded in the hosted-checkout redirect URL (this one is *meant* to be public-facing, same idea as a Stripe publishable key) |
| `PAYMOB_API_KEY` | Settings → Account Info ("API Key") — this is a **different key** from the Secret Key above, used by Paymob's older Accept API | `paymob-refund` — exchanged for a short-lived auth token to call the refund endpoint |
| `PAYMOB_HMAC_SECRET` | Developers → Payment Integrations → "HMAC Secret" | `paymob-webhook` — verifies every callback is genuinely from Paymob before trusting it |
| `PAYMOB_CARD_INTEGRATION_ID` | Developers → Payment Integrations → your card integration's ID | `create-paymob-intention` — tells Paymob which integration (currency, methods) to use |
| `CUSTOMER_APP_URL` | Your own deployed storefront URL, no trailing slash | `create-paymob-intention` — builds the per-order return URL (`{CUSTOMER_APP_URL}/order/{order_number}`) |

`SUPABASE_URL` and `SUPABASE_SERVICE_ROLE_KEY` don't need setting — Supabase
provides them to every Edge Function automatically.

## Deploying the Edge Functions

```bash
supabase functions deploy create-paymob-intention
supabase functions deploy paymob-webhook --no-verify-jwt
supabase functions deploy paymob-refund
```

`paymob-webhook` needs `--no-verify-jwt` — Paymob calls it directly with no
Supabase auth header at all, so the function does its own verification (the
HMAC check) instead of relying on Supabase's JWT gate. The other two are
called by the storefront/admin apps using the normal Supabase client, which
attaches a JWT automatically (or none, for a guest checkout — both
`create-paymob-intention` and the anon `get_order_payment_status` RPC are
designed to work without one).

After deploying, copy the `paymob-webhook` function's URL from
`supabase functions list` and set it as the **"Transaction processed
callback"** URL in the Paymob dashboard (Developers → Payment Integrations →
your integration → Callbacks). `create-paymob-intention` also sends this
same URL as `notification_url` on every intention it creates, so both paths
point at the same place.

## Sandbox → live

1. Everything above works identically in test mode — Paymob's dashboard has
   a toggle between "Test" and "Live" API keys/integration IDs; just use the
   test ones while developing.
2. Test cards: Paymob's docs list a handful of always-succeed /
   always-decline test card numbers for their sandbox — check
   Developers → Testing in the dashboard for the current list (these change
   occasionally, so this doc doesn't hardcode them).
3. Before flipping to live: replace all five `PAYMOB_*` secrets with your
   live values, confirm `PAYMOB_CARD_INTEGRATION_ID` is your **live**
   integration's ID (not the test one), and place one real low-value order
   to confirm the webhook actually reaches `paymob-webhook` and the order
   flips to `paid` (check `payment_transactions` for the row, and the
   order's timeline for a payment-status-changed event).
4. `PAYMOB_BASE_URL` defaults to `https://accept.paymob.com` (Egypt). Only
   set it explicitly if Paymob ever asks you to use a different regional
   endpoint.

## The InstaPay flow, operationally

For whoever runs the store day-to-day, no engineering involved:

1. The **InstaPay handle and instructions shown at checkout** live in the
   `settings` table under the key `instapay` (same mechanism as the
   existing `shipping` setting) — `handle`, `account_name`,
   `confirmation_window_hours`, and bilingual `instructions_en`/
   `instructions_ar`. Update that row's `value` JSON directly (SQL editor,
   or a future Settings-tab UI) to change the number customers send to or
   the "we usually confirm within N hours" message.
2. When a customer pays by InstaPay, their order shows up in **Orders**
   with payment status **"Awaiting Verification"** — filter the Orders page
   by that payment status to see all of them at a glance.
3. Open the order. The **Payment** section shows the transfer reference the
   customer typed in and, if they uploaded one, a link to their screenshot.
   Go check the store's actual InstaPay app or bank account for a matching
   transfer.
4. If it matches: click **Verify**. The order is marked paid, the stock it's
   holding is committed (no longer just reserved), and it moves to
   "Confirmed" so it enters the normal fulfilment queue.
5. If it doesn't match, or nothing came through: click **Reject** (with an
   optional reason). The reserved stock is released back to the shelf. The
   customer would need to place a new order to try again — there's no
   "resubmit a proof on the same order" flow in this version (see
   Known limitations below).

## Known limitations / deliberate scope cuts

These were conscious trade-offs made while building this, not oversights:

- **No InstaPay resubmission.** A rejected InstaPay order can't have a
  second proof attached — the customer places a new order. Revisit if
  false-rejections turn out to be common in practice.
- **A failed/declined card payment empties the cart.** The order itself
  survives (with `payment_status = 'failed'`) and the confirmation page
  offers a **Retry Payment** button that creates a fresh Paymob intention
  for the *same* order, but the original cart contents aren't restored for
  editing — a customer who wants to change what they're buying has to
  re-add items and place a new order instead.
- **No automatic reservation cleanup for abandoned card checkouts.** If a
  customer starts a card payment and simply never returns, the order sits
  at `payment_status = 'unpaid'`/`'processing'` holding its stock
  reservation indefinitely. Staff can cancel it manually
  (`cancel_order`, same as any stuck cash order) — there's no cron job
  auto-expiring these yet.
- **`get_order_payment_status`** (the anon RPC the confirmation page polls
  after a Paymob redirect) intentionally returns almost nothing —
  `order_number`, `status`, `payment_status`, `payment_method`, `total`,
  `channel`. It exists specifically because a guest checkout has no
  `auth.uid()` for `orders` RLS to key off after bouncing back from
  Paymob's hosted checkout domain. It is not a general-purpose "look up any
  order by number" endpoint — it deliberately can't be used to find a
  customer's name, phone, address, or items.
- **Verifying an InstaPay payment or refunding a card payment requires only
  `is_staff()`** (any staff role — cashier, stock, viewer, manager, owner),
  the same trust level the existing `complete_order`/`cancel_order` already
  use. If you want refunds/verification restricted to managers and owners
  only, that's a narrower check to add in
  `verify_instapay_submission`/`reject_instapay_submission` (DB) and
  `paymob-refund` (Edge Function) — it wasn't added here to match the
  existing precedent rather than introduce a new, inconsistent permission
  tier.

## Deviations from the original spec

For completeness, here's everywhere this implementation diverged from the
original task description, and why (each is also called out inline in
`0031_online_payments.sql`'s header comment):

- **`payment_status` values.** The spec assumed
  `pending`/`processing`/`paid`/`failed`/`pending_verification`/`refunded`.
  The actual codebase already had `unpaid`/`paid`/`partially_refunded`/
  `refunded`. Renaming `unpaid` to `pending` would have touched every
  existing report, filter, and badge in the admin app for no functional
  gain, so this migration **adds** `processing`, `failed`, and
  `pending_verification` alongside the originals instead of replacing them.
- **`order_status` reuse instead of a new "pending_verification" order
  status.** The spec said "order goes to a pending_verification state" —
  that's implemented as a *payment_status*, not an *order_status*. Online
  orders already had an unused `confirmed` order_status; a prepaid order
  (card paid, or InstaPay verified) now legitimately reaches it once
  payment clears, which is a new but purely additive use of an existing
  value.
- **InstaPay proof submission via `create_online_order`, not a separate
  customer-owned `instapay_submissions` insert.** A guest checkout has no
  `auth.uid()`, so a "customers can insert their own" RLS policy could never
  actually be satisfied by a guest. The proof is submitted inside the same
  trusted, already-guest-aware `create_online_order` call instead.
- **A new anon RPC, `get_order_payment_status`.** Not asked for explicitly,
  but required to make the explicitly-requested "poll the order until
  paid/failed" behaviour actually work for a guest bouncing back from
  Paymob's external checkout domain — see the limitations section above for
  exactly what it does and doesn't expose.
- **Edge Functions live under `admin/supabase/functions/`**, not a
  repo-root `supabase/functions/` — `admin/supabase/` is already this
  project's canonical Supabase directory (that's where every migration
  lives), and `customer` has no `supabase/` directory of its own since both
  apps share one Supabase project.
