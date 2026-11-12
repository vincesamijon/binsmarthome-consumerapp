import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

function json(body: Record<string, unknown>, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

function constantTimeEqual(left: string, right: string): boolean {
  if (left.length !== right.length) return false;
  let difference = 0;
  for (let index = 0; index < left.length; index++) {
    difference |= left.charCodeAt(index) ^ right.charCodeAt(index);
  }
  return difference === 0;
}

async function verifySignature(
  rawBody: string,
  header: string | null,
  secret: string,
  liveMode: boolean,
): Promise<boolean> {
  if (!header) return false;

  const values = Object.fromEntries(
    header.split(",").map((part) => {
      const separator = part.indexOf("=");
      return separator < 0
        ? [part.trim(), ""]
        : [part.slice(0, separator).trim(), part.slice(separator + 1).trim()];
    }),
  );
  const timestamp = values.t;
  const receivedSignature = liveMode ? values.li : values.te;
  if (!timestamp || !receivedSignature) return false;

  const key = await crypto.subtle.importKey(
    "raw",
    new TextEncoder().encode(secret),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signature = new Uint8Array(
    await crypto.subtle.sign(
      "HMAC",
      key,
      new TextEncoder().encode(`${timestamp}.${rawBody}`),
    ),
  );
  const expectedSignature = Array.from(signature)
    .map((byte) => byte.toString(16).padStart(2, "0"))
    .join("");

  return constantTimeEqual(receivedSignature.toLowerCase(), expectedSignature);
}

Deno.serve(async (request: Request) => {
  if (request.method !== "POST") return json({ error: "Method not allowed." }, 405);

  const webhookSecret = Deno.env.get("PAYMONGO_WEBHOOK_SECRET");
  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!webhookSecret || !supabaseUrl || !serviceRoleKey) {
    console.error("PayMongo webhook configuration is missing.");
    return json({ error: "Webhook is not configured." }, 500);
  }

  const rawBody = await request.text();
  let event: Record<string, any>;
  try {
    event = JSON.parse(rawBody);
  } catch {
    return json({ error: "Invalid JSON payload." }, 400);
  }

  const eventData = event?.data;
  const legacyAttributes = eventData?.attributes;
  const eventType = eventData?.attributes?.type ?? legacyAttributes?.type ?? eventData?.type;
  const isLiveMode = (eventData?.livemode ?? legacyAttributes?.livemode) === true;
  if (!isLiveMode) return json({ error: "Only LIVE PayMongo events are accepted." }, 400);
  const validSignature = await verifySignature(
    rawBody,
    request.headers.get("Paymongo-Signature"),
    webhookSecret,
    isLiveMode,
  );
  if (!validSignature) return json({ error: "Invalid webhook signature." }, 401);

  const paidEvent = eventType === "checkout_session.payment.paid" || eventType === "payment.paid";
  const failedEvent = eventType === "checkout_session.payment.failed" || eventType === "payment.failed";
  if (!paidEvent && !failedEvent) {
    return json({ received: true, ignored: true });
  }
  const eventResource = eventData?.attributes?.data ?? eventData?.data ?? legacyAttributes?.data;
  let checkoutSessionId: string | null = null;
  let paymentIntentId: string | null = null;
  let paidPaymentId: string | null = null;
  let providerAmountCentavos: number | null = null;
  let recordedPaymentAmount: number | null = null;
  let order: Record<string, any> | null = null;

  const admin = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  if (eventType === "checkout_session.payment.paid" || eventType === "checkout_session.payment.failed") {
    checkoutSessionId = eventResource?.id;
    if (!checkoutSessionId) return json({ error: "Checkout session ID is missing." }, 400);
    const sessionAttributes = eventResource?.attributes;
    const paidPayment = paidEvent && Array.isArray(sessionAttributes?.payments)
      ? sessionAttributes.payments.find(
        (payment: Record<string, any>) => String(payment?.attributes?.status ?? "").toLowerCase() === "paid",
      )
      : null;
    paidPaymentId = typeof paidPayment?.id === "string" ? paidPayment.id : null;
    const sessionAmount = Number(
      paidPayment?.attributes?.amount ?? sessionAttributes?.amount,
    );
    if (Number.isFinite(sessionAmount)) providerAmountCentavos = sessionAmount;

    const { data, error } = await admin
      .from("orders")
      .select("id, order_id, user_id, total_amount")
      .eq("paymongo_checkout_session_id", checkoutSessionId)
      .maybeSingle();
    if (error) {
      console.error("Could not find order for paid checkout session:", error.message);
      return json({ error: "Could not look up the paid order." }, 500);
    }
    order = data;
  } else {
    paymentIntentId = eventResource?.attributes?.payment_intent_id;
    paidPaymentId = paidEvent ? eventResource?.id : null;
    const paymentAmount = Number(eventResource?.attributes?.amount);
    if (Number.isFinite(paymentAmount)) {
      providerAmountCentavos = paymentAmount;
    }
    if (typeof paymentIntentId !== "string" || !paymentIntentId) {
      return json({ error: "Payment intent ID is missing." }, 400);
    }

    const { data: payment, error: paymentLookupError } = await admin
      .from("payments")
      .select("order_id, amount")
      .eq("paymongo_payment_intent_id", paymentIntentId)
      .maybeSingle();
    if (paymentLookupError) {
      console.error("Could not find payment intent:", paymentLookupError.message);
      return json({ error: "Could not look up the paid payment." }, 500);
    }
    if (payment) {
      recordedPaymentAmount = Number(payment.amount);
      const { data, error } = await admin
        .from("orders")
        .select("id, order_id, user_id, total_amount")
        .eq("id", payment.order_id)
        .maybeSingle();
      if (error) {
        console.error("Could not find order for paid QR payment:", error.message);
        return json({ error: "Could not look up the paid order." }, 500);
      }
      order = data;
    }
  }
  if (!order) return json({ error: "Order for payment was not found." }, 500);

  if (paidEvent) {
    const savedTotalCentavos = Math.round(Number(order.total_amount) * 100);
    if (
      !Number.isFinite(savedTotalCentavos) ||
      savedTotalCentavos <= 0 ||
      providerAmountCentavos !== savedTotalCentavos ||
      (recordedPaymentAmount !== null &&
        Math.round(recordedPaymentAmount * 100) !== savedTotalCentavos)
    ) {
      console.error("Paid amount does not match the saved order total:", order.order_id);
      return json({ error: "Paid amount does not match the saved order total." }, 409);
    }
  }

  if (failedEvent) {
    const failureUpdate = admin.from("payments").update({
      status: "failed",
      updated_at: new Date().toISOString(),
    }).eq("status", "pending");
    const failureResult = checkoutSessionId
      ? await failureUpdate.eq("paymongo_checkout_session_id", checkoutSessionId).select("id")
      : await failureUpdate.eq("paymongo_payment_intent_id", paymentIntentId!).select("id");
    const paymentFailureError = failureResult.error;
    if (paymentFailureError) {
      console.error("Could not mark payment failed:", paymentFailureError.message);
      return json({ error: "Could not update payment status." }, 500);
    }
    if (!failureResult.data?.length) return json({ received: true, order_id: order.order_id });

    const { error: orderFailureError } = await admin
      .from("orders")
      .update({ payment_status: "failed" })
      .eq("id", order.id)
      .eq("payment_status", "pending");
    if (orderFailureError) {
      console.error("Could not mark order payment failed:", orderFailureError.message);
      return json({ error: "Could not update order status." }, 500);
    }
    return json({ received: true, order_id: order.order_id });
  }

  const { data: orderItems, error: itemsError } = await admin
    .from("orders_item")
    .select("product_id")
    .eq("order_id", order.order_id);
  if (itemsError) {
    console.error("Could not load items for paid order:", itemsError.message);
    return json({ error: "Could not load the paid order items." }, 500);
  }

  const { error: updateError } = await admin
    .from("orders")
    .update({ payment_status: "paid" })
    .eq("id", order.id);
  if (updateError) {
    console.error("Could not mark order paid:", updateError.message);
    return json({ error: "Could not update payment status." }, 500);
  }

  let paymentUpdateQuery = admin.from("payments").update({
    status: "paid",
    paid_at: new Date().toISOString(),
    updated_at: new Date().toISOString(),
    ...(paidPaymentId ? { paymongo_payment_id: paidPaymentId } : {}),
  });
  paymentUpdateQuery = checkoutSessionId
    ? paymentUpdateQuery.eq("paymongo_checkout_session_id", checkoutSessionId)
    : paymentUpdateQuery.eq("paymongo_payment_intent_id", paymentIntentId!);
  const { error: paymentUpdateError } = await paymentUpdateQuery;
  if (paymentUpdateError) {
    console.error("Could not mark payment record paid:", paymentUpdateError.message);
    return json({ error: "Order was paid, but the payment record could not be updated." }, 500);
  }

  const productIds = [...new Set((orderItems ?? []).map((item) => item.product_id))];
  if (checkoutSessionId && order.user_id && productIds.length > 0) {
    const { error: cartError } = await admin
      .from("cart_items")
      .delete()
      .eq("user_id", order.user_id)
      .in("product_id", productIds);
    if (cartError) {
      console.error("Could not remove purchased products from cart:", cartError.message);
      return json({ error: "Payment was recorded, but the cart could not be cleared." }, 500);
    }
  }

  return json({ received: true, order_id: order.order_id, payment_status: "paid" });
});