# BinsHomeTech customer app

This Flutter app reads appliance products from the Supabase `products` table.
It supports customer authentication, product search and categories, model and
description display, cart checkout, delivery details, and order status.

## Supabase setup

1. Open the Supabase Dashboard for the project.
2. Open **SQL Editor** and run [`supabase_delivery.sql`](supabase_delivery.sql).
    The script adds the PayMongo fields to the existing `payments` table,
    backfills orders with saved checkout sessions, and installs a trigger that
    decreases stock once when trusted payment confirmation marks an order paid.
    It creates a read-only function that returns aggregate sold quantities
    from paid orders for the product cards without exposing customer order data,
    schedules pending payment attempts older than 24 hours to become
    `expired`, preserving their records, enables realtime updates for orders,
    creates the realtime `support_messages` table with customer/admin row-level
    security, and seeds the editable municipality delivery rates.
3. Add or verify product rows in `products`, especially `model`, `category`,
   `description`, `image_url`, `price`, and `stock`. The app also accepts the
   legacy `model_name` column when `model` is empty.
4. Make sure product image URLs are public or accessible to signed-in users.

For a database that has already run the setup script, apply only the
`get_product_sold_counts` function block from the updated
[`supabase_delivery.sql`](supabase_delivery.sql) in the SQL Editor to enable
the product sold totals. Do not rerun the full script just for this function.

Orders and payment records start as `pending`. Only a correctly signed LIVE
PayMongo webhook changes an order to `paid`; the return endpoint only redirects
the customer and never confirms payment. Failed LIVE webhook events mark the
attempt failed without changing an already-paid order. The checkout function
checks PayMongo's LIVE-mode response before displaying a QR code.

## PayMongo payment setup

1. For a new database, run [`supabase_delivery.sql`](supabase_delivery.sql) once.
     For an existing database, do not rerun the full setup script just for payment
     retries. First check that no order has multiple `creating` or `pending`
     payments, then apply only this additive guard in the SQL Editor:

     ```sql
     create unique index if not exists payments_one_active_attempt_per_order_idx
         on public.payments(order_id)
         where status in ('creating', 'pending');
     ```

2. In the PayMongo LIVE dashboard, enable QR Ph for the LIVE account, then
    create a LIVE webhook for
    `https://<project-ref>.supabase.co/functions/v1/paymongo-webhook`. Enable
    `payment.paid`, `payment.failed`, `checkout_session.payment.paid`, and
    `checkout_session.payment.failed` for the webhook endpoint.
3. Set `PAYMONGO_SECRET_KEY` to the LIVE secret key and
    `PAYMONGO_WEBHOOK_SECRET` to the signing secret for that LIVE webhook using
    Supabase Edge Function secrets:

    ```sh
    supabase secrets set PAYMONGO_SECRET_KEY=<paymongo-secret-key> PAYMONGO_WEBHOOK_SECRET=<paymongo-webhook-signing-secret>
    ```

    Replace the placeholders in your local terminal; do not commit them. Keep
    both PayMongo secrets in Supabase only, never Flutter or source code. The
    checkout rejects PayMongo responses that are not LIVE, and the webhook
    rejects test-mode events.
4. The checkout uses an HTTPS Supabase return endpoint, which redirects to the
    registered `appliancesuser://payment/...` app URI on mobile. For local
    Flutter Web testing, the checkout carries the current `localhost` origin
    through the return endpoint. For a deployed web app, set
    `PAYMONGO_WEB_RETURN_URL` to its HTTPS origin, for example:

    ```sh
    supabase secrets set PAYMONGO_WEB_RETURN_URL=https://your-web-app.example.com
    ```

5. Deploy the Edge Functions after the unique index is in place and whenever
    checkout/payment function code changes:
    `supabase functions deploy paymongo-checkout`,
    `supabase functions deploy paymongo-webhook`, and
    `supabase functions deploy paymongo-return`. The Flutter app uses
    `paymongo-checkout` and QR Ph. The unused
`create-paymongo-checkout` route is disabled in `supabase/config.toml`; do not
    deploy it. Payment retries reuse the same order and the index blocks more
    than one active payment attempt per order. Review any existing duplicates
    before applying the index; no payment history is deleted automatically.
    Rebuild and reinstall the mobile app so its Android/iOS URI registration is
    active.

## Delivery fee setup

The schema script creates `delivery_rates` and seeds the current Bohol rates
without overwriting existing rates. For a database that has already run the
setup script, apply the delivery-rate section from the updated
[`supabase_delivery.sql`](supabase_delivery.sql) in the SQL Editor. That section
adds `orders.delivery_municipality` and `orders.delivery_fee`, creates/seeds
`delivery_rates`, and installs its read/admin policies. The admin policy expects
the signed-in administrator's trusted `app_metadata.role` to be `admin`;
Supabase Dashboard database owners can also edit the table directly.

For delivery-fee promotions, run the admin app's
[`delivery_promotions.sql`](../../appliances/delivery_promotions.sql) migration
in this same Supabase project after `delivery_rates` exists. The customer app
reads `public.effective_delivery_rates`, which applies active promotions in
the database; checkout saves its returned effective fee in
`orders.delivery_fee`. The migration grants `anon` and `authenticated` read
access to the view and its underlying delivery-rate and promotion tables.
Because the view uses `security_invoker`, keep those underlying table grants
and row-level-security policies in place. If PostgREST reports a permission or
missing-relation error, verify the migration was applied to this project's
database and that the view is exposed through the `public` schema; do not put
service-role credentials in the customer app.

The Messages tab uses `support_messages` for one live support conversation per
customer. Customer messages show **Sent** until staff marks them read, then
update to **Seen** in realtime. Staff must use an authenticated account whose
trusted `app_metadata.role` is `admin` to read conversations, send replies, and
set `read_at` on customer messages they have read. This customer app does not
include the staff inbox, so the staff client must update `read_at` when opening
customer messages. For an existing database, apply the support-chat section
from the updated [`supabase_delivery.sql`](supabase_delivery.sql) in the SQL
Editor to add the read-status column and policies.

## Customer notifications

Run the notification section in [`supabase_delivery.sql`](supabase_delivery.sql)
in the Supabase SQL Editor. It creates a private realtime notification inbox,
automatically notifies customers when their payment is confirmed or an order
enters processing, shipped, or delivered status, and allows admins to publish
store announcements from the notification screen. Admin accounts need the
trusted `app_metadata.role` value `admin`. Notifications are in-app only; push
alerts require a Firebase project and mobile push configuration, which this
project does not currently have.

Checkout reads the selected municipality's current rate. The payment Edge
Function saves the municipality and fee on the order and charges the product
subtotal plus that saved fee. A rate edit applies before an order's first
payment attempt; regenerating a QR for the same order keeps its saved fee.
Deploy the updated `paymongo-checkout` function after applying the schema
changes.

If a successful checkout still shows as pending, check the webhook delivery
result in PayMongo and the `paymongo-webhook` function logs. The webhook signing
secret must match the secret for that exact PayMongo webhook endpoint.

## Getting Started

This project is a starting point for a Flutter application.

A few resources to get you started if this is your first Flutter project:

- [Learn Flutter](https://docs.flutter.dev/get-started/learn-flutter)
- [Write your first Flutter app](https://docs.flutter.dev/get-started/codelab)
- [Flutter learning resources](https://docs.flutter.dev/reference/learning-resources)

For help getting started with Flutter development, view the
[online documentation](https://docs.flutter.dev/), which offers tutorials,
samples, guidance on mobile development, and a full API reference.
