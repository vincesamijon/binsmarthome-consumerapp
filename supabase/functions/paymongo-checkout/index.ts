import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, apikey, content-type, x-client-info",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });

async function paymongoRequest(
  secret: string,
  path: string,
  attributes: Record<string, unknown>,
): Promise<Record<string, any>> {
  const response = await fetch(`https://api.paymongo.com${path}`, {
    method: "POST",
    headers: {
      Authorization: `Basic ${btoa(`${secret}:`)}`,
      "Content-Type": "application/json",
      Accept: "application/json",
    },
    body: JSON.stringify({ data: { attributes } }),
  });
  const body = await response.json();
  if (!response.ok) {
    console.error("PayMongo QR request failed", path, body);
    throw new Error("PayMongo could not create the payment QR.");
  }
  return body;
}

async function getPaymentIntentState(
  secret: string,
  intentId: string,
): Promise<{ livemode: boolean; paid: boolean }> {
  const response = await fetch(
    `https://api.paymongo.com/v1/payment_intents/${encodeURIComponent(intentId)}`,
    {
      headers: {
        Authorization: `Basic ${btoa(`${secret}:`)}`,
        Accept: "application/json",
      },
    },
  );
  if (response.status === 404) return { livemode: false, paid: false };
  if (!response.ok) throw new Error("Could not safely verify the previous payment.");
  const body = await response.json();
  const attributes = body?.data?.attributes;
  return {
    livemode: attributes?.livemode === true,
    paid: String(attributes?.status ?? "").toLowerCase() === "succeeded" ||
      (Array.isArray(attributes?.payments) && attributes.payments.some(
      (payment: Record<string, any>) => String(payment?.attributes?.status ?? "").toLowerCase() === "paid",
      )),
  };
}

async function expireLegacyCheckoutSession(
  secret: string,
  sessionId: string,
): Promise<boolean> {
  const authorization = `Basic ${btoa(`${secret}:`)}`;
  const sessionUrl = `https://api.paymongo.com/v1/checkout_sessions/${encodeURIComponent(sessionId)}`;
  const sessionResponse = await fetch(sessionUrl, {
    headers: { Authorization: authorization, Accept: "application/json" },
  });
  const sessionBody = await sessionResponse.json();
  if (!sessionResponse.ok) {
    console.error("Could not inspect previous PayMongo checkout session", sessionBody);
    throw new Error("Could not safely replace the previous payment session.");
  }

  const attributes = sessionBody?.data?.attributes;
  const hasPaidPayment = Array.isArray(attributes?.payments) &&
    attributes.payments.some(
      (payment: Record<string, any>) => String(payment?.attributes?.status ?? "").toLowerCase() === "paid",
    );
  if (attributes?.paid_at != null || hasPaidPayment) return true;

  if (String(attributes?.status ?? "").toLowerCase() !== "expired") {
    const expireResponse = await fetch(`${sessionUrl}/expire`, {
      method: "POST",
      headers: {
        Authorization: authorization,
        "Content-Type": "application/json",
        Accept: "application/json",
      },
    });
    if (!expireResponse.ok) {
      const expireBody = await expireResponse.json();
      console.error("Could not expire previous PayMongo checkout session", expireBody);
      throw new Error("The previous payment is still processing. Check its status and retry.");
    }
  }
  return false;
}

Deno.serve(async (request) => {
  if (request.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (request.method !== "POST") return json({ error: "Method not allowed." }, 405);

  try {
    const authorization = request.headers.get("Authorization");
    const token = authorization?.match(/^Bearer\s+(.+)$/i)?.[1];
    if (!token) return json({ error: "Sign in before starting checkout." }, 401);

    const supabaseUrl = Deno.env.get("SUPABASE_URL");
    const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
    const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
    const paymongoSecret = Deno.env.get("PAYMONGO_SECRET_KEY");

    if (!supabaseUrl || !anonKey || !serviceRoleKey || !paymongoSecret) {
      return json({ error: "Checkout payment service is not configured." }, 503);
    }
    const userClient = createClient(supabaseUrl, anonKey, {
      auth: { persistSession: false, autoRefreshToken: false },
      global: { headers: { Authorization: `Bearer ${token}` } },
    });
    const { data: userResult, error: authError } = await userClient.auth.getUser(token);
    if (authError || !userResult.user) return json({ error: "Invalid or expired session." }, 401);

    const body = await request.json();
    const orderId = typeof body.order_id === "string" ? body.order_id.trim() : "";
    if (!orderId) return json({ error: "order_id is required." }, 400);

    const admin = createClient(supabaseUrl, serviceRoleKey, {
      auth: { persistSession: false, autoRefreshToken: false },
    });

    const { data: order, error: orderError } = await admin
      .from("orders")
      .select(
        "id, order_id, user_id, payment_status, paymongo_checkout_session_id, " +
          "delivery_municipality, delivery_fee, total_amount",
      )
      .eq("order_id", orderId)
      .eq("user_id", userResult.user.id)
      .limit(1)
      .maybeSingle();
    if (orderError) throw orderError;
    if (!order) return json({ error: "Order not found for this account." }, 404);
    if (String(order.payment_status).toLowerCase() === "paid") {
      return json({ error: "This order has already been paid." }, 409);
    }

    const municipality = String(order.delivery_municipality ?? "").trim();
    const savedDeliveryFee = Number(order.delivery_fee);
    const savedTotal = Number(order.total_amount);
    if (
      !municipality ||
      !Number.isFinite(savedDeliveryFee) ||
      savedDeliveryFee < 0 ||
      !Number.isFinite(savedTotal) ||
      savedTotal <= 0
    ) {
      return json({ error: "The order has an invalid saved delivery amount." }, 409);
    }
    const deliveryFeeCentavos = Math.round(savedDeliveryFee * 100);
    const totalCentavos = Math.round(savedTotal * 100);

    const { data: activePayment, error: activePaymentError } = await admin
      .from("payments")
      .select("id, status, created_at, paymongo_payment_intent_id, qr_code_image, expires_at, amount")
      .eq("order_id", order.id)
      .in("status", ["creating", "pending"])
      .order("created_at", { ascending: false })
      .limit(1)
      .maybeSingle();
    if (activePaymentError) throw activePaymentError;
    const activeQrExpiry = activePayment?.expires_at
      ? new Date(activePayment.expires_at)
      : null;
    const hasActiveQr = Boolean(
      activePayment?.status === "pending" &&
      activePayment?.qr_code_image &&
      activePayment.paymongo_payment_intent_id &&
      activeQrExpiry &&
      activeQrExpiry.getTime() > Date.now()
    );
    if (activePayment) {
      const attemptAgeMs = Date.now() - new Date(activePayment.created_at).getTime();
      if (activePayment.status === "creating" && attemptAgeMs < 5 * 60 * 1000) {
        return json({ error: "Payment is already being prepared. Please retry shortly." }, 409);
      }
      if (activePayment.status === "pending" && activePayment.paymongo_payment_intent_id) {
        const previousIntent = await getPaymentIntentState(
          paymongoSecret,
          activePayment.paymongo_payment_intent_id,
        );
        if (previousIntent.paid) {
          return json({ error: "This order has already been paid. Refresh its payment status." }, 409);
        }
        if (
          hasActiveQr &&
          previousIntent.livemode &&
          Math.round(Number(activePayment.amount) * 100) === totalCentavos
        ) {
          return json({
            order_id: orderId,
            payment_intent_id: activePayment.paymongo_payment_intent_id,
            qr_image: activePayment.qr_code_image,
            expires_at: activeQrExpiry!.toISOString(),
            amount: Number(activePayment.amount),
            delivery_fee: Number(order.delivery_fee),
          });
        }
      } else if (activePayment.status === "pending" && attemptAgeMs < 5 * 60 * 1000) {
        return json({ error: "Payment is already being prepared. Please retry shortly." }, 409);
      }
      const { error: expirePaymentError } = await admin
        .from("payments")
        .update({ status: "expired", updated_at: new Date().toISOString() })
        .eq("id", activePayment.id)
        .in("status", ["creating", "pending"]);
      if (expirePaymentError) throw expirePaymentError;
    }

    if (order.paymongo_checkout_session_id) {
      const previousSessionPaid = await expireLegacyCheckoutSession(
        paymongoSecret,
        order.paymongo_checkout_session_id,
      );
      if (previousSessionPaid) {
        return json({ error: "This order has already been paid. Refresh its payment status." }, 409);
      }
      const { error: previousPaymentError } = await admin
        .from("payments")
        .update({ status: "expired", updated_at: new Date().toISOString() })
        .eq("paymongo_checkout_session_id", order.paymongo_checkout_session_id)
        .eq("status", "pending");
      if (previousPaymentError) throw previousPaymentError;
      const { error: clearSessionError } = await admin
        .from("orders")
        .update({ paymongo_checkout_session_id: null })
        .eq("id", order.id);
      if (clearSessionError) throw clearSessionError;
    }

    const { data: orderItems, error: itemsError } = await admin
      .from("orders_item")
      .select("product_id, quantity")
      .eq("order_id", orderId);
    if (itemsError) throw itemsError;
    if (!orderItems?.length) return json({ error: "This order has no items." }, 400);

    const productIds = [...new Set(orderItems.map((item) => item.product_id))];
    const { data: products, error: productsError } = await admin
      .from("products")
      .select("id, model, price, stock")
      .in("id", productIds);
    if (productsError) throw productsError;

    const { data: productDiscounts, error: discountsError } = await admin
      .from("active_product_discounts")
      .select("product_id, sale_price, original_price")
      .in("product_id", productIds);
    if (discountsError) {
      if (!["42P01", "PGRST205"].includes(discountsError.code ?? "")) {
        throw discountsError;
      }
      console.error(
        "Active product discounts are unavailable; verifying regular prices.",
        discountsError.message,
      );
    }

    const salePricesByProductId = new Map<string, number>();
    for (const discount of productDiscounts ?? []) {
      const salePrice = Number(discount.sale_price);
      const originalPrice = Number(discount.original_price);
      const productId = String(discount.product_id);
      if (
        Number.isFinite(salePrice) &&
        Number.isFinite(originalPrice) &&
        salePrice >= 0 &&
        salePrice < originalPrice &&
        (!salePricesByProductId.has(productId) ||
          salePrice < salePricesByProductId.get(productId)!)
      ) {
        salePricesByProductId.set(productId, salePrice);
      }
    }
    const productsById = new Map(products.map((product) => [String(product.id), product]));
    let itemsTotalCentavos = 0;
    for (const item of orderItems) {
      const product = productsById.get(String(item.product_id));
      const quantity = Number(item.quantity);
      const salePrice = salePricesByProductId.get(String(item.product_id));
      const unitPrice = Number(
        Number.isFinite(salePrice) ? salePrice : product?.price,
      );
      if (!product || !Number.isInteger(quantity) || quantity < 1 || !Number.isFinite(unitPrice) || unitPrice <= 0) {
        throw new Error("An order item has invalid product, quantity, or price data.");
      }
      const availableStock = Number(product.stock ?? 0);
      if (quantity > availableStock) {
        return json({
          error: `Only ${availableStock} unit(s) of ${product.model || "this item"} are available.`,
        }, 409);
      }
      itemsTotalCentavos += Math.round(unitPrice * 100) * quantity;
    }
    if (itemsTotalCentavos + deliveryFeeCentavos !== totalCentavos) {
      return json({
        error: "Order total does not match the saved items and delivery fee.",
      }, 409);
    }
    if (totalCentavos < 100) {
      return json({ error: "QR Ph payments must be at least PHP 1.00." }, 400);
    }
    const totalAmount = totalCentavos / 100;
    const deliveryFeeAmount = deliveryFeeCentavos / 100;

    const { data: reservedPayment, error: reserveError } = await admin
      .from("payments")
      .insert({
        order_id: order.id,
        payment_method: "PayMongo",
        amount: totalAmount,
        status: "creating",
        expires_at: new Date(Date.now() + 5 * 60 * 1000).toISOString(),
      })
      .select("id")
      .single();
    if (reserveError) {
      if (reserveError.code === "23505") {
        return json({ error: "Payment is already being prepared. Please retry shortly." }, 409);
      }
      throw reserveError;
    }

    const intentBody = await paymongoRequest(paymongoSecret, "/v1/payment_intents", {
      amount: totalCentavos,
      currency: "PHP",
      capture_type: "automatic",
      payment_method_allowed: ["qrph"],
      description: `BinsHomeTech order ${orderId}`,
      metadata: { order_id: orderId, user_id: userResult.user.id },
    });
    const intentId = intentBody?.data?.id;
    const clientKey = intentBody?.data?.attributes?.client_key;
    if (typeof intentId !== "string" || typeof clientKey !== "string") {
      return json({ error: "PayMongo returned an incomplete payment intent." }, 502);
    }
    if (intentBody?.data?.attributes?.livemode !== true) {
      await admin.from("payments").update({
        status: "failed",
        updated_at: new Date().toISOString(),
      }).eq("id", reservedPayment.id);
      return json({ error: "PayMongo is not configured for LIVE payments." }, 503);
    }

    const qrCreatedAt = Date.now();
    const paymentMethodBody = await paymongoRequest(
      paymongoSecret,
      "/v1/payment_methods",
      { type: "qrph", expiry_seconds: 3600 },
    );
    const paymentMethodId = paymentMethodBody?.data?.id;
    if (typeof paymentMethodId !== "string") {
      return json({ error: "PayMongo returned an incomplete QR payment method." }, 502);
    }

    const attachedIntent = await paymongoRequest(
      paymongoSecret,
      `/v1/payment_intents/${encodeURIComponent(intentId)}/attach`,
      { payment_method: paymentMethodId, client_key: clientKey },
    );
    const qrImage = attachedIntent?.data?.attributes?.next_action?.code?.image_url;
    if (typeof qrImage !== "string" || !qrImage) {
      return json({ error: "PayMongo did not return a payment QR image." }, 502);
    }
    const paymentMethodCreatedAt = Number(
      paymentMethodBody?.data?.attributes?.created_at,
    );
    const expiresAt = new Date(
      (Number.isFinite(paymentMethodCreatedAt) ? paymentMethodCreatedAt * 1000 : qrCreatedAt) +
        3600 * 1000,
    ).toISOString();

    const { error: paymentInsertError } = await admin.from("payments").update({
      status: "pending",
      paymongo_payment_intent_id: intentId,
      qr_code_image: qrImage,
      expires_at: expiresAt,
      updated_at: new Date().toISOString(),
    }).eq("id", reservedPayment.id).eq("status", "creating");
    if (paymentInsertError) {
      console.error("Payment record insert failed:", paymentInsertError.message);
      return json({ error: "The QR was created, but its payment record could not be saved." }, 500);
    }

    return json({
      order_id: orderId,
      payment_intent_id: intentId,
      qr_image: qrImage,
      expires_at: expiresAt,
      amount: totalAmount,
      delivery_fee: deliveryFeeAmount,
    });
  } catch (error) {
    console.error("Checkout function error", error);
    return json({ error: "Unable to start checkout. Please try again." }, 500);
  }
});