# Cashfree payments (new society signup)

A new society pays ₹8,500 on `/society-signup`. This is the only online payment in the app.

1. `cashfree-init-order` saves the signup and creates an order at Cashfree.
2. The web page or the mobile app opens `/society-signup/pay`, which starts Cashfree's checkout. The mobile app opens the
   same page in an in-app browser, because Cashfree only allows checkout from an approved website.
   Store builds hide the signup (docs/mobile/PLAY-STORE-RELEASE.md), so there it happens on the website only.
3. After payment, Cashfree calls `cashfree-webhook` and sends the customer to `/society-signup/status`.
4. The webhook and the status page each ask Cashfree for the real state of the order. When it is `PAID`, the society, its
   roles and its admin are created, once.

## Keys

| Edge Function secret | Value |
|---|---|
| `CASHFREE_APP_ID` | App ID (client ID) |
| `CASHFREE_SECRET_KEY` | Secret key (client secret) |

Test keys use Cashfree's test environment and live keys take real money; the functions tell them apart by the keys.
Never put the secret key in the web or mobile app, in GitHub or in a chat.

```bash
K=/var/www/kutumbika/backend/deploy/supabase/kutumbika-supabase.sh
sudo bash $K update-functions   # new function code, after the web deploy has run
sudo bash $K secrets            # Enter skips a value and keeps it as it is
```

## Setup

1. **Approve the website** (live mode): Payment Gateway → Developers → Whitelisting → add `https://kutumbika.brandzaha.in`.
   Cashfree checks that the site has contact, terms, and refund and cancellation pages, and shows prices in INR.
2. **Test keys:** click **Switch to Test**, then Payment Gateway → Developers → API Keys. Enter them with `secrets`.
3. **Test payment:** sign up a society and pay with Cashfree's test details. The status page must say that the society was
   created. Try a failed payment as well, then pay again from the status page. Delete the test society afterwards.
4. **Live keys:** switch back to live mode, create the keys there and enter them with `secrets`. While test keys are set,
   a signup costs nothing, so do this right after the test.

No webhook has to be added in the dashboard: each order carries the webhook address, built from `SUPABASE_PUBLIC_URL`.

## When something is wrong

- Logs: `cd /opt/kutumbika-supabase && sudo docker compose logs --tail 100 functions`
- A signup with status `paid` has paid, but its society could not be created; the log says why. After fixing the cause,
  opening the customer's status page again finishes it.
- Refunds are made in the Cashfree dashboard. The app does not follow them, so disable the society by hand.
