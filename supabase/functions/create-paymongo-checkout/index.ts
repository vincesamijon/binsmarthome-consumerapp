import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function jsonResponse(body: Record<string, unknown>, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

function toCentavos(value: unknown, field: string): number {
  const amount = Number(value);
  if (!Number.isFinite(amount) || amount <= 0) {
    throw new Error(`${field} must be a positive amount.`);
  }

  const centavos = Math.round(amount * 100);
  if (Math.abs(amount * 100 - centavos) > 0.001) {
    throw new Error(`${field} must have no more than two decimal places.`);
  }
  return centavos;
}

Deno.serve(async (request: Request) => {
  if (request.method === "OPTIONS") {
    return new Response("ok", { headers: corsHeaders });
  }
  if (request.method !== "POST") {
    return jsonResponse({ error: "Method not allowed." }, 405);
  }

  const authorization = request.headers.get("Authorization");
  const bearerToken = authorization?.match(/^Bearer\s+(.+)$/i)?.[1];
  if (!bearerToken) {
    return jsonResponse({ error: "A signed-in Supabase user is required." }, 401);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY") ?? Deno.env.get("SUPABASE_PUBLISHABLE_KEY");
  const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  const payMongoSecret = Deno.env.get("PAYMONGO_SECRET_KEY");
  if (!supabaseUrl || !anonKey || !serviceRoleKey || !payMongoSecret) {
    return jsonResponse({ error: "Required server configuration is missing." }, 500);
  }

  const authClient = createClient(supabaseUrl, anonKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });
  const { data: userData, error: authError } = await authClient.auth.getUser(bearerToken);
  if (authError || !userData.user) {
    return jsonResponse({ error: "Invalid or expired Supabase session." }, 401);
  }

  let orderId: string;
  try {
    const body = await request.json();
    orderId = typeof body?.order_id === "string" ? body.order_id.trim() : "";
  } catch {
    return jsonResponse({ error: "Request body must be valid JSON." }, 400);
  }
  if (!orderId || orderId.length > 120) {
    return jsonResponse({ error: "A valid order_id is required." }, 400);
  }

  const admin = createClient(supabaseUrl, serviceRoleKey, {
    auth: { persistSession: false, autoRefreshToken: false },
  });

  const { data: order, error: orderError } = await admin
    .from("orders")
    .select("order_id, total_amount, delivery_fee, user_id")
    .eq("order_id", orderId)
    .maybeSingle();
  if (orderError) {
    console.error("Order lookup failed:", orderError.message);
    if (orderError.code === "42703" || orderError.code === "PGRST204") {
      return jsonResponse({ error: "Cannot verify order ownership because orders.user_id is unavailable." }, 403);
    }
    return jsonResponse({ error: "Could not verify the order." }, 500);
  }
  if (!order) {
    return jsonResponse({ error: "Order not found." }, 404);
  }
  if (order.user_id !== userData.user.id) {
    return jsonResponse({ error: "This order does not belong to the authenticated user." }, 403);
  }

  const { data: orderItems, error: itemsError } = await admin
    .from("orders_item")
    .select("product_category, product_model, price, quantity, subtotal")
    .eq("order_id", orderId);
  if (itemsError) {
    console.error("Order item lookup failed:", itemsError.message);
    return jsonResponse({ error: "Could not load the order items." }, 500);
  }
  if (!orderItems?.length) {
    return jsonResponse({ error: "The order has no items." }, 400);
  }

  let orderTotalCentavos: number;
  let deliveryFeeCentavos: number;
  let lineItems: Array<Record<string, unknown>>;
  try {
    orderTotalCentavos = toCentavos(order.total_amount, "Order total");
    const deliveryFee = Number(order.delivery_fee);
    if (!Number.isFinite(deliveryFee) || deliveryFee < 0) {
      throw new Error("Delivery fee must be a non-negative amount.");
    }
    deliveryFeeCentavos = Math.round(deliveryFee * 100);
    lineItems = orderItems.map((item) => {
      const quantity = Number(item.quantity);
      if (!Number.isInteger(quantity) || quantity <= 0) {
        throw new Error("Order item quantity must be a positive integer.");
      }
      const unitAmount = toCentavos(item.price, "Order item price");
      const subtotal = toCentavos(item.subtotal, "Order item subtotal");
      if (subtotal !== unitAmount * quantity) {
        throw new Error("An order item subtotal does not match its price and quantity.");
      }

      const itemName = [item.product_category, item.product_model]
        .filter((value) => typeof value === "string" && value.trim())
        .join(" - ")
        .slice(0, 255);

      return {
        name: itemName || "Appliance",
        amount: unitAmount,
        currency: "PHP",
        quantity,
      };
    });
    if (deliveryFeeCentavos > 0) {
      lineItems.push({
        name: "Delivery fee",
        amount: deliveryFeeCentavos,
        currency: "PHP",
        quantity: 1,
      });
    }
  } catch (error) {
    return jsonResponse({ error: error instanceof Error ? error.message : "Invalid order amounts." }, 400);
  }

  const itemsTotalCentavos = orderItems.reduce((sum, item) => {
    return sum + Math.round(Number(item.subtotal) * 100);
  }, 0);
  if (itemsTotalCentavos + deliveryFeeCentavos !== orderTotalCentavos) {
    return jsonResponse({ error: "Order total does not match the saved items and delivery fee." }, 409);
  }

  const attributes: Record<string, unknown> = {
    line_items: lineItems,
    payment_method_types: ["gcash", "card"],
    reference_number: orderId,
    description: `Appliance order ${orderId}`,
  };
  const successUrl = Deno.env.get("PAYMONGO_SUCCESS_URL");
  const cancelUrl = Deno.env.get("PAYMONGO_CANCEL_URL");
  if (successUrl) attributes.success_url = successUrl;
  if (cancelUrl) attributes.cancel_url = cancelUrl;

  const payMongoResponse = await fetch("https://api.paymongo.com/v2/checkout_sessions", {
    method: "POST",
    headers: {
      Authorization: `Basic ${btoa(`${payMongoSecret}:`)}`,
      "Content-Type": "application/json",
    },
    body: JSON.stringify({ data: { attributes } }),
  });

  let payMongoData: Record<string, any>;
  try {
    payMongoData = await payMongoResponse.json();
  } catch {
    return jsonResponse({ error: "PayMongo returned an invalid response." }, 502);
  }
  if (!payMongoResponse.ok) {
    const details = Array.isArray(payMongoData.errors)
      ? payMongoData.errors.map((entry: { detail?: string }) => entry.detail).filter(Boolean).join(" ")
      : "PayMongo could not create the checkout session.";
    console.error("PayMongo checkout request failed:", payMongoResponse.status, details);
    return jsonResponse({ error: details || "PayMongo could not create the checkout session." }, 502);
  }

  const sessionId = payMongoData.data?.id;
  const checkoutUrl = payMongoData.data?.attributes?.checkout_url;
  if (typeof sessionId !== "string" || typeof checkoutUrl !== "string") {
    return jsonResponse({ error: "PayMongo did not return a valid checkout session." }, 502);
  }

  const { error: paymentError } = await admin.from("payments").insert({
    order_id: orderId,
    payment_method: "PayMongo",
    amount: Number(order.total_amount),
    status: "pending",
    session_id: sessionId,
  });
  if (paymentError) {
    console.error("Payment record insert failed:", paymentError.message);
    return jsonResponse({ error: "Checkout was created, but the payment record could not be saved." }, 500);
  }

  return jsonResponse({ order_id: orderId, session_id: sessionId, checkout_url: checkoutUrl });
});